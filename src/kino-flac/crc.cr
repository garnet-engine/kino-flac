module Kino::FLAC
  # FLAC CRC-8 (polynomial 0x07) and CRC-16 (polynomial 0x8005) tables, plus
  # FLAC's extended UTF-8 frame/sample number coding.
  module CRC
    CRC8_TABLE = begin
      tbl = StaticArray(UInt8, 256).new(0_u8)
      256.times do |i|
        c = i.to_u8
        8.times do
          c = (c & 0x80_u8) != 0 ? ((c << 1) ^ 0x07_u8) : (c << 1)
        end
        tbl[i] = c
      end
      tbl
    end

    CRC16_TABLE = begin
      tbl = StaticArray(UInt16, 256).new(0_u16)
      256.times do |i|
        c = i.to_u16 << 8
        8.times do
          c = (c & 0x8000_u16) != 0 ? ((c << 1) ^ 0x8005_u16) : (c << 1)
        end
        tbl[i] = c
      end
      tbl
    end

    def self.crc8(bytes : Bytes, init : UInt8 = 0_u8) : UInt8
      crc = init
      bytes.each { |b| crc = CRC8_TABLE[(crc ^ b).to_i] }
      crc
    end

    def self.crc16(bytes : Bytes, init : UInt16 = 0_u16) : UInt16
      crc = init
      bytes.each { |b| crc = ((crc << 8) ^ CRC16_TABLE[((crc >> 8) ^ b).to_i]) & 0xFFFF_u16 }
      crc
    end

    def self.encode_utf8(value : UInt64) : Bytes
      if value < 0x80_u64
        Bytes[value.to_u8]
      elsif value < 0x800_u64
        Bytes[
          (0xC0_u64 | (value >> 6)).to_u8,
          (0x80_u64 | (value & 0x3F_u64)).to_u8,
        ]
      elsif value < 0x10000_u64
        Bytes[
          (0xE0_u64 | (value >> 12)).to_u8,
          (0x80_u64 | ((value >> 6) & 0x3F_u64)).to_u8,
          (0x80_u64 | (value & 0x3F_u64)).to_u8,
        ]
      elsif value < 0x200000_u64
        Bytes[
          (0xF0_u64 | (value >> 18)).to_u8,
          (0x80_u64 | ((value >> 12) & 0x3F_u64)).to_u8,
          (0x80_u64 | ((value >> 6) & 0x3F_u64)).to_u8,
          (0x80_u64 | (value & 0x3F_u64)).to_u8,
        ]
      elsif value < 0x4000000_u64
        Bytes[
          (0xF8_u64 | (value >> 24)).to_u8,
          (0x80_u64 | ((value >> 18) & 0x3F_u64)).to_u8,
          (0x80_u64 | ((value >> 12) & 0x3F_u64)).to_u8,
          (0x80_u64 | ((value >> 6) & 0x3F_u64)).to_u8,
          (0x80_u64 | (value & 0x3F_u64)).to_u8,
        ]
      elsif value < 0x80000000_u64
        Bytes[
          (0xFC_u64 | (value >> 30)).to_u8,
          (0x80_u64 | ((value >> 24) & 0x3F_u64)).to_u8,
          (0x80_u64 | ((value >> 18) & 0x3F_u64)).to_u8,
          (0x80_u64 | ((value >> 12) & 0x3F_u64)).to_u8,
          (0x80_u64 | ((value >> 6) & 0x3F_u64)).to_u8,
          (0x80_u64 | (value & 0x3F_u64)).to_u8,
        ]
      else
        Bytes[
          0xFE_u8,
          (0x80_u64 | ((value >> 30) & 0x3F_u64)).to_u8,
          (0x80_u64 | ((value >> 24) & 0x3F_u64)).to_u8,
          (0x80_u64 | ((value >> 18) & 0x3F_u64)).to_u8,
          (0x80_u64 | ((value >> 12) & 0x3F_u64)).to_u8,
          (0x80_u64 | ((value >> 6) & 0x3F_u64)).to_u8,
          (0x80_u64 | (value & 0x3F_u64)).to_u8,
        ]
      end
    end
  end
end
