module Kino::FLAC
  # MSB-first bitstream writer for FLAC frames & Rice residuals.
  class BitWriter
    @buf : IO::Memory
    @acc : UInt64 = 0_u64
    @bits : Int32 = 0

    def initialize(capacity : Int32 = 4096)
      @buf = IO::Memory.new(capacity)
    end

    def write_bits(value : UInt64, count : Int32) : Nil
      return if count == 0
      mask = count == 64 ? UInt64::MAX : ((1_u64 << count) - 1_u64)
      v = value & mask
      if @bits + count <= 64
        @acc = (@acc << count) | v
        @bits += count
        flush_bytes
      else
        first = 64 - @bits
        write_bits(v >> (count - first), first)
        write_bits(v, count - first)
      end
    end

    def write_signed(value : Int64, count : Int32) : Nil
      write_bits(value.to_u64!, count)
    end

    def write_bytes(bytes : Bytes) : Nil
      align_to_byte
      @buf.write(bytes)
    end

    # Writes FLAC unary value `q` (q zero bits followed by a single 1 bit).
    def write_unary(q : UInt64) : Nil
      rem = q
      while rem >= 32
        write_bits(0_u64, 32)
        rem -= 32
      end
      write_bits(1_u64, rem.to_i + 1)
    end

    # Writes zigzag-folded signed residual using Rice parameter `k`.
    def write_rice(residual : Int64, k : Int32) : Nil
      folded = residual >= 0 ? (residual.to_u64 << 1) : (((-residual - 1).to_u64 << 1) | 1_u64)
      q = folded >> k
      write_unary(q)
      write_bits(folded, k) if k > 0
    end

    def align_to_byte : Nil
      rem = @bits & 7
      write_bits(0_u64, 8 - rem) if rem != 0
      flush_bytes
    end

    def to_slice : Bytes
      align_to_byte
      @buf.to_slice
    end

    def clear : Nil
      @buf.clear
      @acc = 0_u64
      @bits = 0
    end

    private def flush_bytes : Nil
      while @bits >= 8
        @bits -= 8
        @buf.write_byte(((@acc >> @bits) & 0xFF_u64).to_u8)
      end
      @acc &= (1_u64 << @bits) - 1_u64 if @bits > 0
      @acc = 0_u64 if @bits == 0
    end
  end

  # Streaming MSB-first bitstream reader backed by any Crystal `IO` with live
  # CRC-8 & CRC-16 tracking for RFC 9639 frame validation.
  class BitReader
    getter crc8 : UInt8 = 0_u8
    getter crc16 : UInt16 = 0_u16

    @io : IO
    @buf : Bytes
    @buf_pos : Int32 = 0
    @buf_len : Int32 = 0
    @acc : UInt64 = 0_u64
    @bits : Int32 = 0
    @track_crc : Bool = false

    def initialize(@io : IO, buffer_size : Int32 = 8192)
      @buf = Bytes.new(buffer_size)
    end

    def reset_crc : Nil
      @crc8 = 0_u8
      @crc16 = 0_u16
      @track_crc = true
    end

    def stop_crc : Nil
      @track_crc = false
    end

    def reset_buffer : Nil
      @buf_pos = 0
      @buf_len = 0
      @acc = 0_u64
      @bits = 0
    end

    def unread_bytes : Int32
      (@buf_len - @buf_pos) + (@bits // 8)
    end

    def read_byte? : UInt8?
      if @bits >= 8
        @bits -= 8
        b = ((@acc >> @bits) & 0xFF_u64).to_u8
        @acc &= @bits > 0 ? ((1_u64 << @bits) - 1_u64) : 0_u64
        return b
      end
      next_raw_byte?
    end

    def read_byte : UInt8
      read_byte? || raise Error.new("Unexpected EOF in FLAC stream")
    end

    def read_bytes(dest : Bytes) : Bool
      align_to_byte
      dest.size.times do |i|
        b = read_byte?
        return false unless b
        dest[i] = b
      end
      true
    end

    def read_bits(count : Int32) : UInt64
      return 0_u64 if count == 0
      if count > 56
        hi = read_bits(count - 32)
        lo = read_bits(32)
        return (hi << 32) | lo
      end
      while @bits < count
        b = next_raw_byte
        @acc = (@acc << 8) | b.to_u64
        @bits += 8
      end
      @bits -= count
      val = (@acc >> @bits) & ((1_u64 << count) - 1_u64)
      @acc &= @bits > 0 ? ((1_u64 << @bits) - 1_u64) : 0_u64
      val
    end

    private def next_raw_byte? : UInt8?
      if @buf_pos >= @buf_len
        @buf_len = @io.read(@buf)
        @buf_pos = 0
        return nil if @buf_len == 0
      end
      b = @buf.unsafe_fetch(@buf_pos)
      @buf_pos += 1
      if @track_crc
        @crc8 = CRC::CRC8_TABLE[(@crc8 ^ b).to_i]
        @crc16 = ((@crc16 << 8) ^ CRC::CRC16_TABLE[((@crc16 >> 8) ^ b).to_i]) & 0xFFFF_u16
      end
      b
    end

    private def next_raw_byte : UInt8
      next_raw_byte? || raise Error.new("Unexpected EOF in FLAC stream")
    end

    def read_signed(count : Int32) : Int64
      return 0_i64 if count == 0
      u = read_bits(count)
      sign_bit = 1_u64 << (count - 1)
      if (u & sign_bit) != 0
        (u.to_i64! - (1_i64 << count))
      else
        u.to_i64
      end
    end

    # Reads FLAC unary prefix (count of 0 bits before the terminating 1 bit).
    def read_unary : UInt32
      q = 0_u32
      loop do
        if @bits == 0
          b = read_byte
          if b == 0_u8
            q += 8_u32
            next
          end
          @acc = b.to_u64
          @bits = 8
        end
        @bits -= 1
        if ((@acc >> @bits) & 1_u64) != 0
          @acc &= @bits > 0 ? ((1_u64 << @bits) - 1_u64) : 0_u64
          return q
        end
        q += 1_u32
      end
    end

    def read_rice(k : Int32) : Int64
      q = read_unary.to_u64
      rem = k > 0 ? read_bits(k) : 0_u64
      folded = (q << k) | rem
      if (folded & 1_u64) == 0
        (folded >> 1).to_i64
      else
        -((folded >> 1).to_i64 + 1_i64)
      end
    end

    def align_to_byte : Nil
      rem = @bits & 7
      if rem != 0
        @bits -= rem
        @acc &= @bits > 0 ? ((1_u64 << @bits) - 1_u64) : 0_u64
      end
    end

    def read_utf8_uint64 : UInt64
      b0 = read_byte.to_u64
      return b0 if (b0 & 0x80_u64) == 0
      extra = if (b0 & 0xE0_u64) == 0xC0_u64
                val = b0 & 0x1F_u64
                1
              elsif (b0 & 0xF0_u64) == 0xE0_u64
                val = b0 & 0x0F_u64
                2
              elsif (b0 & 0xF8_u64) == 0xF0_u64
                val = b0 & 0x07_u64
                3
              elsif (b0 & 0xFC_u64) == 0xF8_u64
                val = b0 & 0x03_u64
                4
              elsif (b0 & 0xFE_u64) == 0xFC_u64
                val = b0 & 0x01_u64
                5
              elsif b0 == 0xFE_u64
                val = 0_u64
                6
              else
                raise Error.new("Invalid UTF-8 frame/sample number byte: 0x#{b0.to_s(16)}")
              end
      extra.times do
        bi = read_byte.to_u64
        raise Error.new("Invalid UTF-8 continuation byte") unless (bi & 0xC0_u64) == 0x80_u64
        val = (val << 6) | (bi & 0x3F_u64)
      end
      val
    end
  end
end
