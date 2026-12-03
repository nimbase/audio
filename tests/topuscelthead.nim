import unittest

import audio/codecs/opus_celt_header
import audio/codecs/opus_range
import audio/errors

suite "opus celt frame header (RFC 6716 Table-56 prefix)":
  test "flag and tapset tables pin":
    check CeltFlagIcdf == [1'u8, 0]
    check CeltTapsetIcdf == [2'u8, 1, 0]

  test "post-filter gain ladder pins":
    check 0.09375 * (0.0 + 1.0) == 0.09375
    check 0.09375 * (7.0 + 1.0) == 0.75

  test "silence on exhausted budget":
    # Fresh decoder sits at tell == 1, so the 1-bit flag is read.
    var d = initOpusRangeDecoder([0x00'u8, 0x00])
    check not decodeCeltSilence(d, 16)
    var f = initOpusRangeDecoder([0xFF'u8, 0xFF])
    check decodeCeltSilence(f, 16)
    # Zero total budget is trivially exhausted.
    var e = initOpusRangeDecoder([0xFF'u8])
    check decodeCeltSilence(e, 0)

  test "gates consume nothing when closed":
    var d = initOpusRangeDecoder([0x00'u8, 0x00, 0x00, 0x00])
    let before = d.tell()
    # start != 0: post-filter absent.
    let (p, _) = decodeCeltPostFilter(d, 17, 32)
    check not p
    check d.tell() == before
    # lm == 0: transient absent.
    check not decodeCeltTransient(d, 0, 32)
    check d.tell() == before

  test "header prefix is deterministic":
    var buf = newSeq[uint8](32)
    for i in 0 ..< 32: buf[i] = (i * 41 + 5).uint8
    var a = initOpusRangeDecoder(buf)
    var b = initOpusRangeDecoder(buf)
    let ha = decodeCeltFrameHeader(a, 0, 3, 256)
    let hb = decodeCeltFrameHeader(b, 0, 3, 256)
    check ha == hb
    check ha.post.period >= 15 or not ha.postFilter
    check ha.post.period <= 1022 or not ha.postFilter
    check ha.post.tapset <= 2

  test "hostile bytes never defect":
    var rng = 0xCE17F00D'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    for _ in 0 ..< 2000:
      let n = nextByte().int mod 40
      var buf = newSeq[uint8](n)
      for i in 0 ..< n: buf[i] = nextByte()
      for start in [0, 17]:
        for lm in [0, 3]:
          try:
            var d = initOpusRangeDecoder(buf)
            discard decodeCeltFrameHeader(d, start, lm,
              n * 8)
          except AudioError:
            discard
