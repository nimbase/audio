import unittest

import audio/codecs/opus_range
import audio/codecs/opus_silk_header
import audio/errors

suite "opus silk header (RFC 6716 section 4.2.3 and 4.2.4)":
  test "table 4 pdfs transcribe and truncate correctly":
    let pdf40 = [0'u32, 53, 53, 150]
    var sum40 = 0'u32
    for v in pdf40: sum40 += v
    check sum40 == 256
    check [(256 - 53).uint8, (256 - 106).uint8, (256 - 256).uint8] ==
      Lbrr40msIcdf
    for i in 0 ..< Lbrr40msIcdf.len - 1:
      check Lbrr40msIcdf[i] > Lbrr40msIcdf[i + 1]
    check Lbrr40msIcdf[^1] == 0
    let pdf60 = [0'u32, 41, 20, 29, 41, 15, 28, 82]
    var sum60 = 0'u32
    for v in pdf60: sum60 += v
    check sum60 == 256
    let fh60 = [41'u16, 61, 90, 131, 146, 174, 256]
    for i in 0 ..< 7:
      check (256 - fh60[i]).uint8 == Lbrr60msIcdf[i]
    for i in 0 ..< Lbrr60msIcdf.len - 1:
      check Lbrr60msIcdf[i] > Lbrr60msIcdf[i + 1]
    check Lbrr60msIcdf[^1] == 0

  test "invalid silk counts reject with ekDecode":
    var buf = [0x55'u8, 0x55, 0x55, 0x55]
    for n in [0, 4, 9]:
      var d = initOpusRangeDecoder(buf)
      try:
        discard decodeSilkHeader(d, n, false)
        check false
      except AudioError as e:
        check e.kind == ekDecode

  test "decode is deterministic and preserves the frame count":
    for n in 1 .. 3:
      for stereo in [false, true]:
        var buf = newSeq[uint8](64)
        for i in 0 ..< 64: buf[i] = (i * 37 + n * 11).uint8
        var a = initOpusRangeDecoder(buf)
        var b = initOpusRangeDecoder(buf)
        let ha = decodeSilkHeader(a, n, stereo)
        let hb = decodeSilkHeader(b, n, stereo)
        check ha == hb
        check ha.numSilkFrames == n
        check ha.stereo == stereo

  test "vad and lbrr bitmaps obey the section 4.2.4 rules":
    var rng = 0xABCDEF01'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    for _ in 0 ..< 300:
      let n = 1 + (nextByte().int mod 3)
      let stereo = (nextByte() and 1) == 1
      var buf = newSeq[uint8](48)
      for i in 0 ..< 48: buf[i] = nextByte()
      var d = initOpusRangeDecoder(buf)
      let h = decodeSilkHeader(d, n, stereo)
      let mask = ((1'u8 shl n.uint8) - 1)
      check (h.mid.vadFlags and not mask) == 0
      check (h.lbrrMid and not mask) == 0
      check (h.lbrrSide and not mask) == 0
      if n == 1:
        check h.lbrrMid == (if h.mid.lbrrFlag: 1'u8 else: 0'u8)
        check h.lbrrSide == (if stereo and h.side.lbrrFlag: 1'u8
          else: 0'u8)
      else:
        if not h.mid.lbrrFlag: check h.lbrrMid == 0
        else: check h.lbrrMid != 0
        if not stereo or not h.side.lbrrFlag: check h.lbrrSide == 0
        else: check h.lbrrSide != 0
      if not stereo:
        check h.lbrrSide == 0
        for i in 0 ..< n:
          check not h.sideVad(i)
          check not h.sideHasLbrr(i)

  test "accessors answer per-frame questions, false out of range":
    var buf = newSeq[uint8](48)
    for i in 0 ..< 48: buf[i] = (i * 13 + 7).uint8
    var d = initOpusRangeDecoder(buf)
    let h = decodeSilkHeader(d, 3, true)
    for i in 0 ..< 3:
      check h.midVad(i) == (((h.mid.vadFlags shr i.uint8) and 1) == 1)
      check h.sideVad(i) == (((h.side.vadFlags shr i.uint8) and 1) == 1)
      check h.midHasLbrr(i) == (((h.lbrrMid shr i.uint8) and 1) == 1)
      check h.sideHasLbrr(i) == (((h.lbrrSide shr i.uint8) and 1) == 1)
    check not h.midVad(3)
    check not h.sideVad(9)
    check not h.midHasLbrr(-1)
    check not h.sideHasLbrr(3)

  test "hostile bytes only ever raise AudioError":
    var rng = 0x13579BDF'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    for _ in 0 ..< 2000:
      let n = 1 + (nextByte().int mod 3)
      let stereo = (nextByte() and 1) == 1
      let len = nextByte().int mod 48
      var buf = newSeq[uint8](len)
      for i in 0 ..< len: buf[i] = nextByte()
      try:
        var d = initOpusRangeDecoder(buf)
        discard decodeSilkHeader(d, n, stereo)
      except AudioError:
        discard
