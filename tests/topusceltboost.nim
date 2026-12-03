import unittest

import audio/codecs/opus_celt_boost
import audio/codecs/opus_range
import audio/errors

suite "opus celt band boosts (RFC 6716 4.3.3)":
  test "quanta pins":
    check bandBoostQuanta(0) == 0
    check bandBoostQuanta(1) == 8
    check bandBoostQuanta(6) == 48
    check bandBoostQuanta(10) == 48
    check bandBoostQuanta(100) == 100
    check bandBoostQuanta(1000) == 1000
    check DynallocLogpInit == 6
    check DynallocLogpMin == 2
    check DynallocLoopLogpAfterFirst == 1

  test "window and table gates reject":
    var d = initOpusRangeDecoder([0x00'u8])
    try:
      discard decodeBandBoosts(d, 5, 3, [0'u32], [0'u32], 100)
      check false
    except AudioError as e:
      check e.kind == ekDecode
    try:
      discard decodeBandBoosts(d, 0, 0, [], [], 100)
      check false
    except AudioError as e:
      check e.kind == ekDecode
    try:
      discard decodeBandBoosts(d, 0, 2, [0'u32], [0'u32, 0], 100)
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "zero stream reads stop bits, grants nothing":
    # All-zero range decodes bit 0 (stop) after one read per band;
    # boosts stay zero and the budget is untouched.
    var d = initOpusRangeDecoder([])
    let o = decodeBandBoosts(d, 0, 3,
      [1000'u32, 1000, 1000], [64'u32, 64, 64], 100)
    check o.perBand.len == 3
    check o.totalBoostEighth == 0
    check o.totalBitsEighth == 100'u32 * 64'u32
    check o.dynallocLogpFinal == DynallocLogpInit
    for b in o.perBand:
      check b.boostEighth == 0

  test "decode is deterministic":
    var buf = newSeq[uint8](48)
    for i in 0 ..< 48: buf[i] = (i * 31 + 9).uint8
    var a = initOpusRangeDecoder(buf)
    var b = initOpusRangeDecoder(buf)
    let caps = [500'u32, 600, 700, 800]
    let bins = [32'u32, 64, 96, 128]
    let oa = decodeBandBoosts(a, 0, 4, caps, bins, 120)
    let ob = decodeBandBoosts(b, 0, 4, caps, bins, 120)
    check oa == ob
    check oa.totalBoostEighth + oa.totalBitsEighth == 120'u32 * 64'u32
    # Boosts respect caps + quanta slack.
    for k in 0 ..< 4:
      let slack = bandBoostQuanta(bins[k])
      check oa.perBand[k].boostEighth <= caps[k] + slack

  test "hostile bytes never defect":
    var rng = 0xB0057ED'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    for _ in 0 ..< 1000:
      let n = nextByte().int mod 40
      var buf = newSeq[uint8](n)
      for i in 0 ..< n: buf[i] = nextByte()
      let m = 1 + nextByte().int mod 5
      var caps = newSeq[uint32](m)
      var bins = newSeq[uint32](m)
      for k in 0 ..< m:
        caps[k] = nextByte().uint32 * 16
        bins[k] = nextByte().uint32
      try:
        var d = initOpusRangeDecoder(buf)
        discard decodeBandBoosts(d, 0, m, caps, bins,
          nextByte().uint32)
      except AudioError:
        discard
