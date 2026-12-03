import std/math
import unittest

import audio/codecs/opus_celt_pvq
import audio/codecs/opus_range
import audio/errors

suite "opus celt pvq helpers (RFC 6716 4.3.4)":
  test "tables pin":
    check Exp2Table8 == [16384'i32, 17866, 19483, 21247, 23170,
      25267, 27554, 30048]
    check OrderyTable[0 .. 1] == [1, 0]
    check OrderyTable[2 .. 5] == [3, 0, 2, 1]
    check BitInterleaveTable[0] == 0
    check BitInterleaveTable[4] == 2
    check BitDeinterleaveTable[1] == 0x03
    check BitDeinterleaveTable[15] == 0xFF

  test "lcg matches normative constants":
    check celtLcgRand(0) == 1_013_904_223'u32
    check celtLcgRand(1) == 1_664_525'u32 + 1_013_904_223'u32

  test "ec_ilog pins":
    check ecIlog(0) == 0
    check ecIlog(1) == 1
    check ecIlog(2) == 2
    check ecIlog(3) == 2
    check ecIlog(0x80000000'u32) == 32

  test "cos decreases on the unit circle":
    var prev = high(int32)
    for x in countup(256, 16383, 256):
      let c = bitexactCos(x.int32)
      check c < prev
      prev = c
      let s = bitexactCos(16384 - x.int32)
      let r = hypot(c.float64, s.float64) / 32768.0
      check abs(r - 1.0) < 0.01

  test "log2tan antisymmetric, zero on diagonal":
    check bitexactLog2tan(16384, 16384) == 0
    let a = bitexactLog2tan(20000, 10000)
    let b = bitexactLog2tan(10000, 20000)
    check a == -b
    check abs(a - 2048) < 8

  test "haar1 is an involution up to scale":
    var orig = newSeq[float64](16)
    for i in 0 ..< 16:
      orig[i] = sin(i.float64 * 0.37)
    var x = orig
    proc l2(v: openArray[float64]): float64 =
      var s = 0.0
      for e in v: s += e * e
      sqrt(s)
    haar1(x, 16, 1)
    check abs(l2(x) - l2(orig)) < 1e-12
    haar1(x, 16, 1)
    for k in 0 ..< 16:
      check abs(x[k] - orig[k]) < 1e-12

  test "hadamard interleave roundtrips":
    for (n0, stride, had) in [(4, 2, true), (4, 4, true),
        (3, 8, true), (5, 2, false)]:
      var orig = newSeq[float64](n0 * stride)
      for i in 0 ..< n0 * stride:
        orig[i] = i.float64
      var x = orig
      deinterleaveHadamard(x, n0, stride, had)
      interleaveHadamard(x, n0, stride, had)
      check x == orig

suite "opus celt pvq codebook (RFC 6716 4.3.4.2)":
  test "codebook edge cases pins":
    check pvqCodebookSize(0, 0) == 1
    check pvqCodebookSize(5, 0) == 1
    check pvqCodebookSize(0, 3) == 0
    check pvqCodebookSize(1, 7) == 2
    check pvqCodebookSize(4, 1) == 8
    check pvqCodebookSize(2, 2) == 8 # V = 3+2+3 hand recurrence.
    check pvqCodebookSize(3, 2) == 18 # cross-checked vs reference.
    check decodePvqVector(2, 1, 0) == @[1'i32, 0]
    check decodePvqVector(3, 2, 5) == @[0'i32, 2, 0]
    check decodePvqVector(8, 4, 100) ==
      @[2'i32, -2, 0, 0, 0, 0, 0, 0]
    for (n, k) in [(353'u32, 0'u32), (0, 4097), (999, 999)]:
      try:
        discard pvqCodebookSize(n, k)
        check false
      except AudioError as e:
        check e.kind == ekDecode

  test "decode recovers L1 == K vectors":
    for (n, k) in [(2'u32, 1'u32), (3, 2), (4, 3), (8, 2)]:
      let size = pvqCodebookSize(n, k)
      check size > 0
      for idx in [0'u32, 1, size div 2, size - 1]:
        let v = decodePvqVector(n, k, idx)
        check v.len == n.int
        check pvqL1Norm(v) == k.uint64
        check pvqL2NormSquared(v) > 0
    try:
      discard decodePvqVector(3, 2, pvqCodebookSize(3, 2))
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "decode is deterministic":
    let a = decodePvqVector(8, 4, 100)
    check decodePvqVector(8, 4, 100) == a
    check pvqL1Norm(a) == 4

  test "rotation roundtrips and preserves norm":
    for spread in [1'u8, 2, 3]:
      var x = newSeq[float64](24)
      for i in 0 ..< 24:
        x[i] = ((i * 7 + 3) mod 11).float64 - 5.0
      proc l2(v: openArray[float64]): float64 =
        var s = 0.0
        for e in v: s += e * e
        sqrt(s)
      # Renormalize to unit norm first.
      let n0 = l2(x)
      for e in x.mitems: e /= n0
      let orig = x
      expRotation(x, 1, 1, 4, spread)
      check abs(l2(x) - 1.0) < 1e-9
      expRotation(x, -1, 1, 4, spread)
      for k in 0 ..< 24:
        check abs(x[k] - orig[k]) < 1e-9

  test "leaf decode yields gain norm and mask":
    var d = initOpusRangeDecoder(
      [0x9E'u8, 0x11, 0x5C, 0x33, 0x7A, 0x42, 0x99, 0x21])
    var x = newSeq[float64](8)
    let cm = algUnquant(d, x, 3, 2, 1, 0.75)
    var e = 0.0
    for v in x: e += v * v
    check abs(sqrt(e) - 0.75) < 1e-9
    check cm == 1
    # Deterministic rerun.
    var d2 = initOpusRangeDecoder(
      [0x9E'u8, 0x11, 0x5C, 0x33, 0x7A, 0x42, 0x99, 0x21])
    var x2 = newSeq[float64](8)
    check algUnquant(d2, x2, 3, 2, 1, 0.75) == cm
    check x2 == x

  test "collapse mask flags nonzero blocks":
    check extractCollapseMask([1'i32, 0, 0, 0, 0, 0], 2) == 0b01'u32
    check extractCollapseMask([0'i32, 0, 0, 0, 2, 0], 2) == 0b10'u32
    check extractCollapseMask([0'i32, 1, 0, 0, 2, 0], 2) == 0b11'u32
    check extractCollapseMask([0'i32, 0], 1) == 1'u32
    check extractCollapseMask([0'i32, 0, 0, 0], 4) == 0'u32

  test "stereo merge is norm-aware":
    # Degenerate side collapses right onto left.
    var x = @[1.0, 0.0, 0.0]
    var y = @[0.0, 0.0, 0.0]
    stereoMerge(x, y, 1.0)
    check y == x
    # Deterministic rerun agrees.
    var a = @[0.5, -0.25, 0.125, 0.0625]
    var b = @[0.1, 0.2, -0.3, 0.4]
    var a2 = a
    var b2 = b
    stereoMerge(a, b, 0.8)
    stereoMerge(a2, b2, 0.8)
    check a == a2
    check b == b2
