import std/options
import unittest

import audio/codecs/opus_types
import audio/codecs/opus
import audio/codecs/opus_range
import audio/codecs/opus_silk_frame
import audio/errors

proc pdfSum(a: openArray[uint8]): int =
  for v in a: result += v.int

proc isCappedDecreasing(a: openArray[uint8]): bool =
  for i in 0 ..< a.len - 1:
    if a[i] < a[i + 1]: return false
  true

suite "opus silk frame header (RFC 6716 section 4.2.7.1-5.1)":
  test "table 6 pdf sums and icdf shape":
    let pdf1 = [7'u8, 2, 1, 1, 1, 10, 24, 8, 1, 1, 3, 23, 92, 23, 3,
      1, 1, 8, 24, 10, 1, 1, 1, 2, 7]
    check pdfSum(pdf1) == 256
    check StereoStage1Icdf.len == 25
    check isCappedDecreasing(StereoStage1Icdf)
    check StereoStage1Icdf[^1] == 0
    check StereoStage1Icdf[12] == (256 - 174).uint8
    check StereoStage2Icdf == [171'u8, 85, 0]
    check StereoStage3Icdf == [205'u8, 154, 102, 51, 0]

  test "tables 8 and 9 transcribe":
    check MidOnlyIcdf == [64'u8, 0]
    check FrameTypeInactiveIcdf == [230'u8, 0]
    check FrameTypeActiveIcdf == [232'u8, 158, 10, 0]

  test "table 14 rows sum to 256, icdfs decrease to zero":
    for pdf in [LsfStage1PdfNbMbInactive, LsfStage1PdfNbMbVoiced,
        LsfStage1PdfWbInactive, LsfStage1PdfWbVoiced]:
      check pdfSum(pdf) == 256
    for icdf in [LsfStage1IcdfNbMbInactive, LsfStage1IcdfNbMbVoiced,
        LsfStage1IcdfWbInactive, LsfStage1IcdfWbVoiced]:
      check icdf.len == 33
      check isCappedDecreasing(icdf)
      check icdf[^1] == 0

  test "stereo weights golden and bounds":
    let w = stereoWeightsOf(StereoWeightSymbols(n: 0, i0: 0, i1: 0,
      i2: 0, i3: 0))
    check w.w0Q13 == 0
    check w.w1Q13 == -13364
    # Exhaustive sweep: 5625 quintuples. w1 spans one table +
    # interpolation step; w0 subtracts w1, roughly doubling the span.
    # Extrema are pinned exact (symmetric, deterministic from Table 7).
    var lo0 = high(int32); var hi0 = low(int32)
    var lo1 = high(int32); var hi1 = low(int32)
    for n in 0'u8 .. 24'u8:
      for i0 in 0'u8 .. 2'u8:
        for i1 in 0'u8 .. 4'u8:
          for i2 in 0'u8 .. 2'u8:
            for i3 in 0'u8 .. 4'u8:
              let v = stereoWeightsOf(StereoWeightSymbols(n: n, i0: i0,
                i1: i1, i2: i2, i3: i3))
              lo0 = min(lo0, v.w0Q13); hi0 = max(hi0, v.w0Q13)
              lo1 = min(lo1, v.w1Q13); hi1 = max(hi1, v.w1Q13)
    check (lo0, hi0) == (-26726'i32, 26726'i32)
    check (lo1, hi1) == (-13364'i32, 13362'i32)

  test "frame-type table maps all six symbols":
    check frameTypeToSignalQoff(0) == (stInactive, qoLow)
    check frameTypeToSignalQoff(1) == (stInactive, qoHigh)
    check frameTypeToSignalQoff(2) == (stUnvoiced, qoLow)
    check frameTypeToSignalQoff(3) == (stUnvoiced, qoHigh)
    check frameTypeToSignalQoff(4) == (stVoiced, qoLow)
    check frameTypeToSignalQoff(5) == (stVoiced, qoHigh)
    check frameKindFor(false, false) == fkRegularInactive
    check frameKindFor(true, false) == fkRegularActive
    check frameKindFor(false, true) == fkLbrr
    check frameKindFor(true, true) == fkLbrr

  test "decode is deterministic and honors the config":
    let cfgs = [
      SilkFrameConfig(stereo: false, stereoMidChannel: false,
        hasMidOnlyFlag: false, kind: fkRegularInactive),
      SilkFrameConfig(stereo: false, stereoMidChannel: false,
        hasMidOnlyFlag: false, kind: fkRegularActive),
      SilkFrameConfig(stereo: true, stereoMidChannel: true,
        hasMidOnlyFlag: true, kind: fkRegularActive),
      SilkFrameConfig(stereo: true, stereoMidChannel: false,
        hasMidOnlyFlag: false, kind: fkLbrr),
      SilkFrameConfig(stereo: true, stereoMidChannel: true,
        hasMidOnlyFlag: false, kind: fkRegularInactive)]
    let bws = [osbNb, osbMb, osbWb]
    for ci in 0 ..< cfgs.len:
      for bw in bws:
        var buf = newSeq[uint8](64)
        for i in 0 ..< 64: buf[i] = (i * 31 + ci * 17).uint8
        var a = initOpusRangeDecoder(buf)
        var b = initOpusRangeDecoder(buf)
        let ha = decodeSilkFrameHeader(a, cfgs[ci], bw)
        let hb = decodeSilkFrameHeader(b, cfgs[ci], bw)
        check ha == hb
        check ha.stereoPred.isSome == (cfgs[ci].stereo and
          cfgs[ci].stereoMidChannel)
        check ha.midOnlyFlag.isSome == cfgs[ci].hasMidOnlyFlag
        check ha.lsfStage1 < 32
        case cfgs[ci].kind
        of fkRegularInactive: check ha.frameType <= 1
        of fkRegularActive, fkLbrr: check ha.frameType >= 2

  test "split entries match the fused header":
    let cfg = SilkFrameConfig(stereo: true, stereoMidChannel: true,
      hasMidOnlyFlag: true, kind: fkRegularActive)
    var buf = newSeq[uint8](64)
    for i in 0 ..< 64: buf[i] = (i * 11 + 5).uint8
    var a = initOpusRangeDecoder(buf)
    var b = initOpusRangeDecoder(buf)
    let fused = decodeSilkFrameHeader(a, cfg, osbWb)
    let pre = decodePreGains(b, cfg)
    let i1 = decodeLsfStage1(b, osbWb, pre.sig)
    check fused.stereoPred == pre.pred
    check fused.midOnlyFlag == pre.midOnly
    check fused.frameType == pre.frameType
    check fused.signalType == pre.sig
    check fused.qoffType == pre.qoff
    check fused.lsfStage1 == i1

  test "hostile bytes only ever raise AudioError":
    var rng = 0x2468ACE0'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    let bws = [osbNb, osbMb, osbWb]
    for _ in 0 ..< 3000:
      let cfg = SilkFrameConfig(stereo: (nextByte() and 1) == 1,
        stereoMidChannel: (nextByte() and 1) == 1,
        hasMidOnlyFlag: (nextByte() and 1) == 1,
        kind: [fkRegularInactive, fkRegularActive,
          fkLbrr][nextByte().int mod 3])
      let bw = bws[nextByte().int mod 3]
      let len = nextByte().int mod 64
      var buf = newSeq[uint8](len)
      for i in 0 ..< len: buf[i] = nextByte()
      try:
        var d = initOpusRangeDecoder(buf)
        discard decodeSilkFrameHeader(d, cfg, bw)
      except AudioError:
        discard
