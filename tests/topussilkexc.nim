import unittest

import audio/codecs/opus_types
import audio/codecs/opus
import audio/codecs/opus_range
import audio/codecs/opus_silk_frame
import audio/codecs/opus_silk_exc
import audio/errors

proc pdfSum(a: openArray[uint8]): int =
  for v in a: result += v.int

suite "opus silk excitation (RFC 6716 4.2.7.7-8)":
  test "table 43 and 44 pins":
    check pdfSum([64'u8, 64, 64, 64]) == 256
    check LcgSeedIcdf == [192'u8, 128, 64, 0]
    check shellBlockCount(osbNb, sesTenMs) == 5
    check shellBlockCount(osbMb, sesTenMs) == 8
    check shellBlockCount(osbWb, sesTenMs) == 10
    check shellBlockCount(osbNb, sesTwentyMs) == 10
    check shellBlockCount(osbMb, sesTwentyMs) == 15
    check shellBlockCount(osbWb, sesTwentyMs) == 20
    check excitationSamples(osbNb, sesTenMs) == 80
    check excitationSamples(osbMb, sesTenMs) == 120
    check excitationSamples(osbWb, sesTwentyMs) == 320

  test "tables 45 and 46 sum and terminate":
    check pdfSum([15'u8, 51, 12, 46, 45, 13, 33, 27, 14]) == 256
    check pdfSum([33'u8, 30, 36, 17, 34, 49, 18, 21, 18]) == 256
    check RateLevelIcdfInactive[^1] == 0
    check RateLevelIcdfVoiced[^1] == 0
    for lvl in 0 .. 10:
      let row = pulseCountIcdf(lvl)
      check row.len == 18
      check row[^1] == 0
    # Spot cells pin the transcription.
    check PulseCountIcdfL0[0] == 125
    check PulseCountIcdfL5[17] == 0
    check PulseCountIcdfL8[9] == 124
    check PulseCountIcdfL9[4] == 220
    check PulseCountIcdfL10[16] == 0

  test "split tables have pulses-plus-one live cells":
    for (tab, name) in [(Split16, 0), (Split8, 1), (Split4, 2),
        (Split2, 3)]:
      discard name
      for p in 1 .. 16:
        let row = tab[p - 1]
        check row[p] == 0 # Terminator at index `pulses`.
        check row[p - 1] != 0 or p == 1
        for i in 0 ..< p:
          check row[i] >= row[i + 1]
    check Split16[0] == [130'u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
      0, 0, 0, 0]

  test "tables 51-53 pins":
    check LsbIcdf == [120'u8, 0]
    check signIcdf(stInactive, qoLow, 0) == [254'u8, 0]
    check signIcdf(stInactive, qoHigh, 0) == [198'u8, 0]
    check signIcdf(stUnvoiced, qoLow, 0) == [255'u8, 0]
    check signIcdf(stVoiced, qoLow, 6) == [118'u8, 0]
    check signIcdf(stVoiced, qoHigh, 99) == [102'u8, 0]
    check quantOffsetQ23(stInactive, qoLow) == 25
    check quantOffsetQ23(stInactive, qoHigh) == 60
    check quantOffsetQ23(stVoiced, qoLow) == 8
    check quantOffsetQ23(stVoiced, qoHigh) == 25

  test "lcg seed stays in range and advances":
    for b0 in [0x00'u8, 0xFF, 0x55, 0xC3]:
      var buf = [b0, (b0 xor 0x5A), b0 + 0x33, 0xA5]
      var d = initOpusRangeDecoder(buf)
      check decodeLcgSeed(d) <= 3
    var seen = [false, false, false, false]
    for byte in 0 .. 255:
      var buf = [byte.uint8, byte.uint8 xor 0x5A,
        byte.uint8 + 0x33, 0xA5]
      var d = initOpusRangeDecoder(buf)
      seen[decodeLcgSeed(d)] = true
    check seen == [true, true, true, true]

  test "reconstruction goldens":
    var mags: array[MaxExcitationSamples, int32]
    var signs: array[MaxExcitationSamples, int32]
    mags[0] = 1; signs[0] = 1
    let e = reconstructEQ23(mags.toOpenArray(0, 0),
      signs.toOpenArray(0, 0), stInactive, qoLow, 0)
    check e[0] == 261
    mags[0] = 0
    let z = reconstructEQ23(mags.toOpenArray(0, 0),
      signs.toOpenArray(0, 0), stInactive, qoLow, 0)
    check z[0] == 25
    # Voiced-low offset and a negative sign.
    mags[0] = 3; signs[0] = -1
    let n = reconstructEQ23(mags.toOpenArray(0, 0),
      signs.toOpenArray(0, 0), stVoiced, qoLow, 7)
    # eRaw = -3; e = -768 + 20 + 8 = -740; LCG from seed 7:
    # seed = 7*196314165 + 907633515 mod 2^32.
    let s1 = (7'u32 * 196314165'u32 + 907633515'u32)
    check n[0] == (if (s1 and 0x80000000'u32) != 0: 740 else: -740)

  test "decode honors ranges and is deterministic":
    let sigs = [stInactive, stUnvoiced, stVoiced]
    let qoffs = [qoLow, qoHigh]
    for bw in [osbNb, osbMb, osbWb]:
      for size in [sesTenMs, sesTwentyMs]:
        var buf = newSeq[uint8](160)
        for i in 0 ..< 160: buf[i] = (i * 37 + ord(bw) * 11).uint8
        var a = initOpusRangeDecoder(buf)
        var b = initOpusRangeDecoder(buf)
        let cfg = SilkExcConfig(bw: bw, size: size,
          sig: sigs[ord(bw)], qoff: qoffs[ord(size)], lcgSeed: 2)
        let ea = decodeExcitation(a, cfg)
        let eb = decodeExcitation(b, cfg)
        check ea == eb
        check ea.rateLevel <= 8
        check ea.blocks == shellBlockCount(bw, size)
        check ea.len == ea.blocks * ShellBlockSamples
        for k in 0 ..< ea.blocks:
          check ea.pulses[k] <= 16
          check ea.lsbCounts[k] <= 10

  test "bad lcg seed rejects":
    var buf = [0x11'u8, 0x22]
    var d = initOpusRangeDecoder(buf)
    try:
      discard decodeExcitation(d, SilkExcConfig(bw: osbNb,
        size: sesTenMs, sig: stVoiced, qoff: qoLow, lcgSeed: 4))
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "hostile bytes only ever raise AudioError":
    var rng = 0x1BADB002'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    let bws = [osbNb, osbMb, osbWb]
    let sigs = [stInactive, stUnvoiced, stVoiced]
    for _ in 0 ..< 2000:
      let cfg = SilkExcConfig(bw: bws[nextByte().int mod 3],
        size: [sesTenMs, sesTwentyMs][nextByte().int mod 2],
        sig: sigs[nextByte().int mod 3],
        qoff: [qoLow, qoHigh][nextByte().int mod 2],
        lcgSeed: nextByte() mod 5)
      let len = nextByte().int mod 96
      var buf = newSeq[uint8](len)
      for i in 0 ..< len: buf[i] = nextByte()
      try:
        var d = initOpusRangeDecoder(buf)
        discard decodeExcitation(d, cfg)
      except AudioError:
        discard
