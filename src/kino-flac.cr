module Kino::FLAC
  class Error < Exception
  end

  record Decoded, samples : Slice(Float32), sample_rate : Int32, channels : Int32, bits_per_sample : Int32 do
    def frames : Int32
      @channels > 0 ? @samples.size // @channels : 0
    end
  end
end

require "./kino-flac/crc"
require "./kino-flac/bitstream"
require "./kino-flac/encoder"
require "./kino-flac/decoder"
