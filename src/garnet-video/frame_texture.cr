module Garnet::Video
  # Manages binding decoded `Kino::Video::Frame`s (`NV12`, `I420`, or `RGBA8`)
  # into a standard `Garnet::Graphics::Texture` / `TextureRegion` via
  # double-buffered `Garnet::Graphics::StreamingTexture`.
  #
  # When `gpu_yuv: true` is enabled, planar `NV12` and `I420` frames upload
  # luma (Y) and half-resolution chroma (UV) planes directly without running CPU
  # YUV→RGBA color conversion, and `#material` returns a `Graphics::Material`
  # bound to `YuvShader.pass` (`Graphics::CanvasShaderPass`). `RGBA8` frames and
  # `gpu_yuv: false` use the standard RGBA `StreamingTexture`.
  class FrameTexture
    getter width : Int32
    getter height : Int32
    getter streaming_texture : Graphics::StreamingTexture
    getter y_streaming_texture : Graphics::StreamingTexture? = nil
    getter uv_streaming_texture : Graphics::StreamingTexture? = nil
    getter? gpu_yuv : Bool
    getter? gpu_yuv_active : Bool = false
    getter last_pixel_format : Kino::Video::PixelFormat = Kino::Video::PixelFormat::RGBA8
    getter last_color_space : Kino::Video::ColorSpace = Kino::Video::ColorSpace::BT709
    getter last_color_range : Kino::Video::ColorRange = Kino::Video::ColorRange::Limited
    getter frames_uploaded : UInt64 = 0_u64
    getter gpu_yuv_frames : UInt64 = 0_u64

    def initialize(@width : Int32, @height : Int32, *, mipmaps : Bool = false, @gpu_yuv : Bool = false)
      raise ArgumentError.new("Video texture dimensions must be positive") unless @width > 0 && @height > 0
      @streaming_texture = Graphics::StreamingTexture.new(@width, @height, mipmaps: mipmaps)
      if @gpu_yuv
        chroma_w = (@width + 1) // 2
        chroma_h = (@height + 1) // 2
        @y_streaming_texture = Graphics::StreamingTexture.new(@width, @height, color_space: Graphics::ColorSpace::Linear)
        @uv_streaming_texture = Graphics::StreamingTexture.new(chroma_w, chroma_h, color_space: Graphics::ColorSpace::Linear)
      end
    end

    def texture : Graphics::Texture
      @streaming_texture.texture
    end

    def region : Graphics::TextureRegion
      @streaming_texture.region
    end

    def y_texture : Graphics::Texture?
      @y_streaming_texture.try(&.texture)
    end

    def uv_texture : Graphics::Texture?
      @uv_streaming_texture.try(&.texture)
    end

    def revision : UInt64
      if @gpu_yuv_active && (y_tex = @y_streaming_texture)
        y_tex.revision
      else
        @streaming_texture.revision
      end
    end

    def shader_params : YuvShader::Params
      YuvShader::Params.for(@last_color_space, @last_color_range)
    end

    # Returns a `Graphics::Material` ready to draw this video frame. When
    # `gpu_yuv_active?` is true, binds the planar Y texture as primary and the
    # half-resolution UV texture + `YuvShader::Params` via `CanvasShaderPass`.
    def material : Graphics::Material
      if @gpu_yuv_active && (y_tex = @y_streaming_texture) && (uv_tex = @uv_streaming_texture)
        pass = YuvShader.pass(uv_tex.texture, shader_params)
        Graphics::Material.new(y_tex.region, Graphics::Sampler.new(Graphics::Filter::Linear), effect: pass)
      else
        Graphics::Material.new(region, Graphics::Sampler.new(Graphics::Filter::Linear))
      end
    end

    # Binds *frame* directly into the double-buffered `StreamingTexture` back buffer
    # without intermediate allocations, then atomically publishes the new revision.
    # In `gpu_yuv: true` mode, planar NV12/I420 frames upload Y and UV planes directly
    # without CPU YUV->RGBA conversion.
    def upload(frame : Kino::Video::Frame) : Nil
      unless frame.width == @width && frame.height == @height
        raise ArgumentError.new(
          "Frame dimensions #{frame.width}x#{frame.height} do not match texture #{@width}x#{@height}"
        )
      end

      @last_pixel_format = frame.pixel_format
      @last_color_space = frame.color_space
      @last_color_range = frame.color_range

      if @gpu_yuv && (frame.pixel_format.nv12? || frame.pixel_format.i420?)
        upload_yuv_planes(frame)
        @gpu_yuv_active = true
        @gpu_yuv_frames &+= 1
      else
        @gpu_yuv_active = false
        @streaming_texture.write do |back_rgba|
          frame.to_rgba(back_rgba)
        end
      end
      @frames_uploaded &+= 1
    end

    private def upload_yuv_planes(frame : Kino::Video::Frame) : Nil
      y_tex = @y_streaming_texture || return
      uv_tex = @uv_streaming_texture || return

      y_plane = frame.planes[0]
      y_stride = frame.strides[0]
      y_tex.write do |dst|
        pack_luma_plane(y_plane, y_stride, dst)
      end

      if frame.pixel_format.nv12?
        uv_plane = frame.planes[1]
        uv_stride = frame.strides[1]
        uv_tex.write { |dst| pack_nv12_chroma(uv_plane, uv_stride, dst) }
      else
        u_plane = frame.planes[1]
        v_plane = frame.planes[2]
        u_stride = frame.strides[1]
        v_stride = frame.strides[2]
        uv_tex.write { |dst| pack_i420_chroma(u_plane, u_stride, v_plane, v_stride, dst) }
      end
    end

    private def pack_luma_plane(src : Bytes, stride : Int32, dst : Bytes) : Nil
      @height.times do |row|
        src_row = row * stride
        dst_row = row * @width * 4
        @width.times do |col|
          luma = src.unsafe_fetch(src_row + col)
          off = dst_row + col * 4
          dst.unsafe_put(off, luma)
          dst.unsafe_put(off + 1, luma)
          dst.unsafe_put(off + 2, luma)
          dst.unsafe_put(off + 3, 255_u8)
        end
      end
    end

    private def pack_nv12_chroma(src : Bytes, stride : Int32, dst : Bytes) : Nil
      chroma_w = (@width + 1) // 2
      chroma_h = (@height + 1) // 2
      chroma_h.times do |row|
        src_row = row * stride
        dst_row = row * chroma_w * 4
        chroma_w.times do |col|
          src_off = src_row + col * 2
          dst_off = dst_row + col * 4
          dst.unsafe_put(dst_off, src.unsafe_fetch(src_off))
          dst.unsafe_put(dst_off + 1, src.unsafe_fetch(src_off + 1))
          dst.unsafe_put(dst_off + 2, 0_u8)
          dst.unsafe_put(dst_off + 3, 255_u8)
        end
      end
    end

    private def pack_i420_chroma(u_src : Bytes, u_stride : Int32, v_src : Bytes, v_stride : Int32, dst : Bytes) : Nil
      chroma_w = (@width + 1) // 2
      chroma_h = (@height + 1) // 2
      chroma_h.times do |row|
        u_row = row * u_stride
        v_row = row * v_stride
        dst_row = row * chroma_w * 4
        chroma_w.times do |col|
          dst_off = dst_row + col * 4
          dst.unsafe_put(dst_off, u_src.unsafe_fetch(u_row + col))
          dst.unsafe_put(dst_off + 1, v_src.unsafe_fetch(v_row + col))
          dst.unsafe_put(dst_off + 2, 0_u8)
          dst.unsafe_put(dst_off + 3, 255_u8)
        end
      end
    end
  end
end
