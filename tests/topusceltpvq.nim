import std/math
import unittest

import audio/codecs/opus_celt_pvq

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
