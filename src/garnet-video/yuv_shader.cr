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

    # Metal Shading Language (MSL) fragment shader converting NV12 (Y + UV) to linear RGBA8.
    MSL_NV12 = <<-MSL
      #include <metal_stdlib>
      using namespace metal;

      struct YuvIn {
        float2 uv [[user(locn0)]];
      };

      struct YuvParams {
        float y_offset;
        float y_scale;
        float cr_to_r;
        float cb_to_g;
        float cr_to_g;
        float cb_to_b;
      };

      static inline float3 srgb_to_linear(float3 c) {
        float3 lo = c / 12.92;
        float3 hi = pow((c + 0.055) / 1.055, float3(2.4));
        return select(lo, hi, c >= 0.04045);
      }

      fragment float4 yuv_nv12_to_rgba(
        YuvIn in [[stage_in]],
        texture2d<float> tex_y [[texture(0)]],
        texture2d<float> tex_uv [[texture(1)]],
        sampler samp [[sampler(0)]],
        constant YuvParams &params [[buffer(4)]]
      ) {
        float y = (tex_y.sample(samp, in.uv).r - params.y_offset) * params.y_scale;
        float2 cbcr = tex_uv.sample(samp, in.uv).rg - float2(0.5, 0.5);
        float r = y + params.cr_to_r * cbcr.y;
        float g = y - params.cb_to_g * cbcr.x - params.cr_to_g * cbcr.y;
        float b = y + params.cb_to_b * cbcr.x;
        return float4(srgb_to_linear(saturate(float3(r, g, b))), 1.0);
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

    # GLSL 330 core fragment shader converting NV12 (Y + UV) to linear RGBA8 (OpenGL Draw2D).
    GLSL_NV12 = <<-GLSL
      #version 330 core
      in vec2 garnet_varying0;
      layout(location = 0) out vec4 frag_color;
      uniform sampler2D garnet_sampler0;
      uniform sampler2D garnet_sampler1;
      layout(std140) uniform garnet_block4 {
        float u_y_offset;
        float u_y_scale;
        float u_cr_to_r;
        float u_cb_to_g;
        float u_cr_to_g;
        float u_cb_to_b;
      };

      vec3 srgb_to_linear(vec3 c) {
        vec3 lo = c / 12.92;
        vec3 hi = pow((c + 0.055) / 1.055, vec3(2.4));
        return mix(lo, hi, step(vec3(0.04045), c));
      }

      void main() {
        float y = (texture(garnet_sampler0, garnet_varying0).r - u_y_offset) * u_y_scale;
        vec2 cbcr = texture(garnet_sampler1, garnet_varying0).rg - vec2(0.5, 0.5);
        vec3 rgb = clamp(vec3(
          y + u_cr_to_r * cbcr.y,
          y - u_cb_to_g * cbcr.x - u_cr_to_g * cbcr.y,
          y + u_cb_to_b * cbcr.x
        ), 0.0, 1.0);
        frag_color = vec4(srgb_to_linear(rgb), 1.0);
      }
      GLSL

    # HLSL SM 5.1 fragment shader converting NV12 (Y + UV) to RGBA8 (D3D12).
    HLSL_NV12 = <<-HLSL
      Texture2D tex_y  : register(t0);
      Texture2D tex_uv : register(t1);
      SamplerState samp : register(s0);
      cbuffer YuvParams : register(b4) {
        float y_offset;
        float y_scale;
        float cr_to_r;
        float cb_to_g;
        float cr_to_g;
        float cb_to_b;
      };

      float4 yuv_nv12_to_rgba(float2 uv : TEXCOORD0) : SV_Target {
        float y = (tex_y.Sample(samp, uv).r - y_offset) * y_scale;
        float2 cbcr = tex_uv.Sample(samp, uv).rg - float2(0.5, 0.5);
        float3 rgb = float3(
          y + cr_to_r * cbcr.y,
          y - cb_to_g * cbcr.x - cr_to_g * cbcr.y,
          y + cb_to_b * cbcr.x
        );
        return float4(saturate(rgb), 1.0);
      }
      HLSL

    # Builds a `Graphics::CanvasShader2D` configured with *params* for GPU NV12
    # (Y + UV plane) conversion across Metal, OpenGL, and D3D12 backends.
    def self.shader(params : Params) : Graphics::CanvasShader2D
      Graphics::CanvasShader2D.new(
        "yuv_nv12_to_rgba",
        glsl: GLSL_NV12,
        metal: MSL_NV12,
        hlsl: HLSL_NV12,
      )
        .with_param("y_offset", params.y_offset)
        .with_param("y_scale", params.y_scale)
        .with_param("cr_to_r", params.cr_to_r)
        .with_param("cb_to_g", params.cb_to_g)
        .with_param("cr_to_g", params.cr_to_g)
        .with_param("cb_to_b", params.cb_to_b)
    end

    # Builds a `Graphics::CanvasShaderPass` binding *uv_texture* as the secondary
    # chroma texture (`maskImage` slot 1) and packing *params* into the uniform buffer.
    def self.pass(uv_texture : Graphics::Texture, params : Params) : Graphics::CanvasShaderPass
      shader(params).pass(secondary: uv_texture)
    end
  end
end
