import std/options
import unittest

import audio/codecs/opus_types
import audio/codecs/opus
import audio/codecs/opus_range
import audio/codecs/opus_silk_lsf
import audio/codecs/opus_silk_nlsf
import audio/codecs/opus_silk_nlsf2
import audio/errors

proc stableEnough(n2: NlsfStabilized; bw: OpusSilkBandwidth): bool =
  for k in 0 ..< n2.len:
    let prev = if k == 0: 0'i32 else: n2.nlsfQ15[k - 1].int32
    let nd =
      if bw == osbWb: NdeltaMinQ15Wb[k]
      else: NdeltaMinQ15NbMb[k]
    if n2.nlsfQ15[k].int32 - prev < nd: return false
  true

suite "opus silk nlsf stabilize and interp (RFC 6716 4.2.7.5.4-5)":
  test "table 25 lengths and spot checks":
    check NdeltaMinQ15NbMb.len == DLpcNbMb + 1
    check NdeltaMinQ15Wb.len == DLpcWb + 1
    check NdeltaMinQ15NbMb[0] == 250
    check NdeltaMinQ15NbMb[10] == 461
    check NdeltaMinQ15Wb[0] == 100
    check NdeltaMinQ15Wb[2] == 40
    check NdeltaMinQ15Wb[6] == 5
    check NdeltaMinQ15Wb[16] == 347
    check LsfInterpIcdf == [243'u8, 221, 192, 181, 0]

  test "addSat16 saturates at the rails":
    check addSat16(32760, 100) == 32767
    check addSat16(-32760, -100) == -32768
    check addSat16(100, 200) == 300

  test "already-spaced vectors pass through untouched":
    for bw in [osbNb, osbWb]:
      let dLpc = if bw == osbWb: DLpcWb else: DLpcNbMb
      var v: array[DLpcMax, int32]
      for k in 0 ..< dLpc:
        v[k] = 1000'i32 + k.int32 * 2000
      var copy = v
      if bw == osbWb: stabilizeNlsf(copy, dLpc, NdeltaMinQ15Wb)
      else: stabilizeNlsf(copy, dLpc, NdeltaMinQ15NbMb)
      for k in 0 ..< dLpc: check copy[k] == v[k]

  test "stabilization enforces spacing on hostile inputs":
    var rng = 0x11223344'u32
    proc nextVal(): int32 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng mod 40000).int32 - 3000
    for bw in [osbNb, osbWb]:
      let dLpc = if bw == osbWb: DLpcWb else: DLpcNbMb
      for _ in 0 ..< 200:
        var r: NlsfReconstructed
        var raw: array[DLpcMax, int16]
        for k in 0 ..< DLpcMax:
          raw[k] = clamp(nextVal(), -32768, 32767).int16
        r = NlsfReconstructed(len: dLpc, nlsfQ15: raw)
        let s = stabilizeReconstructed(bw, r)
        check s.len == dLpc
        check stableEnough(s, bw)
        for k in 0 ..< dLpc:
          check s.nlsfQ15[k] >= 0 and s.nlsfQ15[k] <= 32767

  test "stabilized length must match the bandwidth":
    var r = NlsfReconstructed(len: DLpcNbMb)
    try:
      discard stabilizeReconstructed(osbWb, r)
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "interpolation honors contexts":
    var n2v: array[DLpcMax, int16]
    var n0v: array[DLpcMax, int16]
    for k in 0 ..< DLpcMax:
      n2v[k] = (1000 + k * 100).int16
      n0v[k] = (500 + k * 50).int16
    let n2 = NlsfStabilized(len: DLpcWb, nlsfQ15: n2v)
    let n0 = some(n0v)
    # Factor 4 is the identity: n1 == n2.
    let id = interpolateNlsf(n2, n0, 4, licTwentyMs)
    check id.wQ2.get == 4
    check id.hasFirstHalf
    for k in 0 ..< DLpcWb: check id.n1Q15[k] == n2v[k]
    # Factor 0 copies the history.
    let h0 = interpolateNlsf(n2, n0, 0, licTwentyMs)
    for k in 0 ..< DLpcWb: check h0.n1Q15[k] == n0v[k]
    # Factor 2 averages (arithmetic shift floors toward -inf).
    let h2 = interpolateNlsf(n2, n0, 2, licTwentyMs)
    for k in 0 ..< DLpcWb:
      check h2.n1Q15[k] == (n0v[k].int32 +
        ((2 * (n2v[k].int32 - n0v[k].int32)) shr 2)).int16
    # Reset context forces 4 even with factor 0 and no history.
    let rs = interpolateNlsf(n2, n0, 0, licTwentyMsAfterReset)
    for k in 0 ..< DLpcWb: check rs.n1Q15[k] == n2v[k]
    check rs.wQ2.get == 0 # Decoded value kept; 4 used internally.
    let nh = interpolateNlsf(n2, none(array[DLpcMax, int16]), 0,
      licTwentyMs)
    for k in 0 ..< DLpcWb: check nh.n1Q15[k] == n2v[k]
    # Bad factor rejects.
    try:
      discard interpolateNlsf(n2, n0, 5, licTwentyMs)
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "ten-ms decode reads no factor":
    var buf = [0xFF'u8, 0xFF, 0xFF, 0xFF]
    var d = initOpusRangeDecoder(buf)
    let before = d.tell()
    var n2v: array[DLpcMax, int16]
    let r = decodeLsfInterp(d, NlsfStabilized(len: DLpcNbMb,
      nlsfQ15: n2v), none(array[DLpcMax, int16]), licTenMs)
    check not r.hasFirstHalf
    check r.wQ2.isNone
    check d.tell() == before

  test "twenty-ms decode consumes the factor and is deterministic":
    var buf = newSeq[uint8](32)
    for i in 0 ..< 32: buf[i] = (i * 19 + 1).uint8
    var n2v: array[DLpcMax, int16]
    var n0v: array[DLpcMax, int16]
    for k in 0 ..< DLpcMax:
      n2v[k] = (2000 + k * 137).int16
      n0v[k] = (1000 + k * 61).int16
    let n2 = NlsfStabilized(len: DLpcWb, nlsfQ15: n2v)
    let n0 = some(n0v)
    var a = initOpusRangeDecoder(buf)
    var b = initOpusRangeDecoder(buf)
    let ra = decodeLsfInterp(a, n2, n0, licTwentyMs)
    let rb = decodeLsfInterp(b, n2, n0, licTwentyMs)
    check ra == rb
    check ra.wQ2.get <= 4
    check ra.hasFirstHalf
    # Same factor through the split entry agrees.
    check interpolateNlsf(n2, n0, ra.wQ2.get,
      licTwentyMs) == ra
