import std/math
import unittest

import audio/codecs/opus_celt_qband
import audio/codecs/opus_range
import audio/errors

proc freshCtx(): QuantBandCtx =
  QuantBandCtx(remainingBits: 100000, intensity: 0, spread: 0,
    seed: 0x12345678)

suite "opus celt quant band (RFC 6716 4.3.4)":
  test "single sample signs and lowband echo":
    var d = initOpusRangeDecoder([0x00'u8, 0x00, 0x00, 0x00])
    var ctx = freshCtx()
    var x = @[0.0]
    var y = @[0.0]
    var lo = @[0.0]
    var dummy: seq[float64] = @[]
    check ctx.quantBand(d, 3, x, dummy, false, 8, 1, 0,
      dummy, false, 3, lo, true, 0, 1.0, 1) == 1
    check abs(x[0]) == 1.0
    check lo[0] == x[0]
    # Deterministic rerun.
    var d2 = initOpusRangeDecoder([0x00'u8, 0x00, 0x00, 0x00])
    var ctx2 = freshCtx()
    var x2 = @[0.0]
    var lo2 = @[0.0]
    discard ctx2.quantBand(d2, 3, x2, dummy, false, 8, 1, 0,
      dummy, false, 3, lo2, true, 0, 1.0, 1)
    check x2 == x

  test "leaf norm matches gain":
    var d = initOpusRangeDecoder(
      [0x9Eu8, 0x11, 0x5C, 0x33, 0x7A, 0x42, 0x99, 0x21,
       0x5A, 0xA5, 0x3C, 0xC3, 0x0F, 0xF0, 0x77, 0x88])
    var ctx = freshCtx()
    var x = newSeq[float64](8)
    var dummy: seq[float64] = @[]
    var lo = newSeq[float64](8)
    let cm = ctx.quantBand(d, 5, x, dummy, false, 200, 1, 0,
      dummy, false, 3, lo, true, 1, 2.5, 1)
    var e = 0.0
    for v in x: e += v * v
    # Either a PVQ leaf (norm == gain) or an empty fill (cm == 0).
    if cm != 0:
      check abs(sqrt(e) - 2.5) < 1e-9
    # Deterministic rerun agrees.
    var d2 = initOpusRangeDecoder(
      [0x9Eu8, 0x11, 0x5C, 0x33, 0x7A, 0x42, 0x99, 0x21,
       0x5A, 0xA5, 0x3C, 0xC3, 0x0F, 0xF0, 0x77, 0x88])
    var ctx2 = freshCtx()
    var x2 = newSeq[float64](8)
    var lo2 = newSeq[float64](8)
    check ctx2.quantBand(d2, 5, x2, dummy, false, 200, 1, 0,
      dummy, false, 3, lo2, true, 1, 2.5, 1) == cm
    check x2 == x

  test "hostile bytes never defect":
    var rng = 0x9E3779B9'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    for _ in 0 ..< 500:
      let n = 1 + nextByte().int mod 70
      var buf = newSeq[uint8](n)
      for i in 0 ..< n: buf[i] = nextByte()
      for stereo in [false, true]:
        try:
          var d = initOpusRangeDecoder(buf)
          var ctx = QuantBandCtx(
            remainingBits: nextByte().int32 * 64,
            intensity: nextByte().int mod 4,
            spread: nextByte() mod 4, seed: 1)
          let ln = 1 + nextByte().int mod 16
          var x = newSeq[float64](ln)
          var y = newSeq[float64](ln)
          var lo = newSeq[float64](ln)
          var lb = newSeq[float64](ln)
          for k in 0 ..< ln:
            lb[k] = (nextByte().int - 128).float64 / 256.0
          discard ctx.quantBand(d, nextByte().int mod 21, x, y,
            stereo, nextByte().int32 * 8, 1 + nextByte().int mod 3,
            0, lb, (nextByte() and 1) == 1, 3, lo,
            (nextByte() and 1) == 1, 0, 1.0,
            nextByte().uint32)
        except AudioError:
          discard
