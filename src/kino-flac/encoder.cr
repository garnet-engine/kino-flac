require "digest/md5"

module Kino::FLAC
  # Pure-Crystal RFC 9639 FLAC lossless audio encoder operating on any Crystal `IO`.
  # Supports 16-bit and 24-bit PCM (`1..8` channels), Mid-Side stereo decorrelation,
  # adaptive CONSTANT / FIXED (orders 0..4) + Rice coding with VERBATIM fallback,
  # CRC-8/CRC-16 frame integrity, and PCM MD5 in `STREAMINFO` (when *io* is seekable).
  class Encoder
    DEFAULT_BLOCK_SIZE = 4096

    getter sample_rate : Int32
    getter channels : Int32
    getter bits_per_sample : Int32
    getter block_size : Int32
    getter frames_written : Int64 = 0_i64
    getter? finished : Bool = false

    @io : IO
    @streaminfo_pos : Int64? = nil
    @frame_number : UInt64 = 0_u64
    @min_frame_size : Int32 = Int32::MAX
    @max_frame_size : Int32 = 0
    @md5 : Digest::MD5
    @pending : Array(Array(Int32))

    def initialize(@io : IO, *, @sample_rate : Int32 = 48_000, @channels : Int32 = 2,
                   @bits_per_sample : Int32 = 16, @block_size : Int32 = DEFAULT_BLOCK_SIZE)
      raise ArgumentError.new("FLAC sample rate must be in 1..655350, got #{@sample_rate}") unless (1..655_350).includes?(@sample_rate)
      raise ArgumentError.new("FLAC channels must be in 1..8, got #{@channels}") unless (1..8).includes?(@channels)
      raise ArgumentError.new("FLAC bits_per_sample must be 16 or 24, got #{@bits_per_sample}") unless @bits_per_sample == 16 || @bits_per_sample == 24
      raise ArgumentError.new("FLAC block_size must be in 16..65535, got #{@block_size}") unless (16..65_535).includes?(@block_size)

      @md5 = Digest::MD5.new
      @pending = Array(Array(Int32)).new(@channels) { Array(Int32).new(@block_size) }
      write_stream_header
    end

    # Feeds interleaved `Float32` PCM samples in `[-1.0, 1.0]`.
    def write_interleaved(samples : Slice(Float32)) : Nil
      raise Error.new("FLAC encoder is already finished") if @finished
      raise ArgumentError.new("Interleaved sample count must be a multiple of channels (#{@channels})") unless samples.size % @channels == 0
      return if samples.empty?

      frames = samples.size // @channels
      scale = @bits_per_sample == 16 ? 32767.0 : 8_388_607.0
      lo = -(1 << (@bits_per_sample - 1))
      hi = (1 << (@bits_per_sample - 1)) - 1

      frames.times do |f|
        @channels.times do |ch|
          s = samples[f * @channels + ch]
          clamped = s.finite? ? s.clamp(-1.0_f32, 1.0_f32) : 0.0_f32
          @pending[ch] << (clamped.to_f64 * scale).round.to_i32.clamp(lo, hi)
        end
        if @pending[0].size >= @block_size
          flush_block(@block_size)
        end
      end
    end

    # Flushes any remaining PCM samples, backpatches `STREAMINFO` if seekable, and flushes *io*.
    def finish : Nil
      return if @finished
      rem = @pending[0].size
      flush_block(rem) if rem > 0

      if pos = @streaminfo_pos
        end_pos = @io.pos
        @io.pos = pos
        write_streaminfo_block(final: true)
        @io.pos = end_pos
      end
      @io.flush
      @finished = true
    end

    private def write_stream_header : Nil
      @io << "fLaC"
      @streaminfo_pos = begin
        @io.pos.to_i64
      rescue IO::Error
        nil
      end
      write_streaminfo_block(final: false)
    end

    private def write_streaminfo_block(final : Bool) : Nil
      bw = BitWriter.new(40)
      bw.write_bits(1_u64, 1) # is_last = true
      bw.write_bits(0_u64, 7) # block type = STREAMINFO (0)
      bw.write_bits(34_u64, 24)

      min_bs = @block_size.to_u64
      max_bs = @block_size.to_u64
      min_fs = (final && @min_frame_size != Int32::MAX) ? @min_frame_size.to_u64 : 0_u64
      max_fs = final ? @max_frame_size.to_u64 : 0_u64

      bw.write_bits(min_bs, 16)
      bw.write_bits(max_bs, 16)
      bw.write_bits(min_fs, 24)
      bw.write_bits(max_fs, 24)
      bw.write_bits(@sample_rate.to_u64, 20)
      bw.write_bits((@channels - 1).to_u64, 3)
      bw.write_bits((@bits_per_sample - 1).to_u64, 5)
      bw.write_bits(final ? @frames_written.to_u64 : 0_u64, 36)
      @io.write(bw.to_slice)

      if final
        @io.write(@md5.final)
      else
        @io.write(Bytes.new(16, 0_u8))
      end
    end

    private def flush_block(count : Int32) : Nil
      # Update MD5 with interleaved little-endian signed PCM bytes per RFC 9639
      bps_bytes = @bits_per_sample // 8
      md5_buf = Bytes.new(count * @channels * bps_bytes)
      idx = 0
      count.times do |i|
        @channels.times do |ch|
          v = @pending[ch][i]
          md5_buf[idx] = (v & 0xFF).to_u8
          md5_buf[idx + 1] = ((v >> 8) & 0xFF).to_u8
          if bps_bytes == 3
            md5_buf[idx + 2] = ((v >> 16) & 0xFF).to_u8
          end
          idx += bps_bytes
        end
      end
      @md5.update(md5_buf)

      # Extract block slices
      ch_data = Array(Array(Int32)).new(@channels) do |ch|
        arr = @pending[ch][0, count]
        @pending[ch].delete_at(0, count)
        arr
      end

      frame_bytes = encode_frame(ch_data, count, @frame_number)
      @io.write(frame_bytes)
      @min_frame_size = frame_bytes.size if frame_bytes.size < @min_frame_size
      @max_frame_size = frame_bytes.size if frame_bytes.size > @max_frame_size
      @frame_number += 1_u64
      @frames_written += count
    end

    private def encode_frame(ch_data : Array(Array(Int32)), count : Int32, frame_num : UInt64) : Bytes
      # Choose best channel assignment (independent vs mid-side for stereo)
      assignment = @channels - 1
      subframes_data = ch_data
      subframes_bps = Array(Int32).new(@channels, @bits_per_sample)

      if @channels == 2
        left = ch_data[0]
        right = ch_data[1]
        mid = Array(Int32).new(count) { |i| (left[i] + right[i]) >> 1 }
        side = Array(Int32).new(count) { |i| left[i] - right[i] }

        ind_bits = estimate_subframe_bits(left, @bits_per_sample) + estimate_subframe_bits(right, @bits_per_sample)
        ms_bits = estimate_subframe_bits(mid, @bits_per_sample) + estimate_subframe_bits(side, @bits_per_sample + 1)
        if ms_bits < ind_bits
          assignment = 10 # mid-side (1010)
          subframes_data = [mid, side]
          subframes_bps = [@bits_per_sample, @bits_per_sample + 1]
        end
      end

      # Build frame header
      hdr = BitWriter.new(16)
      hdr.write_bits(0x3FFE_u64, 14) # sync code
      hdr.write_bits(0_u64, 1)       # reserved
      hdr.write_bits(0_u64, 1)       # blocking strategy = fixed-blocksize (frame number)

      bs_code, bs_extra_bits, bs_extra_val = encode_block_size_code(count)
      sr_code, sr_extra_bits, sr_extra_val = encode_sample_rate_code(@sample_rate)
      ss_code = @bits_per_sample == 16 ? 4_u64 : 6_u64

      hdr.write_bits(bs_code, 4)
      hdr.write_bits(sr_code, 4)
      hdr.write_bits(assignment.to_u64, 4)
      hdr.write_bits(ss_code, 3)
      hdr.write_bits(0_u64, 1) # reserved
      hdr.write_bytes(CRC.encode_utf8(frame_num))
      hdr.write_bits(bs_extra_val, bs_extra_bits) if bs_extra_bits > 0
      hdr.write_bits(sr_extra_val, sr_extra_bits) if sr_extra_bits > 0

      hdr_bytes = hdr.to_slice
      crc8 = CRC.crc8(hdr_bytes)

      frame = BitWriter.new(count * @channels * 3 + 32)
      frame.write_bytes(hdr_bytes)
      frame.write_bits(crc8.to_u64, 8)

      subframes_data.each_with_index do |samples, idx|
        encode_subframe(frame, samples, subframes_bps[idx])
      end

      frame.align_to_byte
      body = frame.to_slice
      crc16 = CRC.crc16(body)
      out_io = IO::Memory.new(body.size + 2)
      out_io.write(body)
      out_io.write_byte(((crc16 >> 8) & 0xFF_u16).to_u8)
      out_io.write_byte((crc16 & 0xFF_u16).to_u8)
      out_io.to_slice
    end

    private def encode_block_size_code(n : Int32) : Tuple(UInt64, Int32, UInt64)
      case n
      when   192 then {1_u64, 0, 0_u64}
      when   576 then {2_u64, 0, 0_u64}
      when  1152 then {3_u64, 0, 0_u64}
      when  2304 then {4_u64, 0, 0_u64}
      when  4608 then {5_u64, 0, 0_u64}
      when   256 then {8_u64, 0, 0_u64}
      when   512 then {9_u64, 0, 0_u64}
      when  1024 then {10_u64, 0, 0_u64}
      when  2048 then {11_u64, 0, 0_u64}
      when  4096 then {12_u64, 0, 0_u64}
      when  8192 then {13_u64, 0, 0_u64}
      when 16384 then {14_u64, 0, 0_u64}
      when 32768 then {15_u64, 0, 0_u64}
      else
        if n <= 256
          {6_u64, 8, (n - 1).to_u64}
        else
          {7_u64, 16, (n - 1).to_u64}
        end
      end
    end

    private def encode_sample_rate_code(sr : Int32) : Tuple(UInt64, Int32, UInt64)
      case sr
      when  88_200 then {1_u64, 0, 0_u64}
      when 176_400 then {2_u64, 0, 0_u64}
      when 192_000 then {3_u64, 0, 0_u64}
      when   8_000 then {4_u64, 0, 0_u64}
      when  16_000 then {5_u64, 0, 0_u64}
      when  22_050 then {6_u64, 0, 0_u64}
      when  24_000 then {7_u64, 0, 0_u64}
      when  32_000 then {8_u64, 0, 0_u64}
      when  44_100 then {9_u64, 0, 0_u64}
      when  48_000 then {10_u64, 0, 0_u64}
      when  96_000 then {11_u64, 0, 0_u64}
      else
        if sr % 1000 == 0 && (sr // 1000) <= 255
          {12_u64, 8, (sr // 1000).to_u64}
        elsif sr <= 65_535
          {13_u64, 16, sr.to_u64}
        elsif sr % 10 == 0 && (sr // 10) <= 65_535
          {14_u64, 16, (sr // 10).to_u64}
        else
          {0_u64, 0, 0_u64} # get from STREAMINFO
        end
      end
    end

    private def estimate_subframe_bits(samples : Array(Int32), bps : Int32) : Int64
      return bps.to_i64 + 8 if constant_block?(samples)
      _, _, best_bits = choose_best_fixed(samples, bps)
      Math.min(best_bits, samples.size.to_i64 * bps + 8)
    end

    private def constant_block?(samples : Array(Int32)) : Bool
      return true if samples.empty?
      first = samples[0]
      samples.all? { |v| v == first }
    end

    private def encode_subframe(bw : BitWriter, samples : Array(Int32), bps : Int32) : Nil
      # 1. CONSTANT subframe
      if constant_block?(samples)
        bw.write_bits(0_u64, 1) # zero pad
        bw.write_bits(0_u64, 6) # CONSTANT (000000)
        bw.write_bits(0_u64, 1) # no wasted bits
        bw.write_signed(samples.empty? ? 0_i64 : samples[0].to_i64, bps)
        return
      end

      # 2. Pick best FIXED predictor (orders 0..4) vs VERBATIM
      order, rice_k, fixed_bits = choose_best_fixed(samples, bps)
      verbatim_bits = samples.size.to_i64 * bps + 8

      if order >= 0 && fixed_bits < verbatim_bits
        residuals = compute_fixed_residuals(samples, order)
        bw.write_bits(0_u64, 1)              # zero pad
        bw.write_bits((8 + order).to_u64, 6) # FIXED order (001xxx)
        bw.write_bits(0_u64, 1)              # no wasted bits
        order.times { |i| bw.write_signed(samples[i].to_i64, bps) }

        # Single partition (partition_order = 0) with RICE (00) or RICE2 (01)
        use_rice2 = rice_k >= 15
        bw.write_bits(use_rice2 ? 1_u64 : 0_u64, 2)
        bw.write_bits(0_u64, 4) # partition order = 0 (1 partition)
        bw.write_bits(rice_k.to_u64, use_rice2 ? 5 : 4)
        residuals.each { |r| bw.write_rice(r, rice_k) }
      else
        bw.write_bits(0_u64, 1) # zero pad
        bw.write_bits(1_u64, 6) # VERBATIM (000001)
        bw.write_bits(0_u64, 1) # no wasted bits
        samples.each { |s| bw.write_signed(s.to_i64, bps) }
      end
    end

    private def choose_best_fixed(samples : Array(Int32), bps : Int32) : Tuple(Int32, Int32, Int64)
      n = samples.size
      return {-1, 0, Int64::MAX} if n <= 4
      best_order = -1
      best_k = 0
      best_bits = Int64::MAX
      max_order = Math.min(4, n - 1)

      (0..max_order).each do |order|
        res = compute_fixed_residuals(samples, order)
        sum_abs = 0_i64
        max_abs = 0_i64
        res.each do |r|
          a = r.abs
          sum_abs += a
          max_abs = a if a > max_abs
        end
        # Avoid huge unary runs by choosing k from mean magnitude
        mean = sum_abs.to_f64 / Math.max(1, res.size)
        k = mean <= 1.0 ? 0 : Math.log2(mean).floor.to_i.clamp(0, 30)
        # Ensure worst-case quotient stays reasonable
        while k < 30 && ((max_abs << 1) >> k) > 1024
          k += 1
        end
        bits = 8_i64 + order.to_i64 * bps + 6_i64 + (k >= 15 ? 5_i64 : 4_i64)
        res.each do |r|
          folded = r >= 0 ? (r.to_u64 << 1) : (((-r - 1).to_u64 << 1) | 1_u64)
          bits += (folded >> k).to_i64 + 1_i64 + k.to_i64
        end
        if bits < best_bits
          best_bits = bits
          best_order = order
          best_k = k
        end
      end

      {best_order, best_k, best_bits}
    end

    private def compute_fixed_residuals(samples : Array(Int32), order : Int32) : Array(Int64)
      n = samples.size
      out_res = Array(Int64).new(n - order)
      (order...n).each do |i|
        s0 = samples[i].to_i64
        pred = case order
               when 0 then 0_i64
               when 1 then samples[i - 1].to_i64
               when 2 then 2_i64 * samples[i - 1].to_i64 - samples[i - 2].to_i64
               when 3 then 3_i64 * samples[i - 1].to_i64 - 3_i64 * samples[i - 2].to_i64 + samples[i - 3].to_i64
               else
                 4_i64 * samples[i - 1].to_i64 - 6_i64 * samples[i - 2].to_i64 + 4_i64 * samples[i - 3].to_i64 - samples[i - 4].to_i64
               end
        out_res << (s0 - pred)
      end
      out_res
    end
  end

  # Encodes interleaved `Float32` PCM samples into *io* as lossless FLAC.
  def self.encode(io : IO, samples : Slice(Float32), *, sample_rate : Int32 = 48_000, channels : Int32 = 2,
                  bits_per_sample : Int32 = 16, block_size : Int32 = Encoder::DEFAULT_BLOCK_SIZE) : Nil
    enc = Encoder.new(io, sample_rate: sample_rate, channels: channels,
      bits_per_sample: bits_per_sample, block_size: block_size)
    enc.write_interleaved(samples)
    enc.finish
  end

  def self.encode(samples : Slice(Float32), *, sample_rate : Int32 = 48_000, channels : Int32 = 2,
                  bits_per_sample : Int32 = 16, block_size : Int32 = Encoder::DEFAULT_BLOCK_SIZE) : Bytes
    io = IO::Memory.new(samples.size * (bits_per_sample // 8) + 256)
    encode(io, samples, sample_rate: sample_rate, channels: channels,
      bits_per_sample: bits_per_sample, block_size: block_size)
    io.to_slice
  end
end
