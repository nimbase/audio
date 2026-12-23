import std/math
import unittest

import audio/codecs/opus_celt_synth
import audio/errors

suite "opus celt collapse and denormalise (RFC 6716 4.3.5-6)":
  test "denormalise gain pins":
    check denormaliseGain(0.0) == 1.0
    check abs(denormaliseGain(2.0) - 2.0) < 1e-12
    check abs(denormaliseGain(-2.0) - 0.5) < 1e-12

  test "denormalise band scales shape":
    check denormaliseBand([1.0, 0.0, 0.0, 0.0], 2.0) ==
      @[2.0, 0.0, 0.0, 0.0]

  test "anti-collapse is deterministic and bounded":
    var x = newSeq[float64](800)
    for i in 0 ..< 800:
      x[i] = (i mod 7).float64 / 7.0 - 0.5
    var masks = newSeq[uint8](21)
    for i in 0 ..< 21: masks[i] = 0 # collapse everything below.
    var logE, p1, p2: array[2, array[21, float64]]
    var pulses: array[21, int32]
    for i in 0 ..< 21: pulses[i] = 40
    var y = x
    let s1 = antiCollapse(x, 800, masks, 3, 1, 0, 21, logE, p1,
      p2, pulses, 0x12345678'u32)
    let s2 = antiCollapse(y, 800, masks, 3, 1, 0, 21, logE, p1,
      p2, pulses, 0x12345678'u32)
    check x == y
    check s1 == s2
    # Collapsed lines were replaced (not the original ramp).
    check x[0] != (0 mod 7).float64 / 7.0 - 0.5 or x[1] !=
      (1 mod 7).float64 / 7.0 - 0.5

  test "anti-collapse rejects bad geometry":
    var x = newSeq[float64](10)
    var masks = newSeq[uint8](21)
    var logE, p1, p2: array[2, array[21, float64]]
    var pulses: array[21, int32]
    for bad in [(0, 21), (3, 1)]:
      try:
        discard antiCollapse(x, 800, masks, bad[0], 1, 0, bad[1],
          logE, p1, p2, pulses, 0)
        check false
      except AudioError as e:
        check e.kind == ekDecode

  test "hostile bytes never defect":
    var rng = 0xC011A952'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    for _ in 0 ..< 300:
      let n = nextByte().int mod 100
      var x = newSeq[float64](n)
      for i in 0 ..< n:
        x[i] = (nextByte().int - 128).float64 / 256.0
      let m = nextByte().int mod 24
      var masks = newSeq[uint8](m)
      for i in 0 ..< m: masks[i] = nextByte()
      var logE, p1, p2: array[2, array[21, float64]]
      var pulses: array[21, int32]
      for k in 0 ..< 21:
        pulses[k] = (nextByte() mod 64).int32
      try:
        discard antiCollapse(x, 800, masks, nextByte().int mod 5,
          1 + nextByte().int mod 2, 0, 1 + nextByte().int mod 21,
          logE, p1, p2, pulses, 0x12345678'u32)
      except AudioError:
        discard
