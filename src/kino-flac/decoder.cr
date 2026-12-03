module Kino::FLAC
  # Pure-Crystal RFC 9639 streaming FLAC decoder operating on any Crystal `IO`.
  # Decodes CONSTANT, VERBATIM, FIXED (orders 0..4), and LPC (orders 1..32) subframes,
  # RICE & RICE2 residual partitions, wasted bits, and all channel assignments
  # (independent, left-side, right-side, mid-side) with CRC-8 & CRC-16 verification.
  class Decoder
    record SeekPoint, sample_number : Int64, stream_offset : Int64, frame_samples : Int32

    getter sample_rate : Int32 = 0
    getter channels : Int32 = 0
    getter bits_per_sample : Int32 = 0
    getter total_frames : Int64? = nil
    getter current_frame : Int64 = 0_i64

    @io : IO
    @br : BitReader
    @audio_offset : Int64? = nil
    @seek_points = [] of SeekPoint
    @decoded_block : Slice(Float32) = Slice(Float32).empty
    @block_frames : Int32 = 0
    @block_cursor : Int32 = 0
    @eof : Bool = false

    def initialize(@io : IO)
      @br = BitReader.new(@io)
      parse_metadata!
    end

    # Seeks to zero-based PCM frame *frame* (requires a seekable `IO`).
    def seek(frame : Int64) : Nil
      raise ArgumentError.new("FLAC seek frame must be non-negative") if frame < 0
      audio_start = @audio_offset || raise Error.new("Cannot seek non-seekable FLAC stream")
      target = if tf = @total_frames
                 frame > tf ? tf : frame
               else
                 frame
               end

      # Pick closest seekpoint <= target if SEEKTABLE is present
      start_offset = audio_start
      start_sample = 0_i64
      @seek_points.each do |sp|
        if sp.sample_number <= target && sp.sample_number >= start_sample
          start_sample = sp.sample_number
          start_offset = audio_start + sp.stream_offset
        end
      end

      @io.pos = start_offset
      @br.reset_buffer
      @block_frames = 0
      @block_cursor = 0
      @current_frame = start_sample
      @eof = false

      # Fast-forward through frames until we reach the exact target sample
      while @current_frame < target
        break unless decode_next_frame!
        if @current_frame + @block_frames <= target
          @current_frame += @block_frames
          @block_cursor = @block_frames
        else
          skip = (target - @current_frame).to_i
          @block_cursor = skip
          @current_frame = target
          break
        end
      end
    end

    # Decodes up to `buffer.size // channels` interleaved `Float32` PCM frames
    # into *buffer* (values in `[-1.0, 1.0]`). Returns frames read (`0` at EOF).
    def read(buffer : Slice(Float32)) : Int32
      raise ArgumentError.new("Output buffer size must be a multiple of channels (#{@channels})") unless buffer.size % @channels == 0
      requested = buffer.size // @channels
      written = 0

      while written < requested
        if @block_cursor >= @block_frames
          break unless decode_next_frame!
        end
        avail = @block_frames - @block_cursor
        take = Math.min(avail, requested - written)
        n = take * @channels
        buffer[written * @channels, n].copy_from(@decoded_block[@block_cursor * @channels, n])
        @block_cursor += take
        @current_frame += take
        written += take
      end

      written
    end

    private def parse_metadata! : Nil
      magic = Bytes.new(4)
      unless @br.read_bytes(magic) && String.new(magic) == "fLaC"
        raise Error.new("Not a FLAC stream (missing fLaC marker)")
      end

      found_streaminfo = false
      loop do
        header = @br.read_bits(8)
        is_last = (header & 0x80_u64) != 0
        block_type = (header & 0x7F_u64).to_i
        length = @br.read_bits(24).to_i

        case block_type
        when 0 # STREAMINFO
          raise Error.new("Invalid STREAMINFO length: #{length}") unless length == 34
          @br.read_bits(16) # min_block_size
          @br.read_bits(16) # max_block_size
          @br.read_bits(24) # min_frame_size
          @br.read_bits(24) # max_frame_size
          @sample_rate = @br.read_bits(20).to_i
          @channels = @br.read_bits(3).to_i + 1
          @bits_per_sample = @br.read_bits(5).to_i + 1
          total_samples = @br.read_bits(36).to_i64
          @total_frames = total_samples > 0 ? total_samples : nil
          md5 = Bytes.new(16)
          raise Error.new("Truncated STREAMINFO MD5") unless @br.read_bytes(md5)
          found_streaminfo = true
        when 3 # SEEKTABLE
          points = length // 18
          points.times do
            sample_num = @br.read_bits(64)
            offset = @br.read_bits(64)
            nsamp = @br.read_bits(16).to_i
            if sample_num != 0xFFFFFFFFFFFFFFFF_u64
              @seek_points << SeekPoint.new(sample_num.to_i64, offset.to_i64, nsamp)
            end
          end
          rem = length - points * 18
          rem.times { @br.read_byte }
        else
          length.times { @br.read_byte }
        end

        break if is_last
      end

      raise Error.new("Missing FLAC STREAMINFO block") unless found_streaminfo
      raise Error.new("Invalid FLAC stream parameters") unless @sample_rate > 0 && (1..8).includes?(@channels)

      # Record exact byte offset of first audio frame if underlying IO is seekable
      @audio_offset = begin
        # Synchronize @io.pos to our exact read cursor by computing buffered unread bytes
        # Since BitReader buffered ahead, compute offset cleanly via remaining bytes
        raw_pos = @io.pos.to_i64
        # Re-read unread count cleanly via helper
        raw_pos - unread_buffer_bytes
      rescue IO::Error
        nil
      end
    end

    private def unread_buffer_bytes : Int64
      # Reset @io.pos only when needed; we read exact offset by tracking in BitReader
      @br.unread_bytes.to_i64
    end

    private def decode_next_frame! : Bool
      return false if @eof
      @br.align_to_byte
      @br.reset_crc

      b0 = @br.read_byte?
      if b0.nil?
        @eof = true
        return false
      end
      b1 = @br.read_byte
      sync = ((b0.to_u16 << 8) | b1.to_u16)
      unless (sync & 0xFFFE_u16) == 0xFFF8_u16
        raise Error.new("Invalid FLAC frame sync code: 0x#{sync.to_s(16)}")
      end

      bs_sr = @br.read_byte
      bs_code = (bs_sr >> 4).to_i
      sr_code = (bs_sr & 0x0F_u8).to_i

      ch_ss = @br.read_byte
      ch_assign = (ch_ss >> 4).to_i
      ss_code = ((ch_ss >> 1) & 0x07_u8).to_i
      raise Error.new("Invalid FLAC frame header reserved bit") if (ch_ss & 1_u8) != 0

      # Frame or sample number (UTF-8 coded)
      @br.read_utf8_uint64

      block_size = decode_block_size(bs_code)
      frame_sr = decode_sample_rate(sr_code)
      @sample_rate = frame_sr if frame_sr > 0
      frame_bps = decode_sample_size(ss_code)

      expected_crc8 = @br.crc8
      actual_crc8 = @br.read_byte
      unless actual_crc8 == expected_crc8
        raise Error.new("FLAC frame header CRC-8 mismatch (expected 0x#{expected_crc8.to_s(16)}, got 0x#{actual_crc8.to_s(16)})")
      end

      frame_channels = ch_assign < 8 ? (ch_assign + 1) : 2
      channel_samples = Array(Array(Int64)).new(frame_channels) do |ch|
        extra_bit = case ch_assign
                    when  8 then ch == 1 ? 1 : 0 # left-side: side has +1 bit
                    when  9 then ch == 0 ? 1 : 0 # right-side: side has +1 bit
                    when 10 then ch == 1 ? 1 : 0 # mid-side: side has +1 bit
                    else         0
                    end
        decode_subframe(block_size, frame_bps + extra_bit)
      end

      # Channel decorrelation
      case ch_assign
      when 8 # left-side
        left, side = channel_samples[0], channel_samples[1]
        block_size.times { |i| side[i] = left[i] - side[i] }
      when 9 # right-side
        side, right = channel_samples[0], channel_samples[1]
        block_size.times { |i| side[i] = side[i] + right[i] }
      when 10 # mid-side
        mid, side = channel_samples[0], channel_samples[1]
        block_size.times do |i|
          m = mid[i]
          s = side[i]
          m = (m << 1) | (s & 1_i64)
          mid[i] = (m + s) >> 1
          side[i] = (m - s) >> 1
        end
      end

      @br.align_to_byte
      expected_crc16 = @br.crc16
      @br.stop_crc
      crc_hi = @br.read_byte.to_u16
      crc_lo = @br.read_byte.to_u16
      actual_crc16 = (crc_hi << 8) | crc_lo
      unless actual_crc16 == expected_crc16
        raise Error.new("FLAC frame footer CRC-16 mismatch (expected 0x#{expected_crc16.to_s(16)}, got 0x#{actual_crc16.to_s(16)})")
      end

      # Convert integer PCM samples to interleaved normalized Float32 [-1.0, 1.0]
      need = block_size * frame_channels
      @decoded_block = Slice(Float32).new(need) if @decoded_block.size < need
      scale = (1_i64 << (frame_bps - 1)).to_f64
      idx = 0
      block_size.times do |i|
        frame_channels.times do |ch|
          @decoded_block[idx] = (channel_samples[ch][i].to_f64 / scale).clamp(-1.0, 1.0).to_f32
          idx += 1
        end
      end
      @block_frames = block_size
      @block_cursor = 0
      true
    end

    private def decode_subframe(block_size : Int32, bps : Int32) : Array(Int64)
      pad = @br.read_bits(1)
      raise Error.new("Invalid FLAC subframe zero-pad bit") unless pad == 0
      sf_type = @br.read_bits(6).to_i
      has_wasted = @br.read_bits(1) == 1
      wasted = 0
      if has_wasted
        wasted = @br.read_unary.to_i + 1
      end
      eff_bps = bps - wasted

      out_samples = Array(Int64).new(block_size, 0_i64)
      if sf_type == 0 # CONSTANT
        val = @br.read_signed(eff_bps)
        block_size.times { |i| out_samples[i] = val }
      elsif sf_type == 1 # VERBATIM
        block_size.times { |i| out_samples[i] = @br.read_signed(eff_bps) }
      elsif sf_type >= 8 && sf_type <= 12 # FIXED (order 0..4)
        order = sf_type - 8
        order.times { |i| out_samples[i] = @br.read_signed(eff_bps) }
        decode_residuals(out_samples, block_size, order)
        restore_fixed(out_samples, block_size, order)
      elsif sf_type >= 32 # LPC (order 1..32)
        order = sf_type - 31
        order.times { |i| out_samples[i] = @br.read_signed(eff_bps) }
        qlp_prec = @br.read_bits(4).to_i + 1
        raise Error.new("Invalid FLAC LPC precision 16") if qlp_prec == 16
        qlp_shift = @br.read_signed(5).to_i
        coeffs = Array(Int64).new(order) { @br.read_signed(qlp_prec) }
        decode_residuals(out_samples, block_size, order)
        restore_lpc(out_samples, block_size, order, coeffs, qlp_shift)
      else
        raise Error.new("Unsupported FLAC subframe type: #{sf_type}")
      end

      if wasted > 0
        block_size.times { |i| out_samples[i] = out_samples[i] << wasted }
      end
      out_samples
    end

    private def decode_residuals(out_samples : Array(Int64), block_size : Int32, predictor_order : Int32) : Nil
      method = @br.read_bits(2).to_i
      raise Error.new("Unsupported FLAC residual coding method: #{method}") unless method == 0 || method == 1
      param_bits = method == 0 ? 4 : 5
      escape_code = method == 0 ? 15 : 31

      part_order = @br.read_bits(4).to_i
      partitions = 1 << part_order
      part_samples = block_size >> part_order
      idx = predictor_order

      partitions.times do |p|
        count = p == 0 ? (part_samples - predictor_order) : part_samples
        k = @br.read_bits(param_bits).to_i
        if k == escape_code
          raw_bits = @br.read_bits(5).to_i
          count.times do
            out_samples[idx] = raw_bits == 0 ? 0_i64 : @br.read_signed(raw_bits)
            idx += 1
          end
        else
          count.times do
            out_samples[idx] = @br.read_rice(k)
            idx += 1
          end
        end
      end
    end

    private def restore_fixed(s : Array(Int64), n : Int32, order : Int32) : Nil
      case order
      when 0
        # residual IS sample
      when 1
        (1...n).each { |i| s[i] += s[i - 1] }
      when 2
        (2...n).each { |i| s[i] += 2_i64 * s[i - 1] - s[i - 2] }
      when 3
        (3...n).each { |i| s[i] += 3_i64 * s[i - 1] - 3_i64 * s[i - 2] + s[i - 3] }
      when 4
        (4...n).each { |i| s[i] += 4_i64 * s[i - 1] - 6_i64 * s[i - 2] + 4_i64 * s[i - 3] - s[i - 4] }
      end
    end

    private def restore_lpc(s : Array(Int64), n : Int32, order : Int32, coeffs : Array(Int64), shift : Int32) : Nil
      (order...n).each do |i|
        sum = 0_i64
        order.times { |j| sum += coeffs[j] * s[i - j - 1] }
        s[i] += (sum >> shift)
      end
    end

    private def decode_block_size(code : Int32) : Int32
      case code
      when 1     then 192
      when 2..5  then 576 << (code - 2)
      when 6     then @br.read_byte.to_i + 1
      when 7     then ((@br.read_byte.to_i << 8) | @br.read_byte.to_i) + 1
      when 8..15 then 256 << (code - 8)
      else            raise Error.new("Invalid FLAC block size code: #{code}")
      end
    end

    private def decode_sample_rate(code : Int32) : Int32
      case code
      when  0 then @sample_rate
      when  1 then 88_200
      when  2 then 176_400
      when  3 then 192_000
      when  4 then 8_000
      when  5 then 16_000
      when  6 then 22_050
      when  7 then 24_000
      when  8 then 32_000
      when  9 then 44_100
      when 10 then 48_000
      when 11 then 96_000
      when 12 then @br.read_byte.to_i * 1000
      when 13 then (@br.read_byte.to_i << 8) | @br.read_byte.to_i
      when 14 then ((@br.read_byte.to_i << 8) | @br.read_byte.to_i) * 10
      else         raise Error.new("Invalid FLAC sample rate code: #{code}")
      end
    end

    private def decode_sample_size(code : Int32) : Int32
      case code
      when 0 then @bits_per_sample
      when 1 then 8
      when 2 then 12
      when 4 then 16
      when 5 then 20
      when 6 then 24
      when 7 then 32
      else        raise Error.new("Invalid FLAC sample size code: #{code}")
      end
    end
  end

  # Decodes an entire FLAC `IO` stream into interleaved `Float32` PCM.
  def self.decode(io : IO, *, max_frames : Int32? = nil) : Decoded
    dec = Decoder.new(io)
    if (limit = max_frames) && (tf = dec.total_frames)
      raise Error.new("FLAC exceeds max_frames limit (#{tf} > #{limit})") if tf > limit
    end
    samples = [] of Float32
    chunk = Slice(Float32).new(4096 * dec.channels)
    total = 0_i64
    while (frames = dec.read(chunk)) > 0
      total += frames
      if (limit = max_frames) && total > limit
        raise Error.new("FLAC exceeds max_frames limit (#{total} > #{limit})")
      end
      samples.concat(chunk[0, frames * dec.channels])
    end
    slice = Slice(Float32).new(samples.size)
    slice.copy_from(samples.to_unsafe, samples.size) unless samples.empty?
    Decoded.new(slice, dec.sample_rate, dec.channels, dec.bits_per_sample)
  end

  def self.decode(bytes : Bytes, *, max_frames : Int32? = nil) : Decoded
    decode(IO::Memory.new(bytes, writeable: false), max_frames: max_frames)
  end
end
