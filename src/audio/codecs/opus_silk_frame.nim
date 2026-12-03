## Opus SILK frame header body — RFC 6716 §4.2.7.1 through §4.2.7.5.1.
##
## The fixed side-information prefix of every regular/LBRR SILK frame,
## read in Table-5 order: stereo prediction weights (§4.2.7.1, mid
## channel of stereo only), mid-only flag (§4.2.7.2, when the side
## channel is not otherwise required), frame-type symbol (§4.2.7.3,
## joint signal + quantization-offset type per Table 10), then —
## after the §4.2.7.4 subframe gains, which land in a later step —
## the normalized LSF stage-1 index `I1` (§4.2.7.5.1, Table 14
## selected by bandwidth × signal type).
##
## The entry points mirror that split: `decodePreGains` reads
## everything before the gains, `decodeLsfStage1` everything after;
## `decodeSilkFrameHeader` fuses both for header-only use. Tables 6,
## 8, 9, 14 are transcribed verbatim; only `AudioError` escapes.

import std/options
import ./opus_types
import ./opus_range
import ./../errors

type
  SilkSignalType* = enum
    ## §4.2.7.3 signal type (Table 10 rows).
    stInactive
    stUnvoiced
    stVoiced

  SilkQoffType* = enum
    ## §4.2.7.3 quantization-offset type (Table 10 parity).
    qoLow
    qoHigh

  SilkFrameKind* = enum
    ## Regular vs LBRR frame + VAD state; drives the Table 9 PDF.
    fkRegularInactive ## VAD unset; frame type decodes to 0..1.
    fkRegularActive   ## VAD set; frame type decodes to 2..5.
    fkLbrr            ## LBRR frame; active PDF, type 2..5.

  SilkFrameConfig* = object
    ## Tells the decoder which §4.2.7.1/7.2 symbols are present.
    stereo*: bool          ## TOC stereo bit.
    stereoMidChannel*: bool ## This frame is the mid channel.
    hasMidOnlyFlag*: bool   ## Side not otherwise required (mid only).
    kind*: SilkFrameKind

  StereoWeights* = object
    ## §4.2.7.1 prediction-weight pair, Q13.
    w0Q13*: int32
    w1Q13*: int32

  StereoWeightSymbols* = object
    ## Raw §4.2.7.1 quintuple `(n, i0, i1, i2, i3)`.
    n*: uint8   ## Joint index, 0..24.
    i0*: uint8  ## Stage-2 index, 0..2.
    i1*: uint8  ## Stage-3 index, 0..4.
    i2*: uint8  ## Stage-2 index, 0..2.
    i3*: uint8  ## Stage-3 index, 0..4.

  SilkFrameHeader* = object
    ## Decoded §4.2.7.1–§4.2.7.5.1 prefix.
    stereoPred*: Option[StereoWeights]
    midOnlyFlag*: Option[bool]
    frameType*: uint8
    signalType*: SilkSignalType
    qoffType*: SilkQoffType
    lsfStage1*: uint8

