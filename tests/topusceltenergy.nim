import unittest

import audio/codecs/opus_celt_energy
import audio/codecs/opus_celt_laplace
import audio/codecs/opus_celt_layout
import audio/codecs/opus_range
import audio/errors

suite "opus celt coarse-energy tables (RFC 6716 4.3.2.1)":
  test "emeans transcribe and convert":
    check EMeansQ4[0] == 103
    check EMeansQ4[7] == 70
    check EMeansQ4[20] == 60
    check EMeansQ4[21] == 60 # padding row
    check eMean(0) == 103.0 / 16.0
    check eMean(20) == 60.0 / 16.0
    for b in [-1, 21, 99]:
      try:
        discard eMean(b)
        check false
      except AudioError as e:
        check e.kind == ekDecode

  test "prediction coefficients pin":
    check IntraPredAlphaQ15 == 0
    check IntraPredBetaQ15 == 4915
    check InterPredAlphaQ15 == [29440'u16, 26112, 21248, 16384]
    check InterPredBetaQ15 == [30147'u16, 22282, 12124, 6554]
    for lm in 0 .. 3:
      let intra = energyPredCoef(lm, epmIntra)
      check intra.alphaQ15 == 0
      check intra.betaQ15 == 4915
      let inter = energyPredCoef(lm, epmInter)
      check inter.alphaQ15 == InterPredAlphaQ15[lm]
      check inter.betaQ15 == InterPredBetaQ15[lm]
    check energyPredCoef(3, epmInter).alpha() == 0.5
    check energyModeFromIntra(true) == epmIntra
    check energyModeFromIntra(false) == epmInter
    for lm in [-1, 4, 99]:
      try:
        discard energyPredCoef(lm, epmInter)
        check false
      except AudioError as e:
        check e.kind == ekDecode

  test "e-prob model shape and spot cells":
    check EProbModel.len == 4
    check EProbModel[0].len == 2
    check EProbModel[0][0].len == 42
    check eProbPair(0, epmInter, 0) == EProbPair(prob: 72, decay: 127)
    check eProbPair(0, epmIntra, 0) == EProbPair(prob: 24, decay: 179)
    check eProbPair(3, epmInter, 20) == EProbPair(prob: 139, decay: 15)
    check eProbPair(3, epmIntra, 20) == EProbPair(prob: 77, decay: 40)
    check eProbPair(2, epmInter, 10) == EProbPair(prob: 136, decay: 19)
    for (lm, band) in [(-1, 0), (4, 0), (0, -1), (0, 21), (3, 99)]:
      try:
        discard eProbPair(lm, epmInter, band)
        check false
      except AudioError as e:
        check e.kind == ekDecode

  test "coarse state zeroes and resets":
    var s = newCoarseEnergyState()
    for v in s.history: check v == 0.0
    s.history[0] = 1.5
    s.history[20] = -2.5
    resetCoarseEnergy(s)
    for v in s.history: check v == 0.0

suite "opus celt laplace symbols (RFC 6716 4.3.2.1)":
  test "constants and scaling pins":
    check LaplaceLogMinp == 0
    check LaplaceMinp == 1
    check LaplaceNmin == 16
    check LaplaceTotal == 32768
    check LaplaceDecayUnit == 16384
    check probToFs(72) == 9216
    check decayByteToQ14(127) == 8128

  test "first-frequency worked example":
    # ft = 32768 - 32 - 9216 = 23520; 23520 * 8256 >> 15 = 5925.
    check laplaceGetFreq1(probToFs(72), decayByteToQ14(127)) == 5925

  test "zero draw gives zero symbol":
    var d = initOpusRangeDecoder([0x00'u8, 0x00, 0x00, 0x00, 0x00, 0x00])
    check ecLaplaceDecode(d, probToFs(72),
      decayByteToQ14(127)) == 0
    check not d.hasError()

  test "body and tail branches run clean":
    for b in [0xFF'u8, 0x80, 0x40, 0x01]:
      var d = initOpusRangeDecoder([b, b, b, b, b, b, b, b])
      discard ecLaplaceDecode(d, probToFs(1), decayByteToQ14(8))
      check not d.hasError()

suite "opus celt coarse decode (RFC 6716 4.3.2.1)":
  test "intra ignores history":
    let buf = [0x9A'u8, 0x3C, 0x71, 0x55, 0xE2, 0x08, 0xBD, 0x40]
    var fresh = newCoarseEnergyState()
    var d1 = initOpusRangeDecoder(buf)
    let f1 = fresh.decodeCoarseFrame(d1, cfs20, true, 0, CeltNumBands)
    var primed = newCoarseEnergyState()
    for i in 0 ..< CeltNumBands:
      primed.history[i] = i.float64 * 0.37 - 3.0
    var d2 = initOpusRangeDecoder(buf)
    let f2 = primed.decodeCoarseFrame(d2, cfs20, true, 0, CeltNumBands)
    check f1.residuals == f2.residuals
    for k in 0 ..< f1.reportedLog2.len:
      check abs(f1.reportedLog2[k] - f2.reportedLog2[k]) < 1e-12

  test "inter adds alpha times history":
    let buf = [0x12'u8, 0x9F, 0x44, 0xC8, 0x6B, 0x31, 0xAA, 0x05]
    var zeroed = newCoarseEnergyState()
    var d1 = initOpusRangeDecoder(buf)
    let fz = zeroed.decodeCoarseFrame(d1, cfs10, false, 0,
      CeltNumBands)
    var primed = newCoarseEnergyState()
    for h in primed.history.mitems: h = 2.0
    var d2 = initOpusRangeDecoder(buf)
    let fp = primed.decodeCoarseFrame(d2, cfs10, false, 0,
      CeltNumBands)
    check fz.residuals == fp.residuals
    let alpha = energyPredCoef(2, epmInter).alpha()
    for k in 0 ..< fz.reportedLog2.len:
      check abs(fp.reportedLog2[k] - fz.reportedLog2[k] -
        alpha * 2.0) < 1e-9

  test "hybrid range decodes high bands only":
    let buf = [0x55'u8, 0xAA, 0x33, 0xCC, 0x0F, 0xF0, 0x5A, 0xA5]
    var st = newCoarseEnergyState()
    for h in st.history.mitems: h = -1.0
    var d = initOpusRangeDecoder(buf)
    let f = st.decodeCoarseFrame(d, cfs20, false, 17, 21)
    check f.residuals.len == 4
    check f.reportedLog2.len == 4
    for b in 0 ..< 17:
      check st.history[b] == -1.0

  test "empty input decodes deterministically, never defects":
    var s1 = newCoarseEnergyState()
    var d1 = initOpusRangeDecoder([])
    var s2 = newCoarseEnergyState()
    var d2 = initOpusRangeDecoder([])
    try:
      let f1 = s1.decodeCoarseFrame(d1, cfs20, false, 0,
        CeltNumBands)
      let f2 = s2.decodeCoarseFrame(d2, cfs20, false, 0,
        CeltNumBands)
      check f1.residuals == f2.residuals
      check f1.reportedLog2 == f2.reportedLog2
    except AudioError:
      discard
