import std/options
import unittest

import audio/codecs/opus_types
import audio/codecs/opus
import audio/codecs/opus_range
import audio/codecs/opus_silk_lsf
import audio/codecs/opus_silk_nlsf
import audio/errors

suite "opus silk nlsf reconstruction (RFC 6716 section 4.2.7.5.3)":
  test "tables 23 and 24 are monotone with byte entries":
    for row in NbMbStage1Cb1Q8:
      for k in 0 ..< row.len - 1:
        check row[k] <= row[k + 1]
      check row[^1] < 256
    for row in WbStage1Cb1Q8:
      for k in 0 ..< row.len - 1:
        check row[k] <= row[k + 1]
      check row[^1] < 256

  test "ilog32 pins":
    check ilog32(0) == 0
    check ilog32(-5) == 0
    check ilog32(1) == 1
    check ilog32(2) == 2
    check ilog32(3) == 2
    check ilog32(256) == 9
    check ilog32(3473408) == 22

  test "codebook lookup honors bandwidth and length":
    var nb = cb1Q8(osbNb, 0, DLpcNbMb)
    check nb[0] == 12
    check nb[9] == 228
    check nb[DLpcNbMb] == 0
    var wb = cb1Q8(osbWb, 31, DLpcWb)
    check wb[0] == 15
    check wb[15] == 237
    var mb = cb1Q8(osbMb, 5, DLpcNbMb)
    check mb[0] == 13 # MB shares the NB table.
    for bad in [32'u8, 200]:
      try:
        discard cb1Q8(osbNb, bad, DLpcNbMb)
        check false
      except AudioError as e:
        check e.kind == ekDecode
    try:
      discard cb1Q8(osbWb, 0, DLpcNbMb) # WB needs 16.
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "ihmw weights satisfy the spec range, extrema pinned":
    var lo = high(int32); var hi = low(int32)
    for i1 in 0'u8 .. 31'u8:
      for bw in [osbNb, osbWb]:
        let dLpc = if bw == osbWb: DLpcWb else: DLpcNbMb
        let w = ihmwWeightsQ9(cb1Q8(bw, i1, dLpc), dLpc)
        for k in 0 ..< dLpc:
          check w[k] >= 1819 and w[k] <= 5227
          lo = min(lo, w[k]); hi = max(hi, w[k])
    check (lo, hi) == (1838'i32, 5227'i32)

  test "zero residual reproduces the scaled codebook":
    for i1 in [0'u8, 7, 30]:
      for bw in [osbNb, osbWb]:
        let dLpc = if bw == osbWb: DLpcWb else: DLpcNbMb
        var res: array[DLpcMax, int32]
        let r = reconstructNlsf(bw, i1, res)
        check r.len == dLpc
        let cb = cb1Q8(bw, i1, dLpc)
        for k in 0 ..< dLpc:
          check r.nlsfQ15[k] == (cb[k].int32 shl 7).int16
        check r.nlsfQ15[0] == (cb[0].int32 shl 7).int16

  test "residual extremes clamp to the rails":
    var hi: array[DLpcMax, int32]
    var lo: array[DLpcMax, int32]
    for k in 0 ..< DLpcMax:
      hi[k] = high(int32) shr 14
      lo[k] = low(int32) shr 14
    let rHi = reconstructNlsf(osbWb, 3, hi)
    let rLo = reconstructNlsf(osbNb, 3, lo)
    for k in 0 ..< DLpcWb: check rHi.nlsfQ15[k] == 32767
    for k in 0 ..< DLpcNbMb: check rLo.nlsfQ15[k] == 0

  test "end to end stage-2 plus reconstruction":
    var buf = newSeq[uint8](96)
    for i in 0 ..< 96: buf[i] = (i * 17 + 3).uint8
    var d = initOpusRangeDecoder(buf)
    let s = decodeLsfStage2(d, osbWb, 9)
    let r = reconstructNlsf(osbWb, 9, s.resQ10)
    check r.len == DLpcWb
    var prev = -1'i32
    for k in 0 ..< DLpcWb:
      check r.wQ9[k] > 0
    discard prev
    # Deterministic on the same bytes.
    var d2 = initOpusRangeDecoder(buf)
    let s2 = decodeLsfStage2(d2, osbWb, 9)
    check reconstructNlsf(osbWb, 9, s2.resQ10) == r
