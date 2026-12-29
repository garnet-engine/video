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
    @cached_yuv_key : Tuple(Kino::Video::ColorSpace, Kino::Video::ColorRange)? = nil
    @cached_yuv_material : Graphics::Material? = nil

    def initialize(@width : Int32, @height : Int32, *, mipmaps : Bool = false, @gpu_yuv : Bool = false)
      raise ArgumentError.new("Video texture dimensions must be positive") unless @width > 0 && @height > 0
      @streaming_texture = Graphics::StreamingTexture.new(@width, @height, mipmaps: mipmaps)
      if @gpu_yuv
        chroma_w = (@width + 1) // 2
        chroma_h = (@height + 1) // 2
        @y_streaming_texture = Graphics::StreamingTexture.new(
          @width, @height,
          color_space: Graphics::ColorSpace::Linear,
          format: Graphics::ColorFormat::R8,
        )
        @uv_streaming_texture = Graphics::StreamingTexture.new(
          chroma_w, chroma_h,
          color_space: Graphics::ColorSpace::Linear,
          format: Graphics::ColorFormat::RG8,
        )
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
        key = {@last_color_space, @last_color_range}
        if @cached_yuv_key == key && (cached = @cached_yuv_material)
          return cached
        end
        pass = YuvShader.pass(uv_tex.texture, shader_params)
        mat = Graphics::Material.new(y_tex.region, Graphics::Sampler.new(Graphics::Filter::Linear), effect: pass)
        @cached_yuv_key = key
        @cached_yuv_material = mat
        mat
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
        if surface = frame.native_surface
          upload_iosurface_planes(surface)
        else
          upload_yuv_planes(frame)
        end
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

    private def upload_iosurface_planes(surface : Kino::Video::NativeSurface) : Nil
      y_tex = @y_streaming_texture || return
      uv_tex = @uv_streaming_texture || return
      keep = -> { surface.io_surface; nil }
      y_tex.update_iosurface(surface.io_surface, 0, keepalive: keep)
      uv_tex.update_iosurface(surface.io_surface, 1, keepalive: keep)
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
      if stride == @width
        dst[0, @width * @height].copy_from(src[0, @width * @height])
      else
        @height.times do |row|
          dst[row * @width, @width].copy_from(src[row * stride, @width])
        end
      end
    end

    private def pack_nv12_chroma(src : Bytes, stride : Int32, dst : Bytes) : Nil
      chroma_w = (@width + 1) // 2
      chroma_h = (@height + 1) // 2
      row_bytes = chroma_w * 2
      if stride == row_bytes
        dst[0, row_bytes * chroma_h].copy_from(src[0, row_bytes * chroma_h])
      else
        chroma_h.times do |row|
          dst[row * row_bytes, row_bytes].copy_from(src[row * stride, row_bytes])
        end
      end
    end

    private def pack_i420_chroma(u_src : Bytes, u_stride : Int32, v_src : Bytes, v_stride : Int32, dst : Bytes) : Nil
      chroma_w = (@width + 1) // 2
      chroma_h = (@height + 1) // 2
      dst_ptr = dst.to_unsafe
      u_ptr = u_src.to_unsafe
      v_ptr = v_src.to_unsafe
      chroma_h.times do |row|
        u_row = u_ptr + row * u_stride
        v_row = v_ptr + row * v_stride
        d_row = dst_ptr + row * chroma_w * 2
        chroma_w.times do |col|
          d_row[col * 2] = u_row[col]
          d_row[col * 2 + 1] = v_row[col]
        end
      end
    end
  end
end
