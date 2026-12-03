import unittest

import audio/codecs/opus_types
import audio/codecs/opus
import audio/codecs/opus_range
import audio/codecs/opus_silk_ltp
import audio/errors

proc pdfSum(a: openArray[uint8]): int =
  for v in a: result += v.int

suite "opus silk ltp (RFC 6716 section 4.2.7.6)":
  test "lag tables sum and shape":
    check pdfSum([3'u8, 3, 6, 11, 21, 30, 32, 19, 11, 10, 12, 13, 13,
      12, 11, 9, 8, 7, 6, 4, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1]) == 256
    check LagHighIcdf.len == 32
    check LagHighIcdf[^1] == 0
    check pdfSum([64'u8, 64, 64, 64]) == 256
    check pdfSum([43'u8, 42, 43, 43, 42, 43]) == 256
    check pdfSum([32'u8, 32, 32, 32, 32, 32, 32, 32]) == 256
    check pdfSum([46'u8, 2, 2, 3, 4, 6, 10, 15, 26, 38, 30, 22, 15,
      10, 7, 6, 4, 4, 2, 2, 2]) == 256
    check LagDeltaIcdf.len == 21

  test "contour and filter tables line up with their icdfs":
    check ContourIcdfNb10ms.len == ContourNb10ms.len
    check ContourIcdfNb20ms.len == ContourNb20ms.len
    check ContourIcdfMbWb10ms.len == ContourMbWb10ms.len
    check ContourIcdfMbWb20ms.len == ContourMbWb20ms.len
    check LtpFilterIcdfP0.len == LtpTapsP0.len
    check LtpFilterIcdfP1.len == LtpTapsP1.len
    check LtpFilterIcdfP2.len == LtpTapsP2.len
    check LtpScalingIcdf[0] == 128
    check LtpScalingIcdf[1] == 64
    check LtpScalingIcdf[2] == 0
    check LtpScalingValuesQ14[0] == 15565
    check LtpScalingValuesQ14[1] == 12288
    check LtpScalingValuesQ14[2] == 8192

  test "lag geometry pins":
    let nb = lagSpec(osbNb)
    check nb.scale == 4 and nb.lagMin == 16 and nb.lagMax == 144
    let mb = lagSpec(osbMb)
    check mb.scale == 6 and mb.lagMin == 24 and mb.lagMax == 216
    let wb = lagSpec(osbWb)
    check wb.scale == 8 and wb.lagMin == 32 and wb.lagMax == 288
    check contourLen(osbNb, 2) == 3
    check contourLen(osbNb, 4) == 11
    check contourLen(osbWb, 2) == 12
    check contourLen(osbMb, 4) == 34
    check contourOffset(osbNb, 2, 1, 0) == 1
    check contourOffset(osbNb, 2, 1, 1) == 0
    check filterTapsFor(0, 0) == [4'i8, 6, 24, 7, 5]
    check filterTapsFor(2, 31) == [2'i8, 0, 9, 10, 88]
    try:
      discard contourOffset(osbNb, 2, 3, 0)
      check false
    except AudioError as e:
      check e.kind == ekDecode
    try:
      discard contourLen(osbNb, 3)
      check false
    except AudioError as e:
      check e.kind == ekDecode
    try:
      discard filterTapsFor(3, 0)
      check false
    except AudioError as e:
      check e.kind == ekDecode
    try:
      discard filterTapsFor(0, 8)
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "non-voiced consumes no bits":
    var buf = [0xFF'u8, 0xFF, 0xFF, 0xFF]
    var d = initOpusRangeDecoder(buf)
    let before = d.tell()
    let p = decodeLtp(d, LtpConfig(bw: osbWb, voiced: false,
      numSubframes: 4, lagCoding: lcAbsolute, prevLag: 0,
      scalingPresent: false))
    check not p.voiced
    check p.len == 4
    check p.scalingQ14 == LtpScalingDefaultQ14
    check p.primaryLag == 0
    check d.tell() == before

  test "voiced decode honors ranges and scaling":
    for bw in [osbNb, osbMb, osbWb]:
      let (_, lagMin, lagMax) = lagSpec(bw)
      for n in [2, 4]:
        for coding in [lcAbsolute, lcRelative]:
          var buf = newSeq[uint8](96)
          for i in 0 ..< 96: buf[i] = (i * 23 + n * 7).uint8
          var d = initOpusRangeDecoder(buf)
          let p = decodeLtp(d, LtpConfig(bw: bw, voiced: true,
            numSubframes: n, lagCoding: coding, prevLag: 100,
            scalingPresent: true))
          check p.voiced
          check p.len == n
          check p.periodicity <= 2
          check p.scalingQ14 in LtpScalingValuesQ14
          for k in 0 ..< n:
            check p.pitchLags[k] >= lagMin
            check p.pitchLags[k] <= lagMax
            check p.filterIdx[k] < [8'u8, 16, 32][p.periodicity]
            check p.taps[k] == filterTapsFor(p.periodicity.int,
              p.filterIdx[k].int)

  test "deterministic on the same bytes":
    var buf = newSeq[uint8](96)
    for i in 0 ..< 96: buf[i] = (i * 11 + 5).uint8
    let cfg = LtpConfig(bw: osbWb, voiced: true, numSubframes: 4,
      lagCoding: lcRelative, prevLag: 150, scalingPresent: true)
    var a = initOpusRangeDecoder(buf)
    var b = initOpusRangeDecoder(buf)
    check decodeLtp(a, cfg) == decodeLtp(b, cfg)

  test "bad subframe counts reject":
    var buf = [0x11'u8, 0x22]
    for n in [0, 1, 3, 5]:
      var d = initOpusRangeDecoder(buf)
      try:
        discard decodeLtp(d, LtpConfig(bw: osbNb, voiced: true,
          numSubframes: n, lagCoding: lcAbsolute, prevLag: 0,
          scalingPresent: false))
        check false
      except AudioError as e:
        check e.kind == ekDecode

  test "hostile bytes only ever raise AudioError":
    var rng = 0xC0FFEE11'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    let bws = [osbNb, osbMb, osbWb]
    for _ in 0 ..< 3000:
      let cfg = LtpConfig(bw: bws[nextByte().int mod 3],
        voiced: (nextByte() and 1) == 1,
        numSubframes: [2, 4][nextByte().int mod 2],
        lagCoding: [lcAbsolute, lcRelative][nextByte().int mod 2],
        prevLag: nextByte().int32 * 3,
        scalingPresent: (nextByte() and 1) == 1)
      let len = nextByte().int mod 64
      var buf = newSeq[uint8](len)
      for i in 0 ..< len: buf[i] = nextByte()
      try:
        var d = initOpusRangeDecoder(buf)
        discard decodeLtp(d, cfg)
      except AudioError:
        discard
