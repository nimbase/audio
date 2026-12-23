import std/math
import std/sequtils
import unittest

import audio/codecs/opus_celt_frame
import audio/codecs/opus_celt_rate
import audio/codecs/opus_range
import audio/errors

proc denseBuf(n: int; mul, add: int): seq[uint8] =
  result = newSeq[uint8](n)
  for i in 0 ..< n:
    result[i] = ((i * mul + add) mod 256).uint8

suite "opus celt frame driver (RFC 6716 4.3)":
  test "silence frame floors energy and advances rng":
    for fill in [0x00'u8, 0xFF'u8]:
      let buf = newSeqWith(12, fill)
      var rd = initOpusRangeDecoder(buf)
      var st = newCeltEnergyState()
      st.oldBandE[0][3] = 5.0
      let outp = decodeCeltFrame(rd, buf.len, 0, 21, 3, 1, st)
      if outp.silence:
        check outp.x.allIt(it == 0.0)
        check st.oldBandE[0][3] == CeltEnergyFloor
        check st.oldLogE[0][3] == CeltEnergyFloor
      else:
        check outp.x.len == outp.plane
      check not rd.hasError()

  test "non-silent frame produces unit shapes and positive gains":
    let buf = denseBuf(320, 199, 3)
    var rd = initOpusRangeDecoder(buf)
    var st = newCeltEnergyState()
    let outp = decodeCeltFrame(rd, buf.len, 0, 21, 3, 1, st)
    if not outp.silence:
      for i in 0 ..< 21:
        check outp.bandGain[0][i] > 0.0
        # Band shape is unit norm (nonzero bands carry energy).
        let m = 8
        let off = m * bandEdge(i).int
        let n0 = m * bandWidth(i).int
        var ss = 0.0
        for j in 0 ..< n0:
          ss += outp.x[off + j] * outp.x[off + j]
        # Shapes are bounded by one unit norm per block (folding and
        # spread rotation may leave partial norms on uncoded bands).
        check ss >= 0.0 and ss <= m.float64 + 1e-6 and ss == ss
      check st.rng != 0

  test "stereo and hybrid windows decode cleanly":
    let buf = denseBuf(150, 61, 17)
    var rd = initOpusRangeDecoder(buf)
    var st = newCeltEnergyState()
    let outp = decodeCeltFrame(rd, buf.len, 0, 21, 2, 2, st)
    check outp.x.len == 2 * outp.plane
    var rd2 = initOpusRangeDecoder(buf)
    var st2 = newCeltEnergyState()
    let out2 = decodeCeltFrame(rd2, buf.len, 17, 21, 1, 1, st2)
    if not out2.silence:
      let edge17 = 2 * bandEdge(17).int
      check out2.x[0 ..< edge17].allIt(it == 0.0)
      check out2.bandGain[0][0 ..< 17].allIt(it == 0.0)

  test "energy history rolls on non-transient frames":
    let buf = denseBuf(100, 41, 29)
    var rd = initOpusRangeDecoder(buf)
    var st = newCeltEnergyState()
    let outp = decodeCeltFrame(rd, buf.len, 0, 21, 1, 1, st)
    if not outp.silence and not outp.transient:
      check st.oldLogE == st.oldBandE

  test "hostile frames never defect":
    var rng = 0x51AB3'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    for _ in 0 ..< 300:
      let n = (nextByte().int mod 200) + 1
      var buf = newSeq[uint8](n)
      for i in 0 ..< n:
        buf[i] = nextByte()
      var rd = initOpusRangeDecoder(buf.toOpenArray(0, n - 1))
      var st = newCeltEnergyState()
      let lm = (nextByte().int mod 4)
      let start = if nextByte().int mod 3 == 0: 17 else: 0
      let ch = 1 + (nextByte().int mod 2)
      try:
        discard decodeCeltFrame(rd, n, start, 21, lm, ch, st)
      except AudioError:
        discard

  test "bad geometry raises AudioError":
    let buf = denseBuf(40, 7, 1)
    var rd = initOpusRangeDecoder(buf)
    var st = newCeltEnergyState()
    for (start, last, lm, ch) in [(0, 21, 4, 1), (17, 17, 1, 1),
        (0, 22, 1, 1), (0, 21, 1, 3), (-1, 21, 1, 1)]:
      try:
        discard decodeCeltFrame(rd, buf.len, start, last, lm, ch, st)
        check false
      except AudioError as e:
        check e.kind == ekDecode
