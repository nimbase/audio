import std/options
import std/math
import unittest

import audio/audio
import audio/codecs
import audio/codecs/opus
import audio/formats
import audio/formats/ogg as oggfmt
import audio/io

const
  FixDir = "tests/fixtures/"

proc readFileBytes(path: string): seq[uint8] =
  let raw = readFile(path)
  result = newSeq[uint8](raw.len)
  for i, c in raw:
    result[i] = cast[uint8](c)

proc readRefS16(path: string; nch: int): seq[seq[int16]] =
  let data = readFileBytes(path)
  var at = 0
  while not (data[at] == 0x64'u8 and data[at + 1] == 0x61'u8 and
      data[at + 2] == 0x74'u8 and data[at + 3] == 0x61'u8):
    inc at
  var r = newReader(data.toOpenArray(at + 8, data.len - 1))
  let total = (data.len - at - 8) div (2 * nch)
  result = newSeq[seq[int16]](nch)
  for p in 0 ..< nch:
    result[p] = newSeq[int16](total)
  for i in 0 ..< total:
    for p in 0 ..< nch:
      result[p][i] = r.readI16Le()

proc decodeAllOpus(path: string): tuple[got: seq[seq[float32]],
    n: int] =
  let bytes = readFileBytes(path)
  let w = openOgg(bytes)
  registerOpus()
  let dec = newOpusDecoder(w.tracks[0].codec,
    AudioDecoderOptions(gapless: true, verify: false))
  let nch = w.tracks[0].codec.channels.get.channelCount()
  var got = newSeq[seq[float32]](nch)
  for p in 0 ..< nch:
    got[p] = @[]
  var n = 0
  while true:
    let pkt = w.nextPacket()
    if pkt.isNone: break
    let s = dec.decodePacket(pkt.get)
    for p in 0 ..< nch:
      for i in 0 ..< s.framesOf():
        got[p].add(s.f32.planes[p][i])
    inc n
  (got, n)

proc snrDb(want: seq[int16]; got: seq[float32]): float64 =
  ## SNR of float decode against i16 reference (both full length).
  var sig = 0.0
  var err = 0.0
  for i in 0 ..< want.len:
    let w = want[i].float64
    let g = got[i].float64 * 32768.0
    sig += w * w
    err += (w - g) * (w - g)
  if err == 0.0: return Inf
  10.0 * log10(sig / err)

suite "opus silk decode fixtures":
  test "wb stereo matches ffmpeg (SNR floor; resampler non-normative)":
    let (got, n) = decodeAllOpus(FixDir & "fix_opus_silkstereo.ogg")
    check n == 151
    # Gapless: 151x960 - 312 pre-skip - 648 tail pad = 144000.
    check got[0].len == 144000
    check got[1].len == 144000
    let refs = readRefS16(FixDir & "ref_opus_silkstereo_dec.wav", 2)
    # Bit-exact vs the reference crate (verified 0 diffs over 144k);
    # ffmpeg uses a different §4.2.9 resampler (non-normative), so the
    # gate is an SNR floor, not 2 LSB. Measured ~18.4 dB.
    for p in 0 ..< 2:
      check snrDb(refs[p], got[p]) > 15.0

  test "nb mono matches ffmpeg (SNR floor)":
    let (got, n) = decodeAllOpus(FixDir & "fix_opus_silknbmono.ogg")
    check n == 151
    check got[0].len == 144000
    let refs = readRefS16(FixDir & "ref_opus_silknbmono_dec.wav", 1)
    # Measured ~14.5 dB vs ffmpeg (periodic sine, strongest LTP
    # recirculation); bit-exact vs the reference crate.
    check snrDb(refs[0], got[0]) > 12.0

  test "wb mono matches ffmpeg (SNR floor)":
    let (got, n) = decodeAllOpus(FixDir & "fix_opus_silkwbmono.ogg")
    check n == 151
    check got[0].len == 144000
    let refs = readRefS16(FixDir & "ref_opus_silkwbmono_dec.wav", 1)
    # Measured ~18.5 dB vs ffmpeg; bit-exact vs the reference crate.
    check snrDb(refs[0], got[0]) > 15.0

  test "dual-mono stereo decodes identically on both channels":
    # The encoder wrote mono SILK frames (s=0) in a stereo container;
    # both outputs must match each other and clear the SNR floor.
    let (got, n) = decodeAllOpus(FixDir & "fix_opus_silkstereo.ogg")
    check n == 151
    check got[0].len == 144000
    check got[1].len == 144000
    check got[0] == got[1]
    let refs = readRefS16(FixDir & "ref_opus_silkstereo_dec.wav", 2)
    check snrDb(refs[0], got[0]) > 15.0
