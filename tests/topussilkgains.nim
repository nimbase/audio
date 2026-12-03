import std/options
import unittest

import audio/codecs/opus_range
import audio/codecs/opus_silk_frame
import audio/codecs/opus_silk_gains
import audio/errors

proc pdfSum(a: openArray[uint8]): int =
  for v in a: result += v.int

suite "opus silk subframe gains (RFC 6716 section 4.2.7.4)":
  test "tables 11-13 sum and transcribe":
    check pdfSum([32'u8, 112, 68, 29, 12, 1, 1, 1]) == 256
    check pdfSum([2'u8, 17, 45, 60, 62, 47, 19, 4]) == 256
    check pdfSum([1'u8, 3, 26, 71, 94, 50, 9, 2]) == 256
    check GainMsbIcdfInactive == [224'u8, 112, 44, 15, 3, 2, 1, 0]
    check GainMsbIcdfUnvoiced == [254'u8, 237, 192, 132, 70, 23, 4, 0]
    check GainMsbIcdfVoiced == [255'u8, 252, 226, 155, 61, 11, 2, 0]
    check GainLsbIcdf == [224'u8, 192, 160, 128, 96, 64, 32, 0]
    check GainDeltaIcdf.len == 41
    check GainDeltaIcdf[0] == 250
    check GainDeltaIcdf[3] == 203
    check GainDeltaIcdf[4] == 71
    check GainDeltaIcdf[^1] == 0
    for i in 0 ..< GainDeltaIcdf.len - 1:
      check GainDeltaIcdf[i] >= GainDeltaIcdf[i + 1]

  test "dequant endpoints and monotonicity":
    check silkGainsDequant(0) == SilkGainQ16Min
    check silkGainsDequant(0) == 81_920
    check silkGainsDequant(63) == SilkGainQ16Max
    check silkGainsDequant(63) == 1_686_110_208
    var prev = 0'u32
    for g in 0'u8 .. 63'u8:
      let v = silkGainsDequant(g)
      check v >= prev
      prev = v
    try:
      discard silkGainsDequant(64)
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "delta formula pins":
    check deltaLogGain(0, 40) == 36
    check deltaLogGain(4, 40) == 40
    check deltaLogGain(40, 0) == 63
    check deltaLogGain(40, 63) == 63
    check deltaLogGain(0, 0) == 0

  test "decode honors counts and clamps":
    for sig in [stInactive, stUnvoiced, stVoiced]:
      for n in [2, 4]:
        var buf = newSeq[uint8](64)
        for i in 0 ..< 64: buf[i] = (i * 37 + n * 11).uint8
        var d = initOpusRangeDecoder(buf)
        let g = decodeSilkGains(d, SilkGainsConfig(
          signalType: sig, numSubframes: n,
          firstIndependent: true, prevLogGain: none(uint8)))
        check g.len == n
        for k in 0 ..< n:
          check g.gains[k] <= 63
        check g.lastLogGain() == g.gains[n - 1]
        let q = g.dequantQ16()
        for k in 0 ..< n:
          check q[k] >= SilkGainQ16Min
          check q[k] <= SilkGainQ16Max

  test "independent clamp floors at prev minus 16":
    # With prev = 48, any index below 32 decodes to exactly 32.
    # Drive many buffers; clamped outputs never fall below 32 when
    # the index path is taken with prev = 48.
    for i in 0 ..< 200:
      var buf = newSeq[uint8](16)
      for j in 0 ..< 16: buf[j] = (i * 13 + j * 7).uint8
      var d = initOpusRangeDecoder(buf)
      let g = decodeSilkGains(d, SilkGainsConfig(
        signalType: stInactive, numSubframes: 2,
        firstIndependent: true, prevLogGain: some(48'u8)))
      check g.gains[0] >= 32

  test "delta without base and bad counts reject":
    var buf = [0x55'u8, 0xAA, 0x33, 0xCC]
    for n in [0, 1, 3, 5]:
      var d = initOpusRangeDecoder(buf)
      try:
        discard decodeSilkGains(d, SilkGainsConfig(
          signalType: stVoiced, numSubframes: n,
          firstIndependent: true, prevLogGain: none(uint8)))
        check false
      except AudioError as e:
        check e.kind == ekDecode
    var d2 = initOpusRangeDecoder(buf)
    try:
      discard decodeSilkGains(d2, SilkGainsConfig(
        signalType: stVoiced, numSubframes: 2,
        firstIndependent: false, prevLogGain: none(uint8)))
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "deterministic across buffers, gains chain":
    var buf = newSeq[uint8](64)
    for i in 0 ..< 64: buf[i] = (i * 53 + 11).uint8
    var a = initOpusRangeDecoder(buf)
    var b = initOpusRangeDecoder(buf)
    let cfg = SilkGainsConfig(signalType: stVoiced, numSubframes: 4,
      firstIndependent: true, prevLogGain: some(20'u8))
    check decodeSilkGains(a, cfg) == decodeSilkGains(b, cfg)

  test "hostile bytes only ever raise AudioError":
    var rng = 0x5EED1234'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    let sigs = [stInactive, stUnvoiced, stVoiced]
    for _ in 0 ..< 3000:
      let cfg = SilkGainsConfig(
        signalType: sigs[nextByte().int mod 3],
        numSubframes: [2, 4][nextByte().int mod 2],
        firstIndependent: (nextByte() and 1) == 1,
        prevLogGain: if (nextByte() and 1) == 1:
          some(nextByte() mod 64) else: none(uint8))
      let len = nextByte().int mod 48
      var buf = newSeq[uint8](len)
      for i in 0 ..< len: buf[i] = nextByte()
      try:
        var d = initOpusRangeDecoder(buf)
        discard decodeSilkGains(d, cfg)
      except AudioError:
        discard
