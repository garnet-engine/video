module Garnet::Video
  enum PlaybackState
    Stopped
    Playing
    Paused
    Ended
  end

  # One decoded video frame (RGBA8 pixels) with presentation timestamp and
  # optional synchronized interleaved stereo Float32 PCM audio samples.
  record DecodedFrame,
    index : Int32,
    pts : Float64,
    duration : Float64,
    rgba : Bytes,
    audio_pcm : Array(Float32) = [] of Float32

  # Thread-safe interleaved Float32 PCM ring buffer carrying decoded video audio.
  class AudioRing
    @mutex = Mutex.new
    @samples : Deque(Float32)
    getter sample_rate : Int32
    getter channels : Int32
    getter capacity : Int32

    def initialize(@sample_rate : Int32 = 48_000, @channels : Int32 = 2, @capacity : Int32 = 96_000)
      @samples = Deque(Float32).new(@capacity)
    end

    def push(samples : Indexable(Float32)) : Nil
      @mutex.synchronize do
        samples.each do |sample|
          @samples.shift if @samples.size >= @capacity
          @samples << sample
        end
      end
    end

    def drain(count : Int32) : Array(Float32)
      @mutex.synchronize do
        take = {count, @samples.size}.min
        Array(Float32).new(take) { @samples.shift }
      end
    end

    def available : Int32
      @mutex.synchronize { @samples.size }
    end

    def clear : Nil
      @mutex.synchronize { @samples.clear }
    end
  end

  # Abstract video decoder feeding `Video::Player`.
  abstract class Decoder
    abstract def width : Int32
    abstract def height : Int32
    abstract def duration : Float64
    abstract def frame_count : Int32
    abstract def frame_index_for(time : Float64) : Int32
    abstract def decode_frame(index : Int32) : DecodedFrame
  end

  # Deterministic in-memory frame decoder for cutscenes and headless tests.
  class MemoryDecoder < Decoder
    getter width : Int32
    getter height : Int32
    @frames : Array(DecodedFrame)

    def initialize(@width : Int32, @height : Int32, @frames : Array(DecodedFrame))
      raise ArgumentError.new("Video decoder requires at least one frame") if @frames.empty?
    end

    def duration : Float64
      @frames.sum(&.duration)
    end

    def frame_count : Int32
      @frames.size
    end

    def frame_index_for(time : Float64) : Int32
      return 0 if time <= 0.0
      @frames.each_with_index do |frame, idx|
        return idx if time < frame.pts + frame.duration
      end
      @frames.size - 1
    end

    def decode_frame(index : Int32) : DecodedFrame
      @frames[index.clamp(0, @frames.size - 1)]
    end
  end

  # Decodes MP4/ISO-BMFF video tracks (`"raw "` RGBA8 natively, or via a custom
  # `FrameCodec` callback for compressed codecs such as H.264 `"avc1"`).
  class Mp4Decoder < Decoder
    alias FrameCodec = Proc(Bytes, Int32, Int32, Bytes)

    getter reader : Mp4Reader
    getter track : Mp4Track
    @codec_hook : FrameCodec?

    def initialize(bytes : Bytes, @codec_hook : FrameCodec? = nil)
      @reader = Mp4Reader.new(bytes)
      @track = @reader.video_track || raise ArgumentError.new("MP4 contains no video track")
    end

    def width : Int32
      @track.width
    end

    def height : Int32
      @track.height
    end

    def duration : Float64
      @track.duration
    end

    def frame_count : Int32
      @track.samples.size
    end

    def frame_index_for(time : Float64) : Int32
      return 0 if time <= 0.0 || @track.samples.empty?
      @track.samples.each_with_index do |sample, idx|
        return idx if time < sample.pts + sample.duration
      end
      @track.samples.size - 1
    end

    def decode_frame(index : Int32) : DecodedFrame
      clamped = index.clamp(0, @track.samples.size - 1)
      sample = @track.samples[clamped]
      raw = @reader.read_sample(sample)
      rgba = decode_payload(raw)
      DecodedFrame.new(clamped, sample.pts, sample.duration, rgba)
    end

    private def decode_payload(raw : Bytes) : Bytes
      if hook = @codec_hook
        return hook.call(raw, width, height)
      end
      expected = width * height * 4
      if @track.codec == "raw " && raw.size >= expected
        return raw[0, expected]
      end
      raise ArgumentError.new("No frame codec registered for MP4 track codec '#{@track.codec}'")
    end
  end

  # Frame-accurate video player decoding frames into `Garnet::Graphics::StreamingTexture`
  # and pushing synchronized stereo PCM audio into `AudioRing`.
  class Player
    getter decoder : Decoder
    getter streaming_texture : Graphics::StreamingTexture
    getter audio_ring : AudioRing
    getter state : PlaybackState = PlaybackState::Stopped
    getter current_time : Float64 = 0.0
    getter frame_index : Int32 = -1
    property? looping : Bool = false
    property playback_rate : Float64 = 1.0

    def initialize(@decoder : Decoder, *, @looping : Bool = false,
                   @audio_ring : AudioRing = AudioRing.new)
      @streaming_texture = Graphics::StreamingTexture.new(@decoder.width, @decoder.height)
    end

    def texture : Graphics::Texture
      @streaming_texture.texture
    end

    def region : Graphics::TextureRegion
      @streaming_texture.region
    end

    def duration : Float64
      @decoder.duration
    end

    def play : Nil
      if @state.ended?
        @current_time = 0.0
        @frame_index = -1
      end
      @state = PlaybackState::Playing
      present_current_frame if @frame_index < 0
    end

    def pause : Nil
      @state = PlaybackState::Paused if @state.playing?
    end

    def stop : Nil
      @state = PlaybackState::Stopped
      @current_time = 0.0
      @frame_index = -1
      @audio_ring.clear
    end

    def seek(seconds : Float64) : Nil
      dur = duration
      @current_time = dur > 0.0 ? seconds.clamp(0.0, dur) : 0.0
      @audio_ring.clear
      @frame_index = -1
      present_current_frame
    end

    # Advances playback by *dt* seconds. Returns `true` when a new video frame
    # was uploaded to `#streaming_texture`.
    def advance(dt : Float64) : Bool
      raise ArgumentError.new("Video advance delta must be nonnegative") if dt < 0.0
      return false unless @state.playing?
      @current_time += dt * @playback_rate
      dur = duration
      if dur > 0.0 && @current_time >= dur
        if @looping
          @current_time = @current_time % dur
        else
          @current_time = dur
          @state = PlaybackState::Ended
        end
      end
      present_current_frame
    end

    private def present_current_frame : Bool
      target = @decoder.frame_index_for(@current_time)
      return false if target == @frame_index
      frame = @decoder.decode_frame(target)
      @streaming_texture.update(frame.rgba)
      @audio_ring.push(frame.audio_pcm) unless frame.audio_pcm.empty?
      @frame_index = target
      true
    end
  end

  # ECS component wrapping a `Video::Player`.
  struct PlayerComponent < Garnet::Component
    getter player : Player

    def initialize(@player : Player)
    end
  end

  # `Content::Importer` for `.mp4` / `.m4v` video assets.
  class Importer < Garnet::Content::Importer
    def kind : String
      "video"
    end

    def extensions : Array(String)
      [".mp4", ".m4v"]
    end

    def import(source : Garnet::Content::Source, settings : JSON::Any, output : IO) : Nil
      source.open { |io| IO.copy(io, output) }
    end
  end

  Garnet::Content::Importer.register(Importer.new)
end
