import std/math
import unittest

import audio/codecs/opus_celt_bands
import audio/codecs/opus_range
import audio/errors

proc testBytes(): seq[uint8] =
  result = newSeq[uint8](64)
  for i in 0 ..< 64:
    result[i] = i.uint8 * 37 + 11

proc testPulses(): array[21, int32] =
  for i in 0 ..< 21: result[i] = 40

proc testTf(): array[21, int32] = default(array[21, int32])

suite "opus celt band frame driver (RFC 6716 4.3.4)":
  test "mono frame matches reference bits":
    var d = initOpusRangeDecoder(testBytes())
    let r = quantAllBandsDecode(d, 0, 21, 1, 3, false, 2, false,
      0, testTf(), 8000, 0, 16, 0x12345678'u32, testPulses())
    check r.plane == 800
    check r.x.len == 800
    check r.seed == 3275100872'u32
    check r.collapseMasks.len == 21
    proc bits(v: float64): uint64 = cast[uint64](v)
    check bits(r.x[0]) == 0xBF_BF4C84_B2B336DB'u64
    check bits(r.x[1]) == 0xBF_9EB8A5_3A7E8408'u64
    check bits(r.x[2]) == 0xBF_AD078D_20CA2942'u64
    check bits(r.x[3]) == 0x3F_C3721B_50DF6BD6'u64

  test "mono no-spread frame matches reference bits":
    var d = initOpusRangeDecoder(testBytes())
    let r = quantAllBandsDecode(d, 0, 21, 1, 3, false, 0, false,
      0, testTf(), 8000, 0, 8, 0x12345678'u32, testPulses())
    check r.seed == 565017816'u32
    proc bits(v: float64): uint64 = cast[uint64](v)
    check bits(r.x[0]) == 0x3F_F0000000000000'u64
    check bits(r.x[1]) == 0'u64

  test "stereo frame matches reference bits":
    var d = initOpusRangeDecoder(testBytes())
    let r = quantAllBandsDecode(d, 0, 21, 2, 3, false, 2, false,
      0, testTf(), 8000, 0, 16, 0x12345678'u32, testPulses())
    check r.plane == 800
    check r.x.len == 1600
    check r.seed == 1205728104'u32
    check r.collapseMasks.len == 42
    proc bits(v: float64): uint64 = cast[uint64](v)
    for c in 0 ..< 2:
      check bits(r.x[c * 800 + 0]) == 0xBF_BF4C84_B2B336DB'u64
      check bits(r.x[c * 800 + 1]) == 0xBF_9EB8A5_3A7E8408'u64
      check bits(r.x[c * 800 + 2]) == 0xBF_AD078D_20CA2942'u64
      check bits(r.x[c * 800 + 3]) == 0x3F_C3721B_50DF6BD6'u64

  test "coded bands carry unit norm":
    # Gain is 1.0 at level 0 with flat TF: every coded band that
    # received pulses comes out at L2 norm 1.
    var d = initOpusRangeDecoder(testBytes())
    let r = quantAllBandsDecode(d, 0, 21, 1, 3, false, 2, false,
      0, testTf(), 8000, 0, 16, 0x12345678'u32, testPulses())
    let edges = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112,
      128, 160, 192, 224, 272, 320, 384, 480, 624, 800]
    for b in 0 ..< 16:
      var e = 0.0
      for k in edges[b] ..< edges[b + 1]:
        e += r.x[k] * r.x[k]
      check abs(sqrt(e) - 1.0) < 1e-9

  test "hostile bytes never defect":
    var rng = 0xBA9D5EED'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    for _ in 0 ..< 300:
      let n = nextByte().int mod 64
      var buf = newSeq[uint8](n)
      for i in 0 ..< n: buf[i] = nextByte()
      var pulses: array[21, int32]
      for k in 0 ..< 21:
        pulses[k] = (nextByte() mod 64).int32
      try:
        var d = initOpusRangeDecoder(buf)
        discard quantAllBandsDecode(d, 0, 21,
          1 + nextByte().int mod 2, 3, false, nextByte() mod 4,
          false, 0, testTf(), 8000, 0, 1 + nextByte().int mod 20,
          0x12345678'u32, pulses)
      except AudioError:
        discard
