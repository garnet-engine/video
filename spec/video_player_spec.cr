require "spec"
require "../src/garnet-video"

private def solid_rgba(width : Int32, height : Int32, r : UInt8, g : UInt8, b : UInt8, a : UInt8 = 255_u8) : Bytes
  bytes = Bytes.new(width * height * 4)
  (width * height).times do |idx|
    base = idx * 4
    bytes[base] = r
    bytes[base + 1] = g
    bytes[base + 2] = b
    bytes[base + 3] = a
  end
  bytes
end

describe Garnet::Video do
  it "plays a Kino::Video::Frame sequence into a Garnet texture with looping, pause, and seek" do
    red = Kino::Video::Frame.from_rgba(solid_rgba(4, 4, 255_u8, 0_u8, 0_u8), 4, 4, pts: 0.0, duration: 0.1, index: 0)
    green = Kino::Video::Frame.from_rgba(solid_rgba(4, 4, 0_u8, 255_u8, 0_u8), 4, 4, pts: 0.1, duration: 0.1, index: 1)
    blue = Kino::Video::Frame.from_rgba(solid_rgba(4, 4, 0_u8, 0_u8, 255_u8), 4, 4, pts: 0.2, duration: 0.1, index: 2)

    source = Garnet::Video::MemorySource.new(4, 4, [red, green, blue])
    player = Garnet::Video::Player.new(source, looping: true)
    player.play
    player.frame_index.should eq(0)

    captured = Bytes.new(64)
    rev = player.streaming_texture.upload_since(0_u64) { |pixels| captured.copy_from(pixels) }
    rev.should be > 1_u64
    {captured[0], captured[1], captured[2], captured[3]}.should eq({255_u8, 0_u8, 0_u8, 255_u8})

    # Advance to frame 1 (green)
    player.advance(0.12).should be_true
    player.frame_index.should eq(1)
    player.streaming_texture.upload_since(rev) { |pixels| captured.copy_from(pixels) }
    {captured[0], captured[1], captured[2]}.should eq({0_u8, 255_u8, 0_u8})

    # Pause freezes playback
    player.pause
    player.advance(0.5).should be_false
    player.frame_index.should eq(1)

    # Seek jumps directly to frame 2 (blue)
    player.seek(0.25)
    player.frame_index.should eq(2)
    player.streaming_texture.upload_since(0_u64) { |pixels| captured.copy_from(pixels) }
    {captured[0], captured[1], captured[2]}.should eq({0_u8, 0_u8, 255_u8})

    # Resume and loop back to frame 0 (red)
    player.play
    player.advance(0.1).should be_true
    player.frame_index.should eq(0)
  end

  it "binds planar NV12 and I420 frames and exposes GPU YUV shader params" do
    y_plane = Bytes.new(16, 235_u8)
    uv_plane = Bytes.new(8, 128_u8)
    nv12 = Kino::Video::Frame.new(
      4, 4, Kino::Video::PixelFormat::NV12,
      [y_plane, uv_plane], [4, 4],
      color_space: Kino::Video::ColorSpace::BT709,
      color_range: Kino::Video::ColorRange::Limited,
    )

    ft = Garnet::Video::FrameTexture.new(4, 4)
    ft.upload(nv12)
    ft.last_pixel_format.should eq(Kino::Video::PixelFormat::NV12)
    ft.frames_uploaded.should eq(1_u64)

    captured = Bytes.new(64)
    ft.streaming_texture.upload_since(0_u64) { |pixels| captured.copy_from(pixels) }
    captured[0].should be >= 250_u8
    captured[1].should be >= 250_u8
    captured[2].should be >= 250_u8
    captured[3].should eq(255_u8)

    params = ft.shader_params
    params.y_offset.should be_close(16.0_f32 / 255.0_f32, 1e-4_f32)
    Garnet::Video::YuvShader::MSL_NV12.should contain("yuv_nv12_to_rgba")
    Garnet::Video::YuvShader::WGSL_NV12.should contain("yuv_nv12_to_rgba")
    Garnet::Video::YuvShader::GLSL_NV12.should contain("u_tex_y")
  end

  it "decodes real H.264 MP4 streams via Kino::Video::Decoder into a Garnet texture" do
    width = 64
    height = 48
    fps = 15
    mp4_io = IO::Memory.new
    rec = Kino::Recorder.new(mp4_io, width: width, height: height, fps: fps, gop_size: 5, accept_audio: false, fragmented: false)
    rgb = Bytes.new(width * height * 3)
    5.times do |frame_idx|
      height.times do |row|
        width.times do |col|
          off = (row * width + col) * 3
          rgb[off] = ((col * 4 + frame_idx * 30) & 0xFF).to_u8
          rgb[off + 1] = ((row * 5) & 0xFF).to_u8
          rgb[off + 2] = 100_u8
        end
      end
      rec.write_rgb(rgb, width, height)
    end
    rec.finish
    mp4_bytes = mp4_io.to_slice

    [false, true].each do |use_hw|
      player = Garnet::Video::Player.open(mp4_bytes, hardware: use_hw)
      begin
        player.width.should eq(width)
        player.height.should eq(height)
        player.play
        player.frame_index.should eq(0)

        captured = Bytes.new(width * height * 4)
        rev = player.streaming_texture.upload_since(0_u64) { |pixels| captured.copy_from(pixels) }
        rev.should be > 1_u64
        captured.any? { |byte| byte != 0_u8 && byte != 255_u8 }.should be_true

        player.advance(0.15).should be_true
        player.frame_index.should be >= 1
        player.seek(0.0)
        player.frame_index.should eq(0)
      ensure
        player.close
      end
    end
  end
end
