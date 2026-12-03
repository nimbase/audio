## Opus CELT coarse-energy baseline — RFC 6716 §4.3.2.1 tables.
##
## Per-band log-energy means (`E_MEANS_Q4`, Q4), the inter/intra
## prediction coefficients (`alpha`/`beta` in Q15), the 336-byte
## `e_prob_model` Laplace table (4 LM × 2 modes × 21 bands ×
## `{prob, decay}` Q8), and the cross-frame `CoarseEnergyState`
## history (`E[b][l-1]`, zeroed at reset / mode transition). The
## range-coded Laplace loop itself lands in a later step; this module
## is pure tables + state. Only `AudioError` escapes.

import ./opus_celt_layout
import ./opus_celt_laplace
import ./opus_range
import ./../errors

const
  EMeansQ4*: array[25, int8] = [
    103'i8, 100, 92, 85, 81, 77, 72, 70, 78, 75, 73, 71, 78, 74,
    69, 72, 70, 74, 76, 71, 60, 60, 60, 60, 60]
    ## §4.3.2.1 per-band mean, Q4 (only the first 21 index real bands).

  Q15One* = 32768'u32
  IntraPredAlphaQ15*: uint16 = 0
  IntraPredBetaQ15*: uint16 = 4915
  InterPredAlphaQ15*: array[4, uint16] = [29440'u16, 26112, 21248, 16384]
  InterPredBetaQ15*: array[4, uint16] = [30147'u16, 22282, 12124, 6554]
    ## §4.3.2.1 prediction coefficients (Appendix A values).

  EProbModel*: array[4, array[2, array[42, uint8]]] = [
    [[72'u8, 127, 65, 129, 66, 128, 65, 128, 64, 128, 62, 128,
       64, 128, 64, 128, 92, 78, 92, 79, 92, 78, 90, 79, 116, 41,
       115, 40, 114, 40, 132, 26, 132, 26, 145, 17, 161, 12,
       176, 10, 177, 11],
      [24, 179, 48, 138, 54, 135, 54, 132, 53, 134, 56, 133,
       55, 132, 55, 132, 61, 114, 70, 96, 74, 88, 75, 88, 87,
       74, 89, 66, 91, 67, 100, 59, 108, 50, 120, 40, 122, 37,
       97, 43, 78, 50]],
    [[83'u8, 78, 84, 81, 88, 75, 86, 74, 87, 71, 90, 73, 93,
       74, 93, 74, 109, 40, 114, 36, 117, 34, 117, 34, 143, 17,
       145, 18, 146, 19, 162, 12, 165, 10, 178, 7, 189, 6,
       190, 8, 177, 9],
      [23, 178, 54, 115, 63, 102, 66, 98, 69, 99, 74, 89, 71,
       91, 73, 91, 78, 89, 86, 80, 92, 66, 93, 64, 102, 59,
       103, 60, 104, 60, 117, 52, 123, 44, 138, 35, 133, 31,
       97, 38, 77, 45]],
    [[61'u8, 90, 93, 60, 105, 42, 107, 41, 110, 45, 116, 38,
       113, 38, 112, 38, 124, 26, 132, 27, 136, 19, 140, 20,
       155, 14, 159, 16, 158, 18, 170, 13, 177, 10, 187, 8,
       192, 6, 175, 9, 159, 10],
      [21, 178, 59, 110, 71, 86, 75, 85, 84, 83, 91, 66, 88,
       73, 87, 72, 92, 75, 98, 72, 105, 58, 107, 54, 115, 52,
       114, 55, 112, 56, 129, 51, 132, 40, 150, 33, 140, 29,
       98, 35, 77, 42]],
    [[42'u8, 121, 96, 66, 108, 43, 111, 40, 117, 44, 123, 32,
       120, 36, 119, 33, 127, 33, 134, 34, 139, 21, 147, 23,
       152, 20, 158, 25, 154, 26, 166, 21, 173, 16, 184, 13,
       184, 10, 150, 13, 139, 15],
      [22, 178, 63, 114, 74, 82, 84, 83, 92, 82, 103, 62, 96,
       72, 96, 67, 101, 73, 107, 72, 113, 55, 118, 52, 125,
       52, 118, 52, 117, 55, 135, 49, 137, 39, 157, 32, 145,
       29, 97, 33, 77, 40]]]
    ## `e_prob_model[LM][mode][band*2 + {prob, decay}]`
    ## (inter = 0, intra = 1).

type
  EnergyPredictionMode* = enum
    ## §4.3.2.1 inter vs intra predictor selector.
    epmInter
    epmIntra

  EnergyPredCoef* = object
    ## One `(LM, mode)` Q15 coefficient pair.
    alphaQ15*: uint16
    betaQ15*: uint16

  EProbPair* = object
    ## One Laplace `(prob, decay)` Q8 pair.
    prob*: uint8
    decay*: uint8

  CoarseEnergyState* = object
    ## Cross-frame `E[b][l-1]` history (mean-removed).
    history*: array[CeltNumBands, float64]

  CoarseEnergyFrame* = object
    ## One frame's reconstructed coarse energy: per-band reported
    ## log2 energy (mean baseline added) plus raw residuals.
    reportedLog2*: seq[float64]
    residuals*: seq[int32]

proc eMean*(band: int): float64 =
  ## §4.3.2.1 `eMeans[b]` baseline in the log2 domain.
  if band < 0 or band >= CeltNumBands:
    raise decodeError("opus: CELT band out of range")
  EMeansQ4[band].float64 / 16.0

proc energyModeFromIntra*(intra: bool): EnergyPredictionMode {.inline.} =
  if intra: epmIntra else: epmInter

proc energyPredCoef*(lm: int;
    mode: EnergyPredictionMode): EnergyPredCoef =
  ## `(alpha, beta)` for (`lm`, `mode`); intra is LM-independent.
  if lm < 0 or lm > 3:
    raise decodeError("opus: CELT LM out of range")
  case mode
  of epmInter:
    EnergyPredCoef(alphaQ15: InterPredAlphaQ15[lm],
      betaQ15: InterPredBetaQ15[lm])
  of epmIntra:
    EnergyPredCoef(alphaQ15: IntraPredAlphaQ15,
      betaQ15: IntraPredBetaQ15)

proc alpha*(c: EnergyPredCoef): float64 {.inline.} =
  c.alphaQ15.float64 / Q15One.float64

proc beta*(c: EnergyPredCoef): float64 {.inline.} =
  c.betaQ15.float64 / Q15One.float64

proc eProbPair*(lm: int; mode: EnergyPredictionMode;
    band: int): EProbPair =
  ## Laplace `(prob, decay)` for (`lm`, `mode`, `band`).
  if lm < 0 or lm > 3:
    raise decodeError("opus: CELT LM out of range")
  if band < 0 or band >= CeltNumBands:
    raise decodeError("opus: CELT band out of range")
  let row = EProbModel[lm][mode.ord]
  EProbPair(prob: row[band * 2], decay: row[band * 2 + 1])

proc newCoarseEnergyState*(): CoarseEnergyState {.inline.} =
  ## Fresh zeroed history (reset / mode-transition state).
  CoarseEnergyState(history: default(array[CeltNumBands, float64]))

proc resetCoarseEnergy*(s: var CoarseEnergyState) {.inline.} =
  s.history = default(array[CeltNumBands, float64])

proc decodeCoarseFrame*(s: var CoarseEnergyState;
    d: var OpusRangeDecoder; size: CeltFrameSize; intra: bool;
    first, last: int): CoarseEnergyFrame =
  ## Decodes one frame's coarse energy over coded bands
  ## `first..<last` (ascending; Hybrid starts at 17), advancing the
  ## history. `predFreq` opens at zero and carries
  ## `(1 - beta) * R[b]` across bands.
  let lm = size.ord
  let mode = energyModeFromIntra(intra)
  let coef = energyPredCoef(lm, mode)
  let alpha = coef.alpha()
  let beta = coef.beta()
  let s0 = max(first, 0)
  let s1 = min(last, CeltNumBands)
  if s0 > s1:
    raise decodeError("opus: CELT band range inverted")
  var reported: seq[float64] = @[]
  var resids: seq[int32] = @[]
  var predFreq = 0.0
  for band in s0 ..< s1:
    let pair = eProbPair(lm, mode, band)
    let q = ecLaplaceDecode(d, probToFs(pair.prob),
      decayByteToQ14(pair.decay))
    let r = q.float64
    let recon = alpha * s.history[band] + (predFreq + r)
    reported.add(recon + eMean(band))
    resids.add(q)
    s.history[band] = recon
    predFreq += (1.0 - beta) * r
  if d.hasError():
    raise decodeError("opus: corrupt CELT coarse energy")
  CoarseEnergyFrame(reportedLog2: reported, residuals: resids)
