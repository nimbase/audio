import unittest

import audio/codecs/opus_types
import audio/codecs/opus

import audio/codecs/opus
import audio/codecs/opus_silk_lpc
import audio/codecs/opus_silk_lsf
import audio/errors

proc isPermutation(a: openArray[uint8]; n: int): bool =
  if a.len != n: return false
  var seen = newSeq[bool](n)
  for v in a:
    if v.int >= n or seen[v.int]: return false
    seen[v.int] = true
  true

suite "opus silk lsf to lpc (RFC 6716 4.2.7.5.6-8)":
  test "table 27 rows are permutations":
    check isPermutation(OrderingNbMb, 10)
    check isPermutation(OrderingWb, 16)
    check OrderingNbMb[0] == 0
    check OrderingNbMb[1] == 9
    check OrderingNbMb[9] == 7
    check OrderingWb[0] == 0
    check OrderingWb[1] == 15
    check OrderingWb[8] == 2
    check OrderingWb[15] == 1

  test "table 28 endpoints and antisymmetry":
    check CosQ12[0] == 4096
    check CosQ12[64] == 0
    check CosQ12[128] == -4096
    for i in 0 .. 128:
      check CosQ12[128 - i] == -CosQ12[i]

  test "zero nlsf maps to a flat cosine vector":
    var z: array[DLpcMax, int16]
    let c = nlsfToCQ17(osbNb, z, DLpcNbMb)
    for k in 0 ..< DLpcNbMb:
      check c[k] == 131072
    var z16: array[DLpcMax, int16]
    let c16 = nlsfToCQ17(osbWb, z16, DLpcWb)
    for k in 0 ..< DLpcWb:
      check c16[k] == 131072

  test "out-of-range nlsf and bad lengths reject":
    var bad: array[DLpcMax, int16]
    bad[3] = -1
    try:
      discard nlsfToCQ17(osbNb, bad, DLpcNbMb)
      check false
    except AudioError as e:
      check e.kind == ekDecode
    var ok: array[DLpcMax, int16]
    try:
      discard nlsfToCQ17(osbWb, ok, DLpcNbMb)
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "zero filter is stable, hot dc is not":
    var z: array[DLpcMax, int32]
    check isLpcStable(z, DLpcNbMb)
    var hot: array[DLpcMax, int32]
    for k in 0 ..< DLpcNbMb: hot[k] = 4096
    check not isLpcStable(hot, DLpcNbMb)

  test "full pipeline is stable and deterministic":
    var rng = 0x0BADF00D'u32
    for bw in [osbNb, osbWb]:
      let dLpc = if bw == osbWb: DLpcWb else: DLpcNbMb
      for _ in 0 ..< 30:
        var nlsf: array[DLpcMax, int16]
        var v = 200 + (rng mod 500).int32
        rng = rng * 1664525'u32 + 1013904223'u32
        for k in 0 ..< dLpc:
          v += 300 + (rng mod 2200).int32
          rng = rng * 1664525'u32 + 1013904223'u32
          nlsf[k] = min(v, 32767).int16
        let lpc = predictionGainLimited(rangeLimited(
          lpcFromNlsf(bw, nlsf, dLpc)))
        check lpc.len == dLpc
        check lpc.rounds <= 16
        var back: array[DLpcMax, int32]
        for k in 0 ..< dLpc: back[k] = lpc.a[k]
        check isLpcStable(back, dLpc)
        # Deterministic rerun.
        let lpc2 = predictionGainLimited(rangeLimited(
          lpcFromNlsf(bw, nlsf, dLpc)))
        check lpc2.a == lpc.a
        check lpc2.rounds == lpc.rounds

  test "hostile q17 always terminates stable":
    var a: array[DLpcMax, int32]
    for k in 0 ..< DLpcMax:
      a[k] = if (k and 1) == 0: high(int32) else: low(int32)
    let lpc = predictionGainLimited(rangeLimited(LpcQ17(
      len: DLpcNbMb, a32: a)))
    check lpc.len == DLpcNbMb
    var back: array[DLpcMax, int32]
    for k in 0 ..< DLpcNbMb: back[k] = lpc.a[k]
    check isLpcStable(back, DLpcNbMb)
