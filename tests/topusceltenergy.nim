import unittest

import audio/codecs/opus_celt_energy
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
