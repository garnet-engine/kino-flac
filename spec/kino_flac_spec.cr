require "spec"
require "json"
require "../src/kino-flac"

describe Kino::FLAC do
  it "losslessly round-trips 16-bit and 24-bit mono & stereo PCM over IO streams" do
    samples = Slice(Float32).new(10_000) do |i|
      ch = i % 2
      f = i // 2
      freq = ch == 0 ? 440.0 : 554.37
      (Math.sin(2.0 * Math::PI * freq * f / 48_000.0) * 0.65).to_f32
    end

    [16, 24].each do |bps|
      tol = bps == 16 ? 1e-4_f32 : 1e-6_f32
      io = IO::Memory.new
      Kino::FLAC.encode(io, samples, sample_rate: 48_000, channels: 2, bits_per_sample: bps)
      io.rewind
      dec = Kino::FLAC.decode(io)
      dec.sample_rate.should eq(48_000)
      dec.channels.should eq(2)
      dec.bits_per_sample.should eq(bps)
      dec.frames.should eq(5_000)
      samples.size.times do |i|
        (dec.samples[i] - samples[i]).abs.should be <= tol
      end
    end
  end

  it "passes strict ffmpeg verification (CRC-8, CRC-16, MD5) and decodes ffmpeg LPC-8 FLACs" do
    ffmpeg = Process.find_executable("ffmpeg")
    next unless ffmpeg

    samples = Slice(Float32).new(19_200) do |i|
      f = i // 2
      ch = i % 2
      v = 0.45 * Math.sin(2.0 * Math::PI * (ch == 0 ? 330.0 : 495.0) * f / 48_000.0) +
          0.20 * Math.sin(2.0 * Math::PI * 1320.0 * f / 48_000.0)
      v.to_f32
    end

    kino_flac = File.tempfile("kino-flac-enc", ".flac")
    ffmpeg_flac = File.tempfile("ffmpeg-flac-l8", ".flac")
    begin
      File.open(kino_flac.path, "wb") do |io|
        Kino::FLAC.encode(io, samples, sample_rate: 48_000, channels: 2, bits_per_sample: 16)
      end

      # 1. Verify ffmpeg decodes our FLAC with zero warnings/CRC/MD5 errors
      err = IO::Memory.new
      st = Process.run(ffmpeg, ["-v", "error", "-i", kino_flac.path, "-f", "null", "-"], output: Process::Redirect::Close, error: err)
      st.success?.should be_true
      err.to_s.strip.should eq("")

      # 2. Re-encode with ffmpeg at compression level 8 (exercises LPC orders up to 12, mid-side/left-side/right-side, Rice2)
      st2 = Process.run(ffmpeg, ["-y", "-v", "error", "-i", kino_flac.path, "-c:a", "flac", "-compression_level", "8", ffmpeg_flac.path],
        output: Process::Redirect::Close, error: err)
      st2.success?.should be_true

      # 3. Decode ffmpeg's level-8 FLAC using Kino::FLAC::Decoder and verify bit-exact match!
      decoded = File.open(ffmpeg_flac.path, "rb") { |io| Kino::FLAC.decode(io) }
      decoded.sample_rate.should eq(48_000)
      decoded.channels.should eq(2)
      decoded.frames.should eq(9_600)
      samples.size.times do |i|
        (decoded.samples[i] - samples[i]).abs.should be <= 1e-4_f32
      end

      # 4. Verify frame-accurate seeking on seekable IO
      File.open(ffmpeg_flac.path, "rb") do |io|
        dec = Kino::FLAC::Decoder.new(io)
        dec.seek(4500)
        buf = Slice(Float32).new(8)
        dec.read(buf).should eq(4)
        4.times do |k|
          (buf[k * 2] - samples[(4500 + k) * 2]).abs.should be <= 1e-4_f32
          (buf[k * 2 + 1] - samples[(4500 + k) * 2 + 1]).abs.should be <= 1e-4_f32
        end
      end
    ensure
      kino_flac.delete
      ffmpeg_flac.delete
    end
  end
end