const
  StereoStage1Icdf*: array[25, uint8] = [
    249'u8, 247, 246, 245, 244, 234, 210, 202, 201, 200, 197, 174,
    82, 59, 56, 55, 54, 46, 22, 12, 11, 10, 9, 7, 0]
    ## Table 6 stage-1 PDF
    ## `{7,2,1,1,1,10,24,8,1,1,3,23,92,23,3,1,1,8,24,10,1,1,1,2,7}/256`
    ## as `256 - cum(fh)` + terminator.

  StereoStage2Icdf*: array[3, uint8] = [171'u8, 85, 0]
    ## Table 6 stage-2 PDF `{85, 86, 85}/256`.

  StereoStage3Icdf*: array[5, uint8] = [205'u8, 154, 102, 51, 0]
    ## Table 6 stage-3 PDF `{51, 51, 52, 51, 51}/256`.

  StereoWeightQ13*: array[16, int32] = [
    -13732'i32, -10050, -8266, -7526, -6500, -5000, -2950, -820,
    820, 2950, 5000, 6500, 7526, 8266, 10050, 13732]
    ## Table 7 weight table; the 16th entry keeps `w[wi+1]` defined.

  MidOnlyIcdf*: array[2, uint8] = [64'u8, 0]
    ## Table 8 `{192, 64}/256`.

  FrameTypeInactiveIcdf*: array[2, uint8] = [230'u8, 0]
    ## Table 9 inactive PDF `{26, 230, 0, 0, 0, 0}/256`.

  FrameTypeActiveIcdf*: array[4, uint8] = [232'u8, 158, 10, 0]
    ## Table 9 active PDF over its support `{2,3,4,5}` (leading
    ## zero-mass cells dropped per §4.1.3.3); caller adds 2.

  LsfStage1PdfNbMbInactive*: array[32, uint8] = [
    44'u8, 34, 30, 19, 21, 12, 11, 3, 3, 2, 16, 2, 2, 1, 5, 2,
    1, 3, 3, 1, 1, 2, 2, 2, 3, 1, 9, 9, 2, 7, 2, 1]
  LsfStage1PdfNbMbVoiced*: array[32, uint8] = [
    1'u8, 10, 1, 8, 3, 8, 8, 14, 13, 14, 1, 14, 12, 13, 11, 11,
    12, 11, 10, 10, 11, 8, 9, 8, 7, 8, 1, 1, 6, 1, 6, 5]
  LsfStage1PdfWbInactive*: array[32, uint8] = [
    31'u8, 21, 3, 17, 1, 8, 17, 4, 1, 18, 16, 4, 2, 3, 1, 10,
    1, 3, 16, 11, 16, 2, 2, 3, 2, 11, 1, 4, 9, 8, 7, 3]
  LsfStage1PdfWbVoiced*: array[32, uint8] = [
    1'u8, 4, 16, 5, 18, 11, 5, 14, 15, 1, 3, 12, 13, 14, 14, 6,
    14, 12, 2, 6, 1, 12, 12, 11, 10, 3, 10, 5, 1, 1, 1, 3]
    ## Table 14 rows; NB/MB share rows, WB has its own.

func pdfToIcdf32(pdf: array[32, uint8]): array[33, uint8] =
  ## Converts a 32-cell PDF into the §4.1.3.3 iCDF + terminator.
  var acc = 0
  for k in 0 ..< 32:
    acc += pdf[k].int
    result[k] = (256 - acc).uint8

let
  LsfStage1IcdfNbMbInactive* = pdfToIcdf32(LsfStage1PdfNbMbInactive)
  LsfStage1IcdfNbMbVoiced* = pdfToIcdf32(LsfStage1PdfNbMbVoiced)
  LsfStage1IcdfWbInactive* = pdfToIcdf32(LsfStage1PdfWbInactive)
  LsfStage1IcdfWbVoiced* = pdfToIcdf32(LsfStage1PdfWbVoiced)

proc frameKindFor*(vadActive, isLbrr: bool): SilkFrameKind {.inline.} =
  ## Maps the §4.2.3 VAD flag / LBRR state to the Table 9 selector.
  if isLbrr: fkLbrr
  elif vadActive: fkRegularActive
  else: fkRegularInactive

proc frameTypeToSignalQoff*(frameType: uint8): tuple[
    sig: SilkSignalType, qoff: SilkQoffType] {.inline.} =
  ## Table 10: pairs `(0,1)/(2,3)/(4,5)` → signal; parity → offset.
  let sig =
    case frameType
    of 0, 1: stInactive
    of 2, 3: stUnvoiced
    else: stVoiced
  let qoff = if (frameType and 1) == 0: qoLow else: qoHigh
  (sig, qoff)

proc stereoWeightsOf*(s: StereoWeightSymbols): StereoWeights =
  ## Normative §4.2.7.1 reconstruction (shared by decode now and any
  ## future encoder). `shr` on `int32` is arithmetic, matching the
  ## reference shift on negative deltas.
  let n = s.n.int32
  let wi0 = min(s.i0.int32 + 3 * (n div 5), 14)
  let wi1 = min(s.i2.int32 + 3 * (n mod 5), 14)
  # w1 first: w0 subtracts it.
  let step1 = (((StereoWeightQ13[wi1 + 1] - StereoWeightQ13[wi1]) *
    6554'i32) shr 16) * (2 * s.i3.int32 + 1)
  let w1 = StereoWeightQ13[wi1] + step1
  let step0 = (((StereoWeightQ13[wi0 + 1] - StereoWeightQ13[wi0]) *
    6554'i32) shr 16) * (2 * s.i1.int32 + 1)
  StereoWeights(w0Q13: StereoWeightQ13[wi0] + step0 - w1, w1Q13: w1)

proc decodeStereoWeights(d: var OpusRangeDecoder): StereoWeights =
  let syms = StereoWeightSymbols(
    n: d.decIcdf(StereoStage1Icdf, 8).uint8,
    i0: d.decIcdf(StereoStage2Icdf, 8).uint8,
    i1: d.decIcdf(StereoStage3Icdf, 8).uint8,
    i2: d.decIcdf(StereoStage2Icdf, 8).uint8,
    i3: d.decIcdf(StereoStage3Icdf, 8).uint8)
  stereoWeightsOf(syms)

proc decodePreGains*(d: var OpusRangeDecoder;
    cfg: SilkFrameConfig): tuple[pred: Option[StereoWeights],
    midOnly: Option[bool], frameType: uint8, sig: SilkSignalType,
    qoff: SilkQoffType] =
  ## §4.2.7.1–§4.2.7.3: every header symbol before the subframe gains.
  var pred = none(StereoWeights)
  if cfg.stereo and cfg.stereoMidChannel:
    pred = some(decodeStereoWeights(d))
  var midOnly = none(bool)
  if cfg.hasMidOnlyFlag:
    midOnly = some(d.decIcdf(MidOnlyIcdf, 8) == 1)
  let ft =
    case cfg.kind
    of fkRegularInactive: d.decIcdf(FrameTypeInactiveIcdf, 8).uint8
    of fkRegularActive, fkLbrr:
      (d.decIcdf(FrameTypeActiveIcdf, 8) + 2).uint8
  if ft > 5:
    raise decodeError("opus: frame type out of range")
  let (sig, qoff) = frameTypeToSignalQoff(ft)
  (pred, midOnly, ft, sig, qoff)

proc decodeLsfStage1*(d: var OpusRangeDecoder; bw: OpusSilkBandwidth;
    sig: SilkSignalType): uint8 =
  ## §4.2.7.5.1 index `I1` (Table 14 by bandwidth × signal type).
  ## Read after the §4.2.7.4 gains in Table-5 order.
  let icdf: array[33, uint8] =
    case bw
    of osbNb, osbMb:
      if sig == stVoiced: LsfStage1IcdfNbMbVoiced
      else: LsfStage1IcdfNbMbInactive
    of osbWb:
      if sig == stVoiced: LsfStage1IcdfWbVoiced
      else: LsfStage1IcdfWbInactive
  let v = d.decIcdf(icdf, 8)
  if v >= 32:
    raise decodeError("opus: LSF stage-1 index out of range")
  v.uint8

proc decodeSilkFrameHeader*(d: var OpusRangeDecoder;
    cfg: SilkFrameConfig; bw: OpusSilkBandwidth): SilkFrameHeader =
  ## Header-only convenience: pre-gains + LSF stage-1 back to back
  ## (a full frame decode reads the §4.2.7.4 gains in between via the
  ## split entries above).
  let pre = decodePreGains(d, cfg)
  if d.hasError():
    raise decodeError("opus: corrupt SILK frame header")
  let i1 = decodeLsfStage1(d, bw, pre.sig)
  if d.hasError():
    raise decodeError("opus: corrupt SILK frame header")
  SilkFrameHeader(stereoPred: pre.pred, midOnlyFlag: pre.midOnly,
    frameType: pre.frameType, signalType: pre.sig,
    qoffType: pre.qoff, lsfStage1: i1)
