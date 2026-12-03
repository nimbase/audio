import std/options
import unittest

import audio/codecs/opus_types
import audio/codecs/opus
import audio/codecs/opus_range
import audio/codecs/opus_silk_lsf
import audio/errors

proc pdfSum(a: openArray[uint8]): int =
  for v in a: result += v.int

suite "opus silk lsf stage-2 (RFC 6716 section 4.2.7.5.2)":
  test "tables 15 and 16 sum to 256":
    let nbmb = [
      [1'u8, 1, 1, 15, 224, 11, 1, 1, 1],
      [1, 1, 2, 34, 183, 32, 1, 1, 1],
      [1, 1, 4, 42, 149, 55, 2, 1, 1],
      [1, 1, 8, 52, 123, 61, 8, 1, 1],
      [1, 3, 16, 53, 101, 74, 6, 1, 1],
      [1, 3, 17, 55, 90, 73, 15, 1, 1],
      [1, 7, 24, 53, 74, 67, 26, 3, 1],
      [1, 1, 18, 63, 78, 58, 30, 6, 1]]
    for pdf in nbmb: check pdfSum(pdf) == 256
    let wb = [
      [1'u8, 1, 1, 9, 232, 9, 1, 1, 1],
      [1, 1, 2, 28, 186, 35, 1, 1, 1],
      [1, 1, 3, 42, 152, 53, 2, 1, 1],
      [1, 1, 10, 49, 126, 65, 2, 1, 1],
      [1, 4, 19, 48, 100, 77, 5, 1, 1],
      [1, 1, 14, 54, 100, 72, 12, 1, 1],
      [1, 1, 15, 61, 87, 61, 25, 4, 1],
      [1, 7, 21, 50, 77, 81, 17, 1, 1]]
    for pdf in wb: check pdfSum(pdf) == 256
    check pdfSum([156'u8, 60, 24, 9, 4, 2, 1]) == 256

  test "icdfs are capped-decreasing with zero terminator":
    for t in [NbMbStage2IcdfA, NbMbStage2IcdfB, NbMbStage2IcdfC,
        NbMbStage2IcdfD, NbMbStage2IcdfE, NbMbStage2IcdfF,
        NbMbStage2IcdfG, NbMbStage2IcdfH, WbStage2IcdfI,
        WbStage2IcdfJ, WbStage2IcdfK, WbStage2IcdfL, WbStage2IcdfM,
        WbStage2IcdfN, WbStage2IcdfO, WbStage2IcdfP]:
      check t.len == 9
      check t[^1] == 0
      for i in 0 ..< t.len - 1:
        check t[i] >= t[i + 1]
    check Stage2ExtensionIcdf == [100'u8, 40, 16, 7, 3, 1, 0]

  test "select and weight tables are well formed":
    for row in NbMbStage2Select:
      for v in row: check v <= 7
    for row in WbStage2Select:
      for v in row: check v <= 7
    for row in NbMbPredWeightSelect:
      for v in row: check v <= 1
    for row in WbPredWeightSelect:
      for v in row: check v <= 1
    for c in 0'u8 .. 7'u8:
      check stage2IcdfNbMb(c).len == 9
      check stage2IcdfWb(c).len == 9
    # Out-of-range letters fall back to the saturating book.
    check stage2IcdfNbMb(9) == NbMbStage2IcdfH
    check stage2IcdfWb(9) == WbStage2IcdfP
    # Table 21/22 (not 17/18) drive the Q8 weights: I1=17 pins.
    check predWeightQ8(osbNb, 17, 0) == 179
    check predWeightQ8(osbNb, 17, 1) == 138
    check predWeightQ8(osbNb, 17, 4) == 92
    check predWeightQ8(osbNb, 17, 5) == 149
    check predWeightQ8(osbNb, 17, 8) == 92

  test "residual inverse pins":
    var zero: array[DLpcMax, int8]
    check computeResQ10(zero, DLpcNbMb, QstepNbMbQ16, osbNb, 0) ==
      default(array[DLpcMax, int32])
    var single: array[DLpcMax, int8]
    single[DLpcNbMb - 1] = 4
    let r = computeResQ10(single, DLpcNbMb, QstepNbMbQ16, osbNb, 0)
    check r[DLpcNbMb - 1] == 718
    check r[DLpcNbMb - 2] == 457
    for k in 0 ..< DLpcNbMb - 2:
      check r[k] == (r[k + 1] * predWeightQ8(osbNb, 0, k)) shr 8

  test "decode honors bandwidth length and index range":
    for bw in [osbNb, osbMb, osbWb]:
      let want = if bw == osbWb: DLpcWb else: DLpcNbMb
      for i1 in [0'u8, 7, 15, 23, 31]:
        var buf = newSeq[uint8](96)
        for i in 0 ..< 96: buf[i] = (i * 29 + i1.int * 5).uint8
        var d = initOpusRangeDecoder(buf)
        let s = decodeLsfStage2(d, bw, i1)
        check s.len == want
        for k in 0 ..< want:
          check s.i2[k] >= -10 and s.i2[k] <= 10

  test "decode is deterministic":
    var buf = newSeq[uint8](96)
    for i in 0 ..< 96: buf[i] = (i * 41 + 3).uint8
    var a = initOpusRangeDecoder(buf)
    var b = initOpusRangeDecoder(buf)
    check decodeLsfStage2(a, osbWb, 17) ==
      decodeLsfStage2(b, osbWb, 17)

  test "bad stage-1 index rejects":
    var buf = [0x55'u8, 0xAA, 0x33, 0xCC]
    var d = initOpusRangeDecoder(buf)
    try:
      discard decodeLsfStage2(d, osbNb, 32)
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "hostile bytes only ever raise AudioError":
    var rng = 0x9E3779B9'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    let bws = [osbNb, osbMb, osbWb]
    for _ in 0 ..< 2000:
      let bw = bws[nextByte().int mod 3]
      let i1 = nextByte() mod 33
      let len = nextByte().int mod 64
      var buf = newSeq[uint8](len)
      for i in 0 ..< len: buf[i] = nextByte()
      try:
        var d = initOpusRangeDecoder(buf)
        discard decodeLsfStage2(d, bw, i1)
      except AudioError:
        discard
