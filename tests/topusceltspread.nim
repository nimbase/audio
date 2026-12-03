import std/math
import std/options
import unittest

import audio/codecs/opus_celt_spread
import audio/codecs/opus_range
import audio/errors

suite "opus celt spread and trim (RFC 6716 4.3.4.3, 4.3.3)":
  test "spread table and factors pin":
    check SpreadPdf == [7'u8, 2, 21, 2]
    check SpreadIcdf == [25'u8, 23, 2, 0]
    check SpreadFtb == 5
    check spreadFR(0).isNone
    check spreadFR(1).get == 15
    check spreadFR(2).get == 10
    check spreadFR(3).get == 5
    try:
      discard spreadFR(4)
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "rotation gain and theta pins":
    check rotationGain(10, 0, 15) == 1.0
    check abs(rotationGain(10, 2, 10) - 10.0 / 30.0) < 1e-12
    check rotationTheta(1.0) == PI / 4.0
    try:
      discard rotationGain(0, 1, 10)
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "trim table and budget gate pins":
    check AllocTrimPdf == [2'u8, 2, 5, 10, 22, 46, 22, 10, 5, 2, 2]
    check AllocTrimIcdf ==
      [126'u8, 124, 119, 109, 87, 41, 19, 9, 4, 2, 0]
    check AllocTrimDefault == 5
    check frameEighthBits(100) == 6400
    # Gate: tell + 48 <= frame*64 - boost.
    check trimIsSignalled(0, 6400, 0)
    check not trimIsSignalled(6353, 6400, 0) # 6353 + 48 > 6400.
    check not trimIsSignalled(0, 100, 200) # boost > frame.
    check trimIsSignalled(0, 6400, 6352) # exactly 48 left.
    try:
      discard frameEighthBits(high(uint32))
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "closed gate returns default without consuming":
    var d = initOpusRangeDecoder([0xFF'u8, 0xFF, 0xFF, 0xFF])
    let before = d.tell()
    check decodeAllocTrim(d, 6353, 100, 0) == AllocTrimDefault
    check d.tell() == before

  test "spread decode is deterministic":
    var buf = newSeq[uint8](16)
    for i in 0 ..< 16: buf[i] = (i * 53 + 7).uint8
    var a = initOpusRangeDecoder(buf)
    var b = initOpusRangeDecoder(buf)
    check decodeSpread(a) == decodeSpread(b)
    check decodeSpread(a) <= 3

  test "trim decode honors range and determinism":
    var buf = newSeq[uint8](16)
    for i in 0 ..< 16: buf[i] = (i * 29 + 3).uint8
    var a = initOpusRangeDecoder(buf)
    var b = initOpusRangeDecoder(buf)
    let ta = decodeAllocTrim(a, 0, 100, 0)
    let tb = decodeAllocTrim(b, 0, 100, 0)
    check ta == tb
    check ta <= 10

  test "hostile bytes never defect":
    var rng = 0x5CEAD123'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    for _ in 0 ..< 1500:
      let n = nextByte().int mod 32
      var buf = newSeq[uint8](n)
      for i in 0 ..< n: buf[i] = nextByte()
      try:
        var d = initOpusRangeDecoder(buf)
        discard decodeSpread(d)
      except AudioError:
        discard
      try:
        var d2 = initOpusRangeDecoder(buf)
        discard decodeAllocTrim(d2, nextByte().uint32 * 257,
          nextByte().uint32, nextByte().uint32 * 257)
      except AudioError:
        discard
