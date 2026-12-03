require "io/byte_format"

module Garnet::Video
  # Metadata for one sample inside an ISO-BMFF / MP4 track.
  record Mp4Sample, offset : UInt64, size : UInt32, pts : Float64, duration : Float64

  # Parsed track header and sample table from an MP4 container.
  class Mp4Track
    getter codec : String
    getter width : Int32
    getter height : Int32
    getter timescale : UInt32
    getter samples : Array(Mp4Sample)

    def initialize(@codec : String, @width : Int32, @height : Int32,
                   @timescale : UInt32, @samples : Array(Mp4Sample))
    end

    def duration : Float64
      @samples.sum(&.duration)
    end
  end

  # Pure-Crystal ISO-BMFF / MP4 box reader (`ftyp`, `moov`, `mvhd`, `trak`,
  # `tkhd`, `mdia`, `mdhd`, `minf`, `stbl`, `stsd`, `stts`, `stsz`, `stco`, `co64`).
  class Mp4Reader
    getter major_brand : String
    getter timescale : UInt32
    getter duration_units : UInt64
    getter tracks : Array(Mp4Track)
    @data : Bytes

    def initialize(@data : Bytes)
      @major_brand = ""
      @timescale = 1000_u32
      @duration_units = 0_u64
      @tracks = [] of Mp4Track
      parse_boxes(0, @data.size)
    end

    def duration : Float64
      return 0.0 if @timescale == 0
      @duration_units.to_f64 / @timescale.to_f64
    end

    def video_track : Mp4Track?
      @tracks.find { |track| track.width > 0 && track.height > 0 }
    end

    def read_sample(sample : Mp4Sample) : Bytes
      start = sample.offset.to_i
      len = sample.size.to_i
      raise IndexError.new("MP4 sample buf of bounds") if start < 0 || start + len > @data.size
      @data[start, len]
    end

    private def parse_boxes(start : Int32, finish : Int32) : Nil
      pos = start
      while pos + 8 <= finish
        box_size = read_u32(pos).to_i
        box_type = String.new(@data[pos + 4, 4])
        header = 8
        if box_size == 1 && pos + 16 <= finish
          box_size = read_u64(pos + 8).to_i
          header = 16
        elsif box_size == 0
          box_size = finish - pos
        end
        break if box_size < header || pos + box_size > finish
        payload_start = pos + header
        payload_end = pos + box_size
        dispatch_top_box(box_type, payload_start, payload_end)
        pos = payload_end
      end
    end

    private def dispatch_top_box(box_type : String, start : Int32, finish : Int32) : Nil
      case box_type
      when "ftyp"
        @major_brand = String.new(@data[start, 4]) if start + 4 <= finish
      when "moov"
        parse_moov(start, finish)
      end
    end

    private def parse_moov(start : Int32, finish : Int32) : Nil
      each_child_box(start, finish) do |kind, bstart, bend|
        case kind
        when "mvhd" then parse_mvhd(bstart, bend)
        when "trak" then parse_trak(bstart, bend)
        end
      end
    end

    private def parse_mvhd(start : Int32, finish : Int32) : Nil
      return if start + 20 > finish
      version = @data[start]
      if version == 1 && start + 32 <= finish
        @timescale = read_u32(start + 20)
        @duration_units = read_u64(start + 24)
      else
        @timescale = read_u32(start + 12)
        @duration_units = read_u32(start + 16).to_u64
      end
    end

    private def parse_trak(start : Int32, finish : Int32) : Nil
      width = 0
      height = 0
      timescale = @timescale
      codec = ""
      sizes = [] of UInt32
      offsets = [] of UInt64
      deltas = [] of Tuple(UInt32, UInt32)

      each_child_box(start, finish) do |kind, bstart, bend|
        case kind
        when "tkhd"
          width, height = parse_tkhd(bstart, bend)
        when "mdia"
          timescale, codec, sizes, offsets, deltas = parse_mdia(bstart, bend, timescale)
        end
      end

      samples = build_samples(sizes, offsets, deltas, timescale)
      @tracks << Mp4Track.new(codec, width, height, timescale, samples) unless codec.empty?
    end

    private def parse_tkhd(start : Int32, finish : Int32) : Tuple(Int32, Int32)
      return {0, 0} if start + 84 > finish
      version = @data[start]
      dim_offset = version == 1 ? start + 88 : start + 76
      return {0, 0} if dim_offset + 8 > finish
      w = (read_u32(dim_offset) >> 16).to_i32
      h = (read_u32(dim_offset + 4) >> 16).to_i32
      {w, h}
    end

    private def parse_mdia(start : Int32, finish : Int32, default_ts : UInt32)
      ts = default_ts
      codec = ""
      sizes = [] of UInt32
      offsets = [] of UInt64
      deltas = [] of Tuple(UInt32, UInt32)
      each_child_box(start, finish) do |kind, bstart, bend|
        case kind
        when "mdhd" then ts = parse_mdhd(bstart, bend, ts)
        when "minf" then codec, sizes, offsets, deltas = parse_minf(bstart, bend)
        end
      end
      {ts, codec, sizes, offsets, deltas}
    end

    private def parse_mdhd(start : Int32, finish : Int32, fallback : UInt32) : UInt32
      return fallback if start + 16 > finish
      version = @data[start]
      offset = version == 1 ? start + 20 : start + 12
      offset + 4 <= finish ? read_u32(offset) : fallback
    end

    private def parse_minf(start : Int32, finish : Int32)
      codec = ""
      sizes = [] of UInt32
      offsets = [] of UInt64
      deltas = [] of Tuple(UInt32, UInt32)
      each_child_box(start, finish) do |kind, bstart, bend|
        if kind == "stbl"
          codec, sizes, offsets, deltas = parse_stbl(bstart, bend)
        end
      end
      {codec, sizes, offsets, deltas}
    end

    private def parse_stbl(start : Int32, finish : Int32)
      codec = ""
      sizes = [] of UInt32
      offsets = [] of UInt64
      deltas = [] of Tuple(UInt32, UInt32)
      each_child_box(start, finish) do |kind, bstart, bend|
        case kind
        when "stsd" then codec = parse_stsd(bstart, bend)
        when "stsz" then sizes = parse_stsz(bstart, bend)
        when "stco" then offsets = parse_stco(bstart, bend)
        when "co64" then offsets = parse_co64(bstart, bend)
        when "stts" then deltas = parse_stts(bstart, bend)
        end
      end
      {codec, sizes, offsets, deltas}
    end

    private def parse_stsd(start : Int32, finish : Int32) : String
      return "" if start + 16 > finish
      String.new(@data[start + 12, 4])
    end

    private def parse_stsz(start : Int32, finish : Int32) : Array(UInt32)
      return [] of UInt32 if start + 12 > finish
      sample_size = read_u32(start + 4)
      count = read_u32(start + 8).to_i
      return Array(UInt32).new(count, sample_size) if sample_size != 0
      buf = Array(UInt32).new(count)
      count.times do |idx|
        pos = start + 12 + idx * 4
        break if pos + 4 > finish
        buf << read_u32(pos)
      end
      buf
    end

    private def parse_stco(start : Int32, finish : Int32) : Array(UInt64)
      return [] of UInt64 if start + 8 > finish
      count = read_u32(start + 4).to_i
      buf = Array(UInt64).new(count)
      count.times do |idx|
        pos = start + 8 + idx * 4
        break if pos + 4 > finish
        buf << read_u32(pos).to_u64
      end
      buf
    end

    private def parse_co64(start : Int32, finish : Int32) : Array(UInt64)
      return [] of UInt64 if start + 8 > finish
      count = read_u32(start + 4).to_i
      buf = Array(UInt64).new(count)
      count.times do |idx|
        pos = start + 8 + idx * 8
        break if pos + 8 > finish
        buf << read_u64(pos)
      end
      buf
    end

    private def parse_stts(start : Int32, finish : Int32) : Array(Tuple(UInt32, UInt32))
      return [] of Tuple(UInt32, UInt32) if start + 8 > finish
      count = read_u32(start + 4).to_i
      buf = Array(Tuple(UInt32, UInt32)).new(count)
      count.times do |idx|
        pos = start + 8 + idx * 8
        break if pos + 8 > finish
        buf << {read_u32(pos), read_u32(pos + 4)}
      end
      buf
    end

    private def build_samples(sizes : Array(UInt32), offsets : Array(UInt64),
                              deltas : Array(Tuple(UInt32, UInt32)), timescale : UInt32) : Array(Mp4Sample)
      ts = timescale == 0 ? 1000.0 : timescale.to_f64
      durations = expand_deltas(deltas, sizes.size)
      samples = Array(Mp4Sample).new(sizes.size)
      pts = 0.0
      running_offset = offsets.first? || 0_u64
      sizes.each_with_index do |size, idx|
        off = idx < offsets.size ? offsets[idx] : running_offset
        dur = (durations[idx]? || 1_u32).to_f64 / ts
        samples << Mp4Sample.new(off, size, pts, dur)
        pts += dur
        running_offset = off + size.to_u64
      end
      samples
    end

    private def expand_deltas(deltas : Array(Tuple(UInt32, UInt32)), limit : Int32) : Array(UInt32)
      buf = [] of UInt32
      deltas.each do |(count, delta)|
        count.times do
          break if buf.size >= limit
          buf << delta
        end
      end
      buf
    end

    private def each_child_box(start : Int32, finish : Int32, & : String, Int32, Int32 ->) : Nil
      pos = start
      while pos + 8 <= finish
        sz = read_u32(pos).to_i
        kind = String.new(@data[pos + 4, 4])
        break if sz < 8 || pos + sz > finish
        yield kind, pos + 8, pos + sz
        pos += sz
      end
    end

    private def read_u32(pos : Int32) : UInt32
      IO::ByteFormat::BigEndian.decode(UInt32, @data[pos, 4])
    end

    private def read_u64(pos : Int32) : UInt64
      IO::ByteFormat::BigEndian.decode(UInt64, @data[pos, 8])
    end
  end

  # Minimal MP4 container builder for uncompressed RGBA8 (`"raw "`) test clips.
  module Mp4Writer
    def self.build_raw_mp4(width : Int32, height : Int32, fps : Int32, frames : Array(Bytes)) : Bytes
      timescale = (fps * 100).to_u32
      frame_delta = 100_u32
      total_dur = (frames.size * 100).to_u32
      ftyp = box("ftyp") { |io| io << "isom"; u32(io, 512_u32); io << "isomiso2" }
      mdat_payload = IO::Memory.new
      offsets = [] of UInt32
      base_mdat_offset = ftyp.size + 8
      frames.each do |frame|
        offsets << (base_mdat_offset + mdat_payload.size).to_u32
        mdat_payload.write(frame)
      end
      mdat = box("mdat", &.write(mdat_payload.to_slice))
      moov = build_moov(width, height, timescale, total_dur, frame_delta, frames, offsets)
      buf = IO::Memory.new
      buf.write(ftyp)
      buf.write(mdat)
      buf.write(moov)
      buf.to_slice
    end

    private def self.build_moov(width : Int32, height : Int32, timescale : UInt32,
                                total_dur : UInt32, frame_delta : UInt32,
                                frames : Array(Bytes), offsets : Array(UInt32)) : Bytes
      mvhd = box("mvhd") do |io|
        io.write(Bytes.new(12, 0_u8))
        u32(io, timescale)
        u32(io, total_dur)
        io.write(Bytes.new(80, 0_u8))
      end
      tkhd = box("tkhd") do |io|
        io.write(Bytes.new(76, 0_u8))
        u32(io, width.to_u32 << 16)
        u32(io, height.to_u32 << 16)
      end
      mdhd = box("mdhd") do |io|
        io.write(Bytes.new(12, 0_u8))
        u32(io, timescale)
        u32(io, total_dur)
        io.write(Bytes.new(4, 0_u8))
      end
      stsd = box("stsd") do |io|
        u32(io, 0_u32); u32(io, 1_u32); u32(io, 16_u32); io << "raw "; u32(io, 0_u32)
      end
      stts = box("stts") do |io|
        u32(io, 0_u32); u32(io, 1_u32); u32(io, frames.size.to_u32); u32(io, frame_delta)
      end
      stsz = box("stsz") do |io|
        u32(io, 0_u32); u32(io, 0_u32); u32(io, frames.size.to_u32)
        frames.each { |frame| u32(io, frame.size.to_u32) }
      end
      stco = box("stco") do |io|
        u32(io, 0_u32); u32(io, offsets.size.to_u32)
        offsets.each { |off| u32(io, off) }
      end
      stbl = box("stbl") { |io| io.write(stsd); io.write(stts); io.write(stsz); io.write(stco) }
      minf = box("minf", &.write(stbl))
      mdia = box("mdia") { |io| io.write(mdhd); io.write(minf) }
      trak = box("trak") { |io| io.write(tkhd); io.write(mdia) }
      box("moov") { |io| io.write(mvhd); io.write(trak) }
    end

    private def self.box(fourcc : String, & : IO::Memory ->) : Bytes
      body = IO::Memory.new
      yield body
      payload = body.to_slice
      buf = IO::Memory.new
      u32(buf, (payload.size + 8).to_u32)
      buf << fourcc
      buf.write(payload)
      buf.to_slice
    end

    private def self.u32(io : IO, value : UInt32) : Nil
      IO::ByteFormat::BigEndian.encode(value, io)
    end
  end

  # Pure-Crystal BT.709 / BT.601 YUV420p -> RGBA8 color converter.
  module ColorConvert
    def self.yuv420_to_rgba(y_plane : Bytes, u_plane : Bytes, v_plane : Bytes,
                            width : Int32, height : Int32, dest : Bytes) : Nil
      uv_w = (width + 1) // 2
      height.times do |row|
        y_row = row * width
        uv_row = (row // 2) * uv_w
        width.times do |col|
          yv = y_plane[y_row + col].to_f32
          uv_idx = uv_row + (col // 2)
          uv = u_plane[uv_idx].to_f32 - 128_f32
          vv = v_plane[uv_idx].to_f32 - 128_f32
          dst = (y_row + col) * 4
          dest[dst] = clamp_u8(yv + 1.402_f32 * vv)
          dest[dst + 1] = clamp_u8(yv - 0.344136_f32 * uv - 0.714136_f32 * vv)
          dest[dst + 2] = clamp_u8(yv + 1.772_f32 * uv)
          dest[dst + 3] = 255_u8
        end
      end
    end

    private def self.clamp_u8(value : Float32) : UInt8
      value.clamp(0_f32, 255_f32).round.to_u8
    end
  end
end
