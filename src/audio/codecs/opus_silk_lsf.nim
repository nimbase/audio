## Opus SILK normalized LSF stage-2 — RFC 6716 §4.2.7.5.2.
##
## After the §4.2.7.5.1 index `I1`, the decoder reads `d_LPC`
## residual indices `I2[k]` (10 for NB/MB, 16 for WB): one of 16
## PDFs per Table 15 (NB/MB, books a–h) or Table 16 (WB, books i–p),
## chosen per coefficient by Table 17/18 from `I1`. Raw symbols
## `0..=8` shift by −4; a saturated `±4` reads a Table 19 extension
## (`0..=6`, same sign) for `I2[k] ∈ [-10, 10]`. The
## backwards-prediction inverse then undoes the Table 20/21/22
## weighting into `res_Q10[]`, which §4.2.7.5.3 consumes.
## Only `AudioError` escapes.

import ./opus_types
import ./opus_range
import ./../errors

const
  DLpcNbMb* = 10 ## SILK LPC order for NB/MB.
  DLpcWb* = 16   ## SILK LPC order for WB.
  DLpcMax* = DLpcWb
  QstepNbMbQ16* = 11796'i32 ## Stage-2 residual step, NB/MB.
  QstepWbQ16* = 9830'i32    ## Stage-2 residual step, WB.

  Stage2ExtensionIcdf*: array[7, uint8] = [100'u8, 40, 16, 7, 3, 1, 0]
    ## Table 19 `{156, 60, 24, 9, 4, 2, 1}/256`.

  NbMbStage2IcdfA*: array[9, uint8] = [255'u8, 254, 253, 238, 14, 3, 2, 1, 0]
  NbMbStage2IcdfB*: array[9, uint8] = [255'u8, 254, 252, 218, 35, 3, 2, 1, 0]
  NbMbStage2IcdfC*: array[9, uint8] = [255'u8, 254, 250, 208, 59, 4, 2, 1, 0]
  NbMbStage2IcdfD*: array[9, uint8] = [255'u8, 254, 246, 194, 71, 10, 2, 1, 0]
  NbMbStage2IcdfE*: array[9, uint8] = [255'u8, 252, 236, 183, 82, 8, 2, 1, 0]
  NbMbStage2IcdfF*: array[9, uint8] = [255'u8, 252, 235, 180, 90, 17, 2, 1, 0]
  NbMbStage2IcdfG*: array[9, uint8] = [255'u8, 248, 224, 171, 97, 30, 4, 1, 0]
  NbMbStage2IcdfH*: array[9, uint8] = [255'u8, 254, 236, 173, 95, 37, 7, 1, 0]
    ## Table 15 books a–h.

  WbStage2IcdfI*: array[9, uint8] = [255'u8, 254, 253, 244, 12, 3, 2, 1, 0]
  WbStage2IcdfJ*: array[9, uint8] = [255'u8, 254, 252, 224, 38, 3, 2, 1, 0]
  WbStage2IcdfK*: array[9, uint8] = [255'u8, 254, 251, 209, 57, 4, 2, 1, 0]
  WbStage2IcdfL*: array[9, uint8] = [255'u8, 254, 244, 195, 69, 4, 2, 1, 0]
  WbStage2IcdfM*: array[9, uint8] = [255'u8, 251, 232, 184, 84, 7, 2, 1, 0]
  WbStage2IcdfN*: array[9, uint8] = [255'u8, 254, 240, 186, 86, 14, 2, 1, 0]
  WbStage2IcdfO*: array[9, uint8] = [255'u8, 254, 239, 178, 91, 30, 5, 1, 0]
  WbStage2IcdfP*: array[9, uint8] = [255'u8, 248, 227, 177, 100, 19, 2, 1, 0]
    ## Table 16 books i–p.

  NbMbStage2Select*: array[32, array[10, uint8]] = [
    [0'u8, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [1, 3, 1, 2, 2, 1, 2, 1, 1, 1],
    [2, 1, 1, 1, 1, 1, 1, 1, 1, 1],
    [1, 2, 2, 2, 2, 1, 2, 1, 1, 1],
    [2, 3, 3, 3, 3, 2, 2, 2, 2, 2],
    [0, 5, 3, 3, 2, 2, 2, 2, 1, 1],
    [0, 2, 2, 2, 2, 2, 2, 2, 2, 1],
    [2, 3, 6, 4, 4, 4, 5, 4, 5, 5],
    [2, 4, 5, 5, 4, 5, 4, 6, 4, 4],
    [2, 4, 4, 7, 4, 5, 4, 5, 5, 4],
    [4, 3, 3, 3, 2, 3, 2, 2, 2, 2],
    [1, 5, 5, 6, 4, 5, 4, 5, 5, 5],
    [2, 7, 4, 6, 5, 5, 5, 5, 5, 5],
    [2, 7, 5, 5, 5, 5, 5, 6, 5, 4],
    [3, 3, 5, 4, 4, 5, 4, 5, 4, 4],
    [2, 3, 3, 5, 5, 4, 4, 4, 4, 4],
    [2, 4, 4, 6, 4, 5, 4, 5, 5, 5],
    [2, 5, 4, 6, 5, 5, 5, 4, 5, 4],
    [2, 7, 4, 5, 4, 5, 4, 5, 5, 5],
    [2, 5, 4, 6, 7, 6, 5, 6, 5, 4],
    [3, 6, 7, 4, 6, 5, 5, 6, 4, 5],
    [2, 7, 6, 4, 4, 4, 5, 4, 5, 5],
    [4, 5, 5, 4, 6, 6, 5, 6, 5, 4],
    [2, 5, 5, 6, 5, 6, 4, 6, 4, 4],
    [4, 5, 5, 5, 3, 7, 4, 5, 5, 4],
    [2, 3, 4, 5, 5, 6, 4, 5, 5, 4],
    [2, 3, 2, 3, 3, 4, 2, 3, 3, 3],
    [1, 1, 2, 2, 2, 2, 2, 3, 2, 2],
    [4, 5, 5, 6, 6, 6, 5, 6, 4, 5],
    [3, 5, 5, 4, 4, 4, 4, 3, 3, 2],
    [2, 5, 3, 7, 5, 5, 4, 4, 5, 4],
    [4, 4, 5, 4, 5, 6, 5, 6, 5, 4]]
    ## Table 17 (letters a–h as 0–7; row 6 label typo fixed).

  WbStage2Select*: array[32, array[16, uint8]] = [
    [0'u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [2, 3, 3, 3, 3, 3, 2, 2, 2, 2, 2, 1, 1, 1, 0, 3],
    [2, 5, 5, 3, 7, 4, 4, 5, 2, 5, 4, 5, 5, 4, 3, 3],
    [0, 2, 1, 2, 2, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 1],
    [0, 6, 5, 4, 6, 4, 7, 5, 4, 4, 4, 5, 5, 4, 4, 3],
    [0, 3, 5, 5, 4, 3, 3, 5, 3, 3, 3, 3, 3, 3, 2, 4],
    [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [0, 2, 6, 3, 7, 2, 5, 3, 4, 5, 5, 4, 3, 3, 2, 3],
    [0, 6, 2, 6, 6, 4, 5, 4, 6, 5, 4, 4, 5, 3, 3, 3],
    [2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1],
    [2, 2, 3, 4, 5, 3, 3, 3, 3, 3, 3, 3, 2, 2, 1, 3],
    [2, 2, 3, 3, 4, 3, 3, 3, 3, 3, 3, 3, 3, 2, 1, 3],
    [3, 4, 4, 4, 6, 4, 4, 5, 3, 5, 4, 4, 5, 4, 3, 4],
    [0, 6, 4, 5, 4, 7, 5, 2, 6, 5, 7, 4, 4, 3, 5, 3],
    [0, 1, 0, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 1, 0],
    [1, 6, 5, 7, 5, 4, 5, 3, 4, 5, 4, 4, 4, 3, 3, 4],
    [1, 3, 3, 4, 4, 3, 3, 5, 2, 3, 3, 5, 5, 5, 3, 4],
    [2, 3, 3, 2, 2, 2, 3, 2, 1, 2, 1, 2, 1, 1, 1, 4],
    [0, 2, 3, 5, 3, 3, 2, 2, 2, 1, 1, 0, 0, 0, 0, 0],
    [3, 4, 3, 5, 3, 3, 2, 2, 1, 1, 1, 1, 1, 2, 2, 4],
    [2, 6, 3, 7, 7, 4, 5, 4, 5, 3, 5, 3, 3, 2, 3, 3],
    [2, 3, 5, 6, 6, 3, 5, 3, 4, 4, 3, 3, 3, 3, 2, 4],
    [1, 3, 3, 4, 4, 4, 4, 3, 5, 5, 5, 3, 1, 1, 1, 1],
    [2, 5, 3, 6, 6, 4, 7, 4, 4, 5, 3, 4, 4, 3, 3, 3],
    [0, 6, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [0, 6, 6, 3, 5, 2, 5, 5, 3, 4, 4, 7, 7, 4, 4, 4],
    [3, 3, 7, 3, 5, 4, 3, 3, 3, 2, 2, 3, 3, 3, 2, 3],
    [0, 0, 1, 0, 0, 0, 2, 1, 2, 1, 1, 2, 2, 2, 1, 1],
    [0, 3, 2, 5, 3, 3, 2, 3, 2, 1, 0, 0, 1, 0, 0, 1],
    [3, 5, 5, 4, 7, 5, 3, 3, 2, 3, 2, 2, 1, 0, 1, 0],
    [2, 3, 5, 3, 4, 3, 3, 3, 2, 1, 2, 6, 4, 0, 0, 0]]
    ## Table 18 (letters i–p as 0–7).

  NbMbPredWeightA*: array[9, uint8] = [179'u8, 138, 140, 148, 151, 149, 153, 151, 163]
  NbMbPredWeightB*: array[9, uint8] = [116'u8, 67, 82, 59, 92, 72, 100, 89, 92]
  WbPredWeightC*: array[15, uint8] = [175'u8, 148, 160, 176, 178, 173, 174, 164,
    177, 174, 196, 182, 198, 192, 182]
  WbPredWeightD*: array[15, uint8] = [68'u8, 62, 66, 60, 72, 117, 85, 90,
    118, 136, 151, 142, 160, 142, 155]
    ## Table 20 lists A–D (Q8).

  NbMbPredWeightSelect*: array[32, array[9, uint8]] = [
    [0'u8, 1, 0, 0, 0, 0, 0, 0, 0],
    [1, 0, 0, 0, 0, 0, 0, 0, 0],
    [0, 0, 0, 0, 0, 0, 0, 0, 0],
    [1, 1, 1, 0, 0, 0, 0, 1, 0],
    [0, 1, 0, 0, 0, 0, 0, 0, 0],
    [0, 1, 0, 0, 0, 0, 0, 0, 0],
    [1, 0, 1, 1, 0, 0, 0, 1, 0],
    [0, 1, 1, 0, 0, 1, 1, 0, 0],
    [0, 0, 1, 1, 0, 1, 0, 1, 1],
    [0, 0, 1, 1, 0, 0, 1, 1, 1],
    [0, 0, 0, 0, 0, 0, 0, 0, 0],
    [0, 1, 0, 1, 1, 1, 1, 1, 0],
    [0, 1, 0, 1, 1, 1, 1, 1, 0],
    [0, 1, 1, 1, 1, 1, 1, 1, 0],
    [1, 0, 1, 1, 0, 1, 1, 1, 1],
    [0, 1, 1, 1, 1, 1, 0, 1, 0],
    [0, 0, 1, 1, 0, 1, 0, 1, 0],
    [0, 0, 1, 1, 1, 0, 1, 1, 1],
    [0, 1, 1, 0, 0, 1, 1, 1, 0],
    [0, 0, 0, 1, 1, 1, 0, 1, 0],
    [0, 1, 1, 0, 0, 1, 0, 1, 0],
    [0, 1, 1, 0, 0, 0, 1, 1, 0],
    [0, 0, 0, 0, 0, 1, 1, 1, 1],
    [0, 0, 1, 1, 0, 0, 0, 1, 1],
    [0, 0, 0, 1, 0, 1, 1, 1, 1],
    [0, 1, 1, 1, 1, 1, 1, 1, 0],
    [0, 0, 0, 0, 0, 0, 0, 0, 0],
    [0, 0, 0, 0, 0, 0, 0, 0, 0],
    [0, 0, 1, 0, 1, 1, 0, 1, 0],
    [1, 0, 0, 1, 0, 0, 0, 0, 0],
    [0, 0, 0, 1, 1, 0, 1, 0, 1],
    [1, 0, 1, 1, 0, 1, 1, 1, 1]]
    ## Table 21 (0 = list A, 1 = list B).

  WbPredWeightSelect*: array[32, array[15, uint8]] = [
    [0'u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1],
    [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [0, 0, 1, 0, 0, 1, 1, 1, 0, 1, 1, 1, 1, 0, 0],
    [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0],
    [0, 1, 1, 0, 1, 0, 1, 1, 0, 1, 1, 1, 1, 1, 0],
    [0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0],
    [0, 1, 1, 0, 0, 0, 1, 0, 1, 1, 1, 0, 1, 0, 1],
    [0, 1, 0, 1, 1, 0, 1, 0, 1, 0, 1, 1, 1, 1, 1],
    [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1],
    [0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [0, 0, 1, 0, 1, 1, 1, 1, 1, 1, 1, 0, 1, 0, 0],
    [0, 0, 1, 0, 0, 1, 0, 1, 0, 1, 0, 0, 1, 0, 0],
    [0, 0, 0, 0, 1, 1, 0, 1, 0, 1, 1, 1, 1, 0, 0],
    [0, 1, 0, 0, 0, 1, 1, 0, 1, 1, 1, 0, 1, 1, 1],
    [0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0],
    [0, 1, 1, 0, 1, 0, 1, 1, 1, 1, 1, 0, 1, 0, 0],
    [0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 1, 1, 1, 0, 0],
    [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1],
    [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0],
    [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [0, 1, 0, 1, 0, 1, 1, 0, 1, 0, 1, 0, 1, 1, 0],
    [0, 0, 1, 1, 1, 1, 0, 1, 1, 0, 0, 1, 1, 0, 0],
    [0, 1, 1, 0, 1, 0, 1, 0, 1, 0, 0, 0, 0, 1, 0],
    [0, 0, 0, 1, 1, 0, 1, 0, 1, 1, 1, 1, 1, 1, 1],
    [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1],
    [0, 1, 1, 0, 0, 0, 1, 1, 0, 0, 1, 1, 1, 1, 1],
    [0, 0, 0, 0, 0, 1, 0, 1, 1, 1, 1, 0, 1, 1, 1],
    [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1],
    [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1],
    [1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0],
    [0, 0, 1, 0, 0, 1, 1, 1, 0, 0, 1, 0, 0, 1, 0]]
    ## Table 22 (0 = list C, 1 = list D).

type
  LsfStage2* = object
    ## Decoded §4.2.7.5.2 result: signed indices plus residual.
    len*: int ## `d_LPC` (10 NB/MB, 16 WB).
    i2*: array[DLpcMax, int8]
    resQ10*: array[DLpcMax, int32]

proc stage2IcdfNbMb*(letter: uint8): array[9, uint8] {.inline.} =
  ## Table 15 book selector (letters a–h as 0–7; fallback a).
  case letter
  of 0: NbMbStage2IcdfA
  of 1: NbMbStage2IcdfB
  of 2: NbMbStage2IcdfC
  of 3: NbMbStage2IcdfD
  of 4: NbMbStage2IcdfE
  of 5: NbMbStage2IcdfF
  of 6: NbMbStage2IcdfG
  else: NbMbStage2IcdfH

proc stage2IcdfWb*(letter: uint8): array[9, uint8] {.inline.} =
  ## Table 16 book selector (letters i–p as 0–7; fallback p).
  case letter
  of 0: WbStage2IcdfI
  of 1: WbStage2IcdfJ
  of 2: WbStage2IcdfK
  of 3: WbStage2IcdfL
  of 4: WbStage2IcdfM
  of 5: WbStage2IcdfN
  of 6: WbStage2IcdfO
  else: WbStage2IcdfP

proc predWeightQ8*(bw: OpusSilkBandwidth; i1: uint8; k: int): int32 =
  ## Table 20 Q8 weight for coefficient `k`, via Table 21/22.
  ## (Distinct from the Table 17/18 stage-2 codebook selector.)
  if bw == osbWb:
    let row = WbPredWeightSelect[i1.int]
    if k < 0 or k >= DLpcWb - 1:
      raise decodeError("opus: pred weight index out of range")
    (if row[k] == 0: WbPredWeightC[k] else: WbPredWeightD[k]).int32
  else:
    let row = NbMbPredWeightSelect[i1.int]
    if k < 0 or k >= DLpcNbMb - 1:
      raise decodeError("opus: pred weight index out of range")
    (if row[k] == 0: NbMbPredWeightA[k] else: NbMbPredWeightB[k]).int32

proc decodeStage2Index(d: var OpusRangeDecoder;
    icdf: array[9, uint8]): int8 =
  ## One `I2[k]`: base symbol − 4, Table 19 extension on saturation.
  var idx = d.decIcdf(icdf, 8).int32 - 4
  if idx == 4 or idx == -4:
    let ext = d.decIcdf(Stage2ExtensionIcdf, 8).int32
    if idx > 0: idx += ext
    else: idx -= ext
  if idx < -10 or idx > 10:
    raise decodeError("opus: stage-2 index out of range")
  idx.int8

proc computeResQ10*(i2: array[DLpcMax, int8]; dLpc: int;
    qstep: int32; bw: OpusSilkBandwidth;
    i1: uint8): array[DLpcMax, int32] =
  ## Backwards-prediction inverse (§4.2.7.5.2), `k = d_LPC-1 .. 0`.
  ## Pure: shared by decode now and any future encoder.
  for k in countdown(dLpc - 1, 0):
    let v = i2[k].int32
    let sign: int32 = if v < 0: -1 elif v > 0: 1 else: 0
    let q = (((v shl 10) - sign * 102) * qstep) shr 16
    let pred =
      if k + 1 < dLpc: (result[k + 1] * predWeightQ8(bw, i1, k)) shr 8
      else: 0'i32
    result[k] = pred + q

proc decodeLsfStage2*(d: var OpusRangeDecoder; bw: OpusSilkBandwidth;
    i1: uint8): LsfStage2 =
  ## Full §4.2.7.5.2 decode for one SILK frame.
  if i1 >= 32:
    raise decodeError("opus: stage-1 index out of range")
  let dLpc = if bw == osbWb: DLpcWb else: DLpcNbMb
  let qstep = if bw == osbWb: QstepWbQ16 else: QstepNbMbQ16
  var i2: array[DLpcMax, int8]
  for k in 0 ..< dLpc:
    let letter =
      if bw == osbWb: WbStage2Select[i1.int][k]
      else: NbMbStage2Select[i1.int][k]
    let icdf =
      if bw == osbWb: stage2IcdfWb(letter)
      else: stage2IcdfNbMb(letter)
    i2[k] = decodeStage2Index(d, icdf)
  if d.hasError():
    raise decodeError("opus: corrupt LSF stage-2")
  LsfStage2(len: dLpc, i2: i2,
    resQ10: computeResQ10(i2, dLpc, qstep, bw, i1))
