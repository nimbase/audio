import unittest

import audio/codecs/opus_celt_tf
import audio/codecs/opus_celt_layout
import audio/codecs/opus_range
import audio/errors

suite "opus celt tf resolution (RFC 6716 4.3.1, 4.3.4.5)":
  test "tables transcribe":
    check TfAdjNontransientSelect0 == [[0'i8, -1], [0, -1], [0, -2], [0, -2]]
    check TfAdjNontransientSelect1 == [[0'i8, -1], [0, -2], [0, -3], [0, -3]]
    check TfAdjTransientSelect0 == [[0'i8, -1], [1, 0], [2, 0], [3, 0]]
    check TfAdjTransientSelect1 == [[0'i8, -1], [1, -1], [1, -1], [1, -1]]

  test "lookup pins":
    check tfAdjustment(cfs20, false, false, false) == 0
    check tfAdjustment(cfs20, false, false, true) == -2
    check tfAdjustment(cfs20, false, true, true) == -3
    check tfAdjustment(cfs20, true, false, false) == 3
    check tfAdjustment(cfs20, true, false, true) == 0
    check tfAdjustment(cfs20, true, true, false) == 1
    check tfAdjustment(cfs10, true, true, false) == 1
    check tfAdjustment(cfs20, true, true, true) == -1
    check tfAdjustment(cfs2_5, true, false, false) == 0
    check tfAdjustment(cfs5, true, false, false) == 1
    check tfAdjustment(cfs10, true, false, false) == 2

  test "select gate follows disagreement":
    check not tfSelectCanAffect(cfs20, false, [])
    check not tfSelectCanAffect(cfs2_5, false, [false])
    # 2.5 ms non-transient rows agree on choice 0 (0 vs 0).
    check not tfSelectCanAffect(cfs2_5, false, [false, false])
    # ... but disagree on choice 1 (-1 vs -1)? agree too.
    check not tfSelectCanAffect(cfs2_5, false, [true])
    # 20 ms non-transient disagrees on choice 1 (-2 vs -3).
    check tfSelectCanAffect(cfs20, false, [true])
    check not tfSelectCanAffect(cfs20, false, [false])
    # Transient 20 ms disagrees on both choices (3 vs 1, 0 vs -1).
    check tfSelectCanAffect(cfs20, true, [false])
    check tfSelectCanAffect(cfs20, true, [true])

  test "empty range decodes empty":
    var d = initOpusRangeDecoder([0x00'u8])
    let t = decodeTf(d, cfs20, false, 17, 17)
    check t.change.len == 0
    check t.adjustments.len == 0
    check not t.select

  test "decode is deterministic and consistent":
    var buf = newSeq[uint8](32)
    for i in 0 ..< 32: buf[i] = (i * 37 + 11).uint8
    for transient in [false, true]:
      for size in [cfs10, cfs20]:
        var a = initOpusRangeDecoder(buf)
        var b = initOpusRangeDecoder(buf)
        let ta = decodeTf(a, size, transient, 0, CeltNumBands)
        let tb = decodeTf(b, size, transient, 0, CeltNumBands)
        check ta == tb
        check ta.change.len == CeltNumBands
        check ta.adjustments.len == CeltNumBands
        for k in 0 ..< CeltNumBands:
          check ta.adjustments[k] == tfAdjustment(size, transient,
            ta.select, ta.change[k])

  test "inverted range rejects":
    var d = initOpusRangeDecoder([0x00'u8])
    try:
      discard decodeTf(d, cfs20, false, 21, 17)
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "hostile bytes never defect":
    var rng = 0x3C3C3C3C'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    for _ in 0 ..< 1500:
      let n = nextByte().int mod 48
      var buf = newSeq[uint8](n)
      for i in 0 ..< n: buf[i] = nextByte()
      for transient in [false, true]:
        try:
          var d = initOpusRangeDecoder(buf)
          discard decodeTf(d, cfs20, transient, 0, CeltNumBands)
        except AudioError:
          discard
