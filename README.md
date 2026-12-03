# kino-flac

Pure-Crystal streaming RFC 9639 FLAC lossless audio encoder and decoder operating directly on Crystal `IO` streams.

## Features

- Zero C or FFmpeg runtime dependencies
- Streaming `IO` encode & decode (16-bit and 24-bit PCM, Mid-Side decorrelation, CONSTANT / FIXED 0–4 / VERBATIM / LPC 1–32, Rice & Rice2 partitions, CRC-8 / CRC-16 / MD5)
- `SEEKTABLE` parsing and frame-accurate seeking on seekable `IO`s
