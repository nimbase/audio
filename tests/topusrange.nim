import unittest

import audio/codecs/opus_range

suite "opus range decoder (RFC 6716 section 4.1)":
  test "empty init satisfies the invariant, tell is 1":
    let d = initOpusRangeDecoder([])
    check d.rangeSize() > RngMin
    check not d.hasError()
    check d.tell() == 1

  test "non-empty init holds the invariant":
    var buf = [0xAB'u8, 0xCD, 0xEF, 0x12]
    let d = initOpusRangeDecoder(buf)
    check d.rangeSize() > RngMin
    check not d.hasError()
    check d.tell() >= 1

  test "logp bit bias follows the stream extremes":
    var zeros = newSeq[uint8](16)
    var d0 = initOpusRangeDecoder(zeros)
    var n0 = 0
    for _ in 0 ..< 32:
      if d0.decBitLogp(1) == 0: inc n0
    check not d0.hasError()
    check n0 > 16
    var ones = newSeq[uint8](16)
    for i in 0 ..< 16: ones[i] = 0xFF
    var d1 = initOpusRangeDecoder(ones)
    var n1 = 0
    for _ in 0 ..< 32:
      if d1.decBitLogp(1) == 1: inc n1
    check not d1.hasError()
    check n1 > 16

  test "raw bits come LSB-first from the end":
    var buf = [0x00'u8, 0x00, 0xA6]
    var d = initOpusRangeDecoder(buf)
    check d.decBits(4) == 0x6
    check d.decBits(4) == 0xA
    check not d.hasError()

  test "raw bits zero-extend past the frame end":
    var buf = [0xFF'u8, 0xFF]
    var d = initOpusRangeDecoder(buf)
    for _ in 0 ..< 4:
      check d.decBits(4) == 0xF
    discard d.decBits(8)
    check not d.hasError()

  test "decBits(0) is a no-op, oversize latches":
    var buf = [0x12'u8, 0x34, 0x56]
    var d = initOpusRangeDecoder(buf)
    let before = d.tell()
    check d.decBits(0) == 0
    check d.tell() == before
    check not d.hasError()
    var bad = [0xAA'u8, 0xBB, 0xCC, 0xDD]
    var e = initOpusRangeDecoder(bad)
    check e.decBits(33) == 0
    check e.hasError()

  test "decUint small and large stay in range":
    var buf = [0x42'u8, 0x18, 0xC3, 0x7F]
    var d = initOpusRangeDecoder(buf)
    for _ in 0 ..< 8:
      check d.decUint(200) < 200
    check not d.hasError()
    var big = newSeq[uint8](64)
    for i in 0 ..< 64: big[i] = i.uint8
    var d2 = initOpusRangeDecoder(big)
    for _ in 0 ..< 8:
      check d2.decUint(1_000_000) < 1_000_000

  test "decUint degenerate widths consume nothing":
    var buf = [0x12'u8, 0x34, 0x56]
    var d = initOpusRangeDecoder(buf)
    let before = d.tell()
    check d.decUint(1) == 0
    check d.decUint(0) == 0
    check d.tell() == before

  test "tell never goes backwards, frac identity holds":
    var buf = [0xA3'u8, 0x7F, 0x10, 0x5C, 0xE8, 0x91, 0x42, 0xB7]
    var d = initOpusRangeDecoder(buf)
    check d.tell() == 1
    for _ in 0 ..< 12:
      let whole = d.tell()
      let frac = d.tellFrac()
      check (frac + 7) div 8 == whole
      check frac >= 1 and frac <= 8 or whole > 1
      discard d.decBitLogp(1)
      discard d.decBits(2)
    var prev = 0'u32
    var d2 = initOpusRangeDecoder(buf)
    for _ in 0 ..< 16:
      discard d2.decBitLogp(2)
      let now = d2.tell()
      check now >= prev
      prev = now

  test "decodeBin matches the generic path":
    for ftb in [1'u32, 4, 8, 12, 15]:
      var buf = [0x37'u8, 0x91, 0xC4, 0x18, 0xA2, 0x5D, 0x6E, 0xFF]
      var a = initOpusRangeDecoder(buf)
      var b = initOpusRangeDecoder(buf)
      let viaBin = a.decodeBin(ftb)
      let viaGen = b.ecDecode(1'u32 shl ftb)
      check viaBin == viaGen
      check viaBin < (1'u32 shl ftb)

  test "icdf matches logp for binary PDFs":
    var buf = [0xDE'u8, 0xAD, 0xBE, 0xEF, 0x10, 0x32, 0x54, 0x76]
    let icdf = [1'u8, 0]
    var a = initOpusRangeDecoder(buf)
    var b = initOpusRangeDecoder(buf)
    for _ in 0 ..< 16:
      check a.decBitLogp(3) == b.decIcdf(icdf, 3)
    check not a.hasError() and not b.hasError()

  test "uniform icdf stays in range, single-symbol is zero":
    let uni = [7'u8, 6, 5, 4, 3, 2, 1, 0]
    var buf = [0x42'u8, 0x18, 0xC3, 0x7F, 0x55, 0xAA, 0x33, 0xCC]
    var d = initOpusRangeDecoder(buf)
    for _ in 0 ..< 16:
      check d.decIcdf(uni, 3) < 8
    check not d.hasError()
    var buf2 = [0x77'u8, 0x33, 0x11, 0xAA]
    var s = initOpusRangeDecoder(buf2)
    for _ in 0 ..< 4:
      check s.decIcdf([0'u8], 3) == 0
    check not s.hasError()

  test "unterminated icdf latches, split path matches fused":
    var buf = [0x42'u8, 0x18, 0xC3, 0x7F]
    var d = initOpusRangeDecoder(buf)
    discard d.decIcdf([], 3)
    check d.hasError()
    let uni = [7'u8, 6, 5, 4, 3, 2, 1, 0]
    let ft = 8'u32
    var fused = initOpusRangeDecoder(buf)
    var split = initOpusRangeDecoder(buf)
    for _ in 0 ..< 16:
      let kFused = fused.decIcdf(uni, 3)
      let fs = split.ecDecode(ft)
      var kSplit = 0'u32
      var fl = 0'u32
      var fh = ft - uni[0].uint32
      for idx in 0 ..< uni.len - 1:
        if fs < fh: break
        fl = ft - uni[idx].uint32
        fh = ft - uni[idx + 1].uint32
        kSplit = (idx + 1).uint32
      split.ecDecUpdate(fl, fh, ft)
      check kFused == kSplit
    check not fused.hasError() and not split.hasError()

  test "malformed ecDecUpdate latches, valid passes":
    var buf = [0x42'u8, 0x18, 0xC3, 0x7F]
    var d = initOpusRangeDecoder(buf)
    d.ecDecUpdate(2, 2, 8)
    check d.hasError()
    var d2 = initOpusRangeDecoder(buf)
    d2.ecDecUpdate(0, 8, 8)
    check not d2.hasError()
    var d3 = initOpusRangeDecoder(buf)
    discard d3.ecDecode(0)
    check d3.hasError()

  test "shrinkBuffer pins the hybrid tail split":
    var buf = [0x42'u8, 0x18, 0xC3, 0x7F, 0x55, 0xAA, 0x33, 0xCC]
    var d = initOpusRangeDecoder(buf)
    d.shrinkBuffer(8) # no-op shrink inside the consumed prefix
    check not d.hasError()
    var d2 = initOpusRangeDecoder(buf)
    d2.shrinkBuffer(99) # beyond the buffer: latch
    check d2.hasError()
    var d3 = initOpusRangeDecoder(buf)
    discard d3.decBits(8) # raw side touched: any shrink latches
    d3.shrinkBuffer(7)
    check d3.hasError()
    var d4 = initOpusRangeDecoder(buf)
    discard d4.decUint(200) # range side past the split: latch
    d4.shrinkBuffer(2)
    check d4.hasError()

  test "oversize logp and ftb latch instead of shifting out":
    var buf = [0x42'u8, 0x18, 0xC3, 0x7F]
    var d = initOpusRangeDecoder(buf)
    check d.decBitLogp(40) == 0
    check d.hasError()
    var d2 = initOpusRangeDecoder(buf)
    check d2.decodeBin(40) == 0
    check d2.hasError()
