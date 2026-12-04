module Garnet::Video
  # Cross-platform GPU YUV (NV12 / I420) -> RGBA8 conversion shaders for
  # render-to-texture video playback without CPU color conversion.
  #
  # Both NV12 (2-plane: full-res R8 Y + half-res RG8 UV) and I420 (3-plane:
  # R8 Y, U, V) use 1.5 bytes/pixel (62.5% less CPU->GPU upload bandwidth than
  # RGBA8) and produce a standard Garnet RGBA8 texture usable fullscreen or
  # mapped onto any 2D sprite or 3D mesh material.
  module YuvShader
    # Uniform parameters for GPU YUV->RGB color conversion (BT.601 / BT.709 / BT.2020).
    struct Params
      getter y_offset : Float32
      getter y_scale : Float32
      getter cr_to_r : Float32
      getter cb_to_g : Float32
      getter cr_to_g : Float32
      getter cb_to_b : Float32

      def initialize(
        @y_offset : Float32,
        @y_scale : Float32,
        @cr_to_r : Float32,
        @cb_to_g : Float32,
        @cr_to_g : Float32,
        @cb_to_b : Float32,
      )
      end

      def self.for(color_space : Kino::Video::ColorSpace, color_range : Kino::Video::ColorRange) : Params
        limited = color_range.limited?
        y_off = limited ? (16.0_f32 / 255.0_f32) : 0.0_f32
        y_scale = limited ? (255.0_f32 / 219.0_f32) : 1.0_f32
        c_scale = limited ? (255.0_f32 / 224.0_f32) : 1.0_f32

        case color_space
        in .bt709?
          new(y_off, y_scale, 1.5748_f32 * c_scale, 0.1873_f32 * c_scale, 0.4681_f32 * c_scale, 1.8556_f32 * c_scale)
        in .bt2020?
          new(y_off, y_scale, 1.4746_f32 * c_scale, 0.1646_f32 * c_scale, 0.5714_f32 * c_scale, 1.8814_f32 * c_scale)
        in .bt601?
          new(y_off, y_scale, 1.4020_f32 * c_scale, 0.344136_f32 * c_scale, 0.714136_f32 * c_scale, 1.7720_f32 * c_scale)
        end
      end
    end

    # Metal Shading Language (MSL) fragment shader converting NV12 (Y + UV) to RGBA8.
    MSL_NV12 = <<-MSL
      #include <metal_stdlib>
      using namespace metal;

      struct YuvParams {
        float y_offset;
        float y_scale;
        float cr_to_r;
        float cb_to_g;
        float cr_to_g;
        float cb_to_b;
      };

      fragment float4 yuv_nv12_to_rgba(
        float2 uv [[stage_in]],
        texture2d<float> tex_y [[texture(0)]],
        texture2d<float> tex_uv [[texture(1)]],
        sampler samp [[sampler(0)]],
        constant YuvParams &params [[buffer(0)]]
      ) {
        float y = (tex_y.sample(samp, uv).r - params.y_offset) * params.y_scale;
        float2 cbcr = tex_uv.sample(samp, uv).rg - float2(0.5, 0.5);
        float r = y + params.cr_to_r * cbcr.y;
        float g = y - params.cb_to_g * cbcr.x - params.cr_to_g * cbcr.y;
        float b = y + params.cb_to_b * cbcr.x;
        return float4(saturate(float3(r, g, b)), 1.0);
      }
      MSL

    # WGSL fragment shader converting NV12 (Y + UV) to RGBA8 (Vulkan / D3D12 / WebGPU).
    WGSL_NV12 = <<-WGSL
      struct YuvParams {
        y_offset : f32,
        y_scale  : f32,
        cr_to_r  : f32,
        cb_to_g  : f32,
        cr_to_g  : f32,
        cb_to_b  : f32,
      };

      @group(0) @binding(0) var tex_y  : texture_2d<f32>;
      @group(0) @binding(1) var tex_uv : texture_2d<f32>;
      @group(0) @binding(2) var samp   : sampler;
      @group(0) @binding(3) var<uniform> params : YuvParams;

      @fragment
      fn yuv_nv12_to_rgba(@location(0) uv : vec2<f32>) -> @location(0) vec4<f32> {
        let y = (textureSample(tex_y, samp, uv).r - params.y_offset) * params.y_scale;
        let cbcr = textureSample(tex_uv, samp, uv).rg - vec2<f32>(0.5, 0.5);
        let rgb = vec3<f32>(
          y + params.cr_to_r * cbcr.y,
          y - params.cb_to_g * cbcr.x - params.cr_to_g * cbcr.y,
          y + params.cb_to_b * cbcr.x,
        );
        return vec4<f32>(clamp(rgb, vec3<f32>(0.0), vec3<f32>(1.0)), 1.0);
      }
      WGSL

    # GLSL 330 core fragment shader converting NV12 (Y + UV) to RGBA8 (OpenGL).
    GLSL_NV12 = <<-GLSL
      #version 330 core
      in vec2 v_uv;
      out vec4 frag_color;
      uniform sampler2D u_tex_y;
      uniform sampler2D u_tex_uv;
      uniform float u_y_offset;
      uniform float u_y_scale;
      uniform float u_cr_to_r;
      uniform float u_cb_to_g;
      uniform float u_cr_to_g;
      uniform float u_cb_to_b;

      void main() {
        float y = (texture(u_tex_y, v_uv).r - u_y_offset) * u_y_scale;
        vec2 cbcr = texture(u_tex_uv, v_uv).rg - vec2(0.5, 0.5);
        vec3 rgb = vec3(
          y + u_cr_to_r * cbcr.y,
          y - u_cb_to_g * cbcr.x - u_cr_to_g * cbcr.y,
          y + u_cb_to_b * cbcr.x
        );
        frag_color = vec4(clamp(rgb, 0.0, 1.0), 1.0);
      }
      GLSL
  end
end
