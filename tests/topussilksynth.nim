import unittest

import audio/codecs/opus_types
import audio/codecs/opus
import audio/codecs/opus_silk_fix
import audio/codecs/opus_silk_frame
import audio/codecs/opus_silk_lpc
import audio/codecs/opus_silk_synth
import audio/errors

suite "opus silk synthesis core (RFC 6716 4.2.7.9)":
  test "fixed-point helpers pin":
    check smulwb(80, 1024) == 1
    check smulwb(-80, 1024) == -2
    check smlawb(10, 80, 1024) == 11
    check smulbb(300, 200) == 60000
    check smlabb(5, 300, 200) == 60005
    check smmul(high(int32), high(int32)) == 1073741823
    check rshiftRound(65, 8) == 0
    check rshiftRound(1025, 8) == 4
    check rshiftRound(-7, 1) == -3
    check sat16(40000) == 32767
    check sat16(-40000) == -32768
    check sat16(100) == 100
    check smulww(4176, 1024) == 65
    check smulww(80, 1024) == 1
    check lshiftSat32(100, 3) == 800
    check lshiftSat32(high(int32), 3) == high(int32) - 7
    check uabs32(low(int32)) == 0x80000000'u32
    check uabs32(-5) == 5

  test "inverse and division helpers pin":
    check inverse32VarQ(65536, 47) == 2147483646
    check div32VarQ(65536, 131072, 16) == 32767
    check div32VarQ(65536, 65536, 16) == 65535 # Approximation, not exact.
    check ilog64(0) == 0
    check ilog64(1) == 1
    check ilog64(256) == 9

  test "silence in gives silence out, state tracks gain":
    var st = newSilkSynthState(osbNb)
    var f = SilkSynthFrame(sig: stUnvoiced, numSubframes: 2, eLen: 80)
    f.gainsQ16 = [65536'u32, 65536, 0, 0]
    let xq = synthSilkFrame(st, f)
    check xq.len == 80
    for s in xq: check s == 0
    check st.prevGainQ16 == 65536
    # Second silent frame on the same state stays silent.
    let xq2 = synthSilkFrame(st, f)
    for s in xq2: check s == 0

  test "impulse response pins and decays through zero filter":
    var st = newSilkSynthState(osbNb)
    var f = SilkSynthFrame(sig: stUnvoiced, numSubframes: 2, eLen: 80)
    f.gainsQ16 = [65536'u32, 65536, 0, 0]
    f.eQ23[0] = 1024
    let xq = synthSilkFrame(st, f)
    check xq[0] == 4
    for i in 1 ..< 80: check xq[i] == 0

  test "voiced path runs and threads lag state":
    var st = newSilkSynthState(osbWb)
    var f = SilkSynthFrame(sig: stVoiced, numSubframes: 4, eLen: 320)
    f.gainsQ16 = [131072'u32, 131072, 131072, 131072]
    for k in 0 ..< 4:
      f.pitchLags[k] = 100
      f.tapsQ7[k] = [4'i8, 6, 24, 7, 5]
    f.ltpScalingQ14 = 15565
    for k in 0 ..< 16:
      f.aQ12Second[k] = 100
      f.eQ23[k * 7] = 2048
    let xq = synthSilkFrame(st, f)
    check xq.len == 320
    check xq != newSeq[int16](320)
    var st2 = newSilkSynthState(osbWb)
    check synthSilkFrame(st2, f) == xq
    # Threading the same state twice differs from a fresh state run.
    let xqB = synthSilkFrame(st, f)
    check xqB != xq

  test "gain change rescales without defect":
    var st = newSilkSynthState(osbMb)
    var f = SilkSynthFrame(sig: stUnvoiced, numSubframes: 2, eLen: 120)
    f.gainsQ16 = [81920'u32, 1686110208'u32, 0, 0]
    let xq = synthSilkFrame(st, f)
    check xq.len == 120
    check st.prevGainQ16 == 1686110208'i32

  test "hostile params only ever raise AudioError":
    var rng = 0x5EED1234'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    proc nextI32(): int32 =
      cast[int32](nextByte().uint32 or (nextByte().uint32 shl 8) or
        (nextByte().uint32 shl 16) or (nextByte().uint32 shl 24))
    for _ in 0 ..< 1500:
      let bw = [osbNb, osbMb, osbWb][nextByte().int mod 3]
      var st = newSilkSynthState(bw)
      var f = SilkSynthFrame(
        sig: [stInactive, stUnvoiced, stVoiced][nextByte().int mod 3],
        numSubframes: [1, 2, 3, 4, 5][nextByte().int mod 5],
        eLen: nextByte().int)
      for k in 0 ..< 4:
        f.gainsQ16[k] = cast[uint32](nextI32())
        f.pitchLags[k] = nextI32() mod 600
        for t in 0 ..< 5:
          f.tapsQ7[k][t] = cast[int8](nextByte())
      f.ltpScalingQ14 = nextI32()
      for k in 0 ..< 16:
        f.aQ12Second[k] = nextI32()
      for k in 0 ..< 320:
        f.eQ23[k] = nextI32()
      try:
        discard synthSilkFrame(st, f)
      except AudioError:
        discard
