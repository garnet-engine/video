module Garnet::Video
  enum PlaybackState
    Stopped
    Playing
    Paused
    Ended
  end

  # Abstract video-only frame source feeding `Garnet::Video::Player`.
  abstract class Source
    abstract def width : Int32
    abstract def height : Int32
    abstract def duration : Float64
    abstract def frame_count : Int32
    abstract def backend_name : String
    abstract def next_frame : Kino::Video::Frame?
    abstract def seek(seconds : Float64) : Bool

    def close : Nil
    end
  end

  # Deterministic in-memory `Kino::Video::Frame` sequence for cutscenes and headless tests.
  class MemorySource < Source
    getter width : Int32
    getter height : Int32
    @frames : Array(Kino::Video::Frame)
    @cursor : Int32 = 0

    def initialize(@width : Int32, @height : Int32, @frames : Array(Kino::Video::Frame))
      raise ArgumentError.new("Video source requires at least one frame") if @frames.empty?
    end

    def duration : Float64
      @frames.sum(&.duration)
    end

    def frame_count : Int32
      @frames.size
    end

    def backend_name : String
      "Memory"
    end

    def next_frame : Kino::Video::Frame?
      return if @cursor >= @frames.size
      frame = @frames[@cursor]
      @cursor += 1
      frame
    end

    def seek(seconds : Float64) : Bool
      if seconds <= 0.0
        @cursor = 0
        return true
      end
      @frames.each_with_index do |frame, idx|
        if seconds < frame.pts + frame.duration
          @cursor = idx
          return true
        end
      end
      @cursor = @frames.size - 1
      true
    end
  end

  # Video-only stream source backed by `Kino::Video::Decoder`.
  # Automatically uses hardware acceleration (`Kino::HW` / VideoToolbox) when
  # available and transparently falls back to pure-Crystal software decoding (`Kino::H264`).
  class KinoSource < Source
    getter decoder : Kino::Video::Decoder

    def initialize(io : IO, *, hardware : Bool = true)
      @decoder = Kino::Video::Decoder.new(io, hardware: hardware)
    end

    def self.new(bytes : Bytes, *, hardware : Bool = true) : KinoSource
      new(IO::Memory.new(bytes, writeable: false), hardware: hardware)
    end

    def self.load(source : Garnet::Content::Source, *, hardware : Bool = true) : KinoSource
      bytes = source.open(&.getb_to_end)
      new(bytes, hardware: hardware)
    end

    def width : Int32
      @decoder.width
    end

    def height : Int32
      @decoder.height
    end

    def duration : Float64
      @decoder.duration
    end

    def frame_count : Int32
      @decoder.frame_count
    end

    def backend_name : String
      @decoder.backend_name
    end

    def hardware_active? : Bool
      @decoder.hardware_active?
    end

    def next_frame : Kino::Video::Frame?
      @decoder.read_frame
    end

    def seek(seconds : Float64) : Bool
      @decoder.seek(seconds)
    end

    def close : Nil
      @decoder.close
    end
  end

  # Frame-accurate, video-only player that binds decoded `Kino::Video::Frame`s
  # into a Garnet `FrameTexture` (`Graphics::Texture` / `TextureRegion`).
  #
  # The texture can be drawn fullscreen or applied to any 2D sprite or 3D mesh
  # material (`Garnet::Graphics::Material.new(player.region)`). Audio playback is
  # intentionally handled separately by `garnet-audio` / `Kino::Audio`.
  class Player
    getter source : Source
    getter frame_texture : FrameTexture
    getter state : PlaybackState = PlaybackState::Stopped
    getter current_time : Float64 = 0.0
    getter frame_index : Int32 = -1
    getter current_frame : Kino::Video::Frame? = nil
    property? looping : Bool = false
    property playback_rate : Float64 = 1.0

    @next_queued : Kino::Video::Frame? = nil

    def initialize(@source : Source, *, @looping : Bool = false, mipmaps : Bool = false, gpu_yuv : Bool = false)
      @frame_texture = FrameTexture.new(@source.width, @source.height, mipmaps: mipmaps, gpu_yuv: gpu_yuv)
    end

    # Convenience constructor playing directly from any `IO` video stream via `Kino::Video::Decoder`.
    def self.open(io : IO, *, looping : Bool = false, hardware : Bool = true,
                  mipmaps : Bool = false, gpu_yuv : Bool = false) : Player
      new(KinoSource.new(io, hardware: hardware), looping: looping, mipmaps: mipmaps, gpu_yuv: gpu_yuv)
    end

    def self.open(bytes : Bytes, *, looping : Bool = false, hardware : Bool = true,
                  mipmaps : Bool = false, gpu_yuv : Bool = false) : Player
      new(KinoSource.new(bytes, hardware: hardware), looping: looping, mipmaps: mipmaps, gpu_yuv: gpu_yuv)
    end

    def self.load(content : Garnet::Content::Source, *, looping : Bool = false, hardware : Bool = true,
                  mipmaps : Bool = false, gpu_yuv : Bool = false) : Player
      new(KinoSource.load(content, hardware: hardware), looping: looping, mipmaps: mipmaps, gpu_yuv: gpu_yuv)
    end

    def streaming_texture : Graphics::StreamingTexture
      @frame_texture.streaming_texture
    end

    def texture : Graphics::Texture
      @frame_texture.texture
    end

    def region : Graphics::TextureRegion
      @frame_texture.region
    end

    def material : Graphics::Material
      @frame_texture.material
    end

    def gpu_yuv_active? : Bool
      @frame_texture.gpu_yuv_active?
    end

    def width : Int32
      @source.width
    end

    def height : Int32
      @source.height
    end

    def duration : Float64
      @source.duration
    end

    def backend_name : String
      @source.backend_name
    end

    def play : Nil
      if @state.ended?
        @current_time = 0.0
        @frame_index = -1
        @next_queued = nil
        @source.seek(0.0)
      end
      @state = PlaybackState::Playing
      present_until(@current_time) if @frame_index < 0
    end

    def pause : Nil
      @state = PlaybackState::Paused if @state.playing?
    end

    def stop : Nil
      @state = PlaybackState::Stopped
      @current_time = 0.0
      @frame_index = -1
      @current_frame = nil
      @next_queued = nil
      @source.seek(0.0)
    end

    def seek(seconds : Float64) : Nil
      dur = duration
      @current_time = dur > 0.0 ? seconds.clamp(0.0, dur) : (seconds < 0.0 ? 0.0 : seconds)
      @next_queued = nil
      @frame_index = -1
      @source.seek(@current_time)
      present_until(@current_time)
    end

    # Advances playback by *dt* seconds. Returns `true` when a new video frame
    # was bound to `#texture` / `#streaming_texture`.
    def advance(dt : Float64) : Bool
      raise ArgumentError.new("Video advance delta must be nonnegative") if dt < 0.0
      return false unless @state.playing?

      @current_time += dt * @playback_rate
      dur = duration
      if dur > 0.0 && @current_time >= dur
        if @looping
          @current_time = @current_time % dur
          @next_queued = nil
          @frame_index = -1
          @source.seek(@current_time)
        else
          @current_time = dur
          updated = present_until(@current_time)
          @state = PlaybackState::Ended
          return updated
        end
      end

      present_until(@current_time)
    end

    def close : Nil
      @source.close
    end

    private def present_until(target_time : Float64) : Bool
      latest : Kino::Video::Frame? = nil

      loop do
        candidate = @next_queued || @source.next_frame
        @next_queued = nil
        break unless candidate

        if @frame_index < 0 && latest.nil?
          latest = candidate
          break if candidate.pts + candidate.duration > target_time
        elsif candidate.pts <= target_time + 1e-6
          latest = candidate
        else
          @next_queued = candidate
          break
        end
      end

      if frame = latest
        return false if frame.index == @frame_index && !@current_frame.nil?
        @frame_texture.upload(frame)
        @current_frame = frame
        @frame_index = frame.index
        return true
      end
      false
    end
  end

  # ECS component wrapping a video-only `Garnet::Video::Player`.
  struct PlayerComponent < Garnet::Component
    getter player : Player

    def initialize(@player : Player)
    end
  end

  # `Content::Importer` for `.mp4`, `.m4v`, and `.mov` video assets.
  class Importer < Garnet::Content::Importer
    def kind : String
      "video"
    end

    def extensions : Array(String)
      [".mp4", ".m4v", ".mov"]
    end

    def import(source : Garnet::Content::Source, settings : JSON::Any, output : IO) : Nil
      source.open { |io| IO.copy(io, output) }
    end
  end

  Garnet::Content::Importer.register(Importer.new)
end
