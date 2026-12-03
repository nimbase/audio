import std/options
import unittest

import audio/codecs/opus_types
import audio/codecs/opus
import audio/codecs/opus_range
import audio/codecs/opus_silk_lsf
import audio/codecs/opus_silk_synth
import audio/codecs/opus_silk_walk
import audio/errors

proc walkCfg(bw: OpusSilkBandwidth; twentyMs, voice: bool): SilkWalkConfig =
  SilkWalkConfig(bw: bw, twentyMs: twentyMs, voiceActive: voice,
    firstIndependent: true, prevLogGain: none(uint8),
    prevPrimaryLag: none(int32), scalingPresent: true,
    interpAfterReset: true, prevNlsf: none(array[DLpcMax, int16]),
    prevLen: 0, stereoMid: false, hasMidOnly: false)

proc parsedLenFor(bw: OpusSilkBandwidth; twenty: bool): int =
  ## Parsed excitation samples (MB 10 ms parses 128, uses 120).
  if bw == osbNb: (if twenty: 160 else: 80)
  elif bw == osbMb: (if twenty: 240 else: 128)
  else: (if twenty: 320 else: 160)

suite "opus silk frame walker (RFC 6716 Table-5 order)":
  test "walk then synthesize stays consistent":
    for bw in [osbNb, osbMb, osbWb]:
      for twenty in [false, true]:
        var buf = newSeq[uint8](320)
        for i in 0 ..< 320: buf[i] = (i * 19 + ord(bw) * 7).uint8
        var d = initOpusRangeDecoder(buf)
        let dec = decodeSilkWalkFrame(d, walkCfg(bw, twenty, true))
        check dec.numSubframes == (if twenty: 4 else: 2)
        check dec.eLen == parsedLenFor(bw, twenty)
        var st = newSilkSynthState(bw)
        var f = SilkSynthFrame(sig: dec.sig,
          numSubframes: dec.numSubframes, eLen: dec.eLen,
          ltpScalingQ14: dec.scalingQ14, aQ12Second: dec.lpcSecond,
          aQ12First: dec.lpcFirst, nlsfInterp: dec.nlsfInterp)
        for k in 0 ..< 4:
          f.gainsQ16[k] = dec.gainsQ16[k]
          f.pitchLags[k] = dec.pitchLags[k]
          f.tapsQ7[k] = dec.tapsQ7[k]
        for k in 0 ..< 320:
          f.eQ23[k] = dec.eQ23[k]
        let xq = synthSilkFrame(st, f)
        check xq.len == dec.numSubframes *
          (if bw == osbNb: 40 elif bw == osbMb: 60 else: 80)

  test "deterministic on the same bytes":
    var buf = newSeq[uint8](320)
    for i in 0 ..< 320: buf[i] = (i * 31 + 3).uint8
    var a = initOpusRangeDecoder(buf)
    var b = initOpusRangeDecoder(buf)
    let cfg = walkCfg(osbWb, true, true)
    check decodeSilkWalkFrame(a, cfg) == decodeSilkWalkFrame(b, cfg)

  test "stereo mid channel reads weights":
    var buf = newSeq[uint8](320)
    for i in 0 ..< 320: buf[i] = (i * 13 + 1).uint8
    var d = initOpusRangeDecoder(buf)
    var cfg = walkCfg(osbWb, true, true)
    cfg.stereoMid = true
    cfg.hasMidOnly = false
    let dec = decodeSilkWalkFrame(d, cfg)
    check dec.stereoPred.isSome
    check dec.midOnly.isNone
    var d2 = initOpusRangeDecoder(buf)
    var cfg2 = walkCfg(osbWb, true, true)
    cfg2.stereoMid = true
    cfg2.hasMidOnly = true
    let dec2 = decodeSilkWalkFrame(d2, cfg2)
    check dec2.stereoPred.isSome
    check dec2.midOnly.isSome

  test "chained frames thread gains, lag and nlsf":
    var buf = newSeq[uint8](320)
    for i in 0 ..< 320: buf[i] = (i * 7 + 11).uint8
    var d = initOpusRangeDecoder(buf)
    let first = decodeSilkWalkFrame(d, walkCfg(osbMb, true, true))
    var cfg = walkCfg(osbMb, true, true)
    cfg.firstIndependent = false
    cfg.prevLogGain = some(first.gainsQ16[3].uint8 mod 64)
    cfg.prevPrimaryLag = some(first.pitchLags[3])
    cfg.scalingPresent = false
    cfg.interpAfterReset = false
    cfg.prevNlsf = some(first.nlsf)
    cfg.prevLen = first.dLpc
    let second = decodeSilkWalkFrame(d, cfg)
    check second.numSubframes == 4

  test "hostile bytes only ever raise AudioError":
    var rng = 0x77AA55CC'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    let bws = [osbNb, osbMb, osbWb]
    for _ in 0 ..< 1500:
      let bw = bws[nextByte().int mod 3]
      let twenty = (nextByte() and 1) == 1
      var cfg = SilkWalkConfig(bw: bw, twentyMs: twenty,
        voiceActive: (nextByte() and 1) == 1,
        firstIndependent: (nextByte() and 1) == 1,
        prevLogGain: if (nextByte() and 1) == 1:
          some(nextByte() mod 64) else: none(uint8),
        prevPrimaryLag: if (nextByte() and 1) == 1:
          some(nextByte().int32 * 3) else: none(int32),
        scalingPresent: (nextByte() and 1) == 1,
        interpAfterReset: (nextByte() and 1) == 1,
        prevNlsf: none(array[DLpcMax, int16]),
        prevLen: 0,
        stereoMid: (nextByte() and 1) == 1,
        hasMidOnly: (nextByte() and 1) == 1)
      let len = nextByte().int mod 160
      var buf = newSeq[uint8](len)
      for i in 0 ..< len: buf[i] = nextByte()
      try:
        var d = initOpusRangeDecoder(buf)
        discard decodeSilkWalkFrame(d, cfg)
      except AudioError:
        discard
