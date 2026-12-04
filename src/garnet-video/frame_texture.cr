module Garnet::Video
  # Manages binding decoded `Kino::Video::Frame`s (`NV12`, `I420`, or `RGBA8`)
  # into a standard `Garnet::Graphics::Texture` / `TextureRegion` via
  # double-buffered `Garnet::Graphics::StreamingTexture`.
  #
  # The resulting `#texture` and `#region` can be drawn fullscreen or assigned
  # to any 2D sprite or 3D mesh `Garnet::Graphics::Material` on every Garnet
  # backend (Metal, Vulkan, D3D12, OpenGL, Headless).
  class FrameTexture
    getter width : Int32
    getter height : Int32
    getter streaming_texture : Graphics::StreamingTexture
    getter last_pixel_format : Kino::Video::PixelFormat = Kino::Video::PixelFormat::RGBA8
    getter last_color_space : Kino::Video::ColorSpace = Kino::Video::ColorSpace::BT709
    getter last_color_range : Kino::Video::ColorRange = Kino::Video::ColorRange::Limited
    getter frames_uploaded : UInt64 = 0_u64

    def initialize(@width : Int32, @height : Int32, *, mipmaps : Bool = false)
      raise ArgumentError.new("Video texture dimensions must be positive") unless @width > 0 && @height > 0
      @streaming_texture = Graphics::StreamingTexture.new(@width, @height, mipmaps: mipmaps)
    end

    def texture : Graphics::Texture
      @streaming_texture.texture
    end

    def region : Graphics::TextureRegion
      @streaming_texture.region
    end

    def revision : UInt64
      @streaming_texture.revision
    end

    def shader_params : YuvShader::Params
      YuvShader::Params.for(@last_color_space, @last_color_range)
    end

    # Binds *frame* directly into the double-buffered `StreamingTexture` back buffer
    # without intermediate allocations, then atomically publishes the new revision.
    def upload(frame : Kino::Video::Frame) : Nil
      unless frame.width == @width && frame.height == @height
        raise ArgumentError.new(
          "Frame dimensions #{frame.width}x#{frame.height} do not match texture #{@width}x#{@height}"
        )
      end

      @last_pixel_format = frame.pixel_format
      @last_color_space = frame.color_space
      @last_color_range = frame.color_range

      @streaming_texture.write do |back_rgba|
        frame.to_rgba(back_rgba)
      end
      @frames_uploaded &+= 1
    end
  end
end
