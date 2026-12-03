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
  it "parses ISO-BMFF MP4 containers and decodes frames accurately into StreamingTexture" do
    red = solid_rgba(4, 4, 255_u8, 0_u8, 0_u8)
    green = solid_rgba(4, 4, 0_u8, 255_u8, 0_u8)
    blue = solid_rgba(4, 4, 0_u8, 0_u8, 255_u8)
    mp4 = Garnet::Video::Mp4Writer.build_raw_mp4(4, 4, 10, [red, green, blue])

    decoder = Garnet::Video::Mp4Decoder.new(mp4)
    decoder.width.should eq(4)
    decoder.height.should eq(4)
    decoder.frame_count.should eq(3)
    decoder.duration.should be_close(0.3, 1e-6)

    player = Garnet::Video::Player.new(decoder)
    player.play
    player.frame_index.should eq(0)

    captured = Bytes.new(64)
    rev = player.streaming_texture.upload_since(0_u64) { |pixels| captured.copy_from(pixels) }
    rev.should be > 1_u64
    {captured[0], captured[1], captured[2], captured[3]}.should eq({255_u8, 0_u8, 0_u8, 255_u8})

    # Advance to frame 1 (0.12s -> green)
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
  end

  it "converts YUV420p planes to RGBA8 and feeds synchronized PCM audio into AudioRing" do
    y = Bytes.new(16, 235_u8)
    u = Bytes.new(4, 128_u8)
    v = Bytes.new(4, 128_u8)
    rgba = Bytes.new(64)
    Garnet::Video::ColorConvert.yuv420_to_rgba(y, u, v, 4, 4, rgba)
    rgba[0].should eq(235_u8)
    rgba[1].should eq(235_u8)
    rgba[2].should eq(235_u8)
    rgba[3].should eq(255_u8)

    frames = [
      Garnet::Video::DecodedFrame.new(0, 0.0, 0.05, solid_rgba(2, 2, 10_u8, 20_u8, 30_u8), [0.25_f32, -0.25_f32]),
      Garnet::Video::DecodedFrame.new(1, 0.05, 0.05, solid_rgba(2, 2, 40_u8, 50_u8, 60_u8), [0.5_f32, -0.5_f32]),
    ]
    player = Garnet::Video::Player.new(Garnet::Video::MemoryDecoder.new(2, 2, frames), looping: true)
    player.play
    player.audio_ring.drain(2).should eq([0.25_f32, -0.25_f32])

    player.advance(0.06).should be_true
    player.frame_index.should eq(1)
    player.audio_ring.drain(2).should eq([0.5_f32, -0.5_f32])

    # Looping wraps back to frame 0
    player.advance(0.05).should be_true
    player.frame_index.should eq(0)
  end
end
