## Opus SILK LTP parameters — RFC 6716 §4.2.7.6.
##
## Voiced frames carry the pitch-filter parameters: the §4.2.7.6.1
## primary lag (absolute Table 29 high + Table 30 low, or Table 31
## delta against the previous lag with a zero-delta absolute
## fallback), the Table 32 contour VQ index refined per subframe
## through Tables 33–36 and clamped to the bandwidth's
## `[lag_min, lag_max]`, the §4.2.7.6.2 periodicity index + per
## subframe Table 38 indices into the Table 39–41 5-tap Q7
## codebooks, and the optional §4.2.7.6.3 Q14 scale (default 15565).
## Non-voiced frames consume no bits. All table lengths match their
## iCDF lengths, so decoded indices index safely by construction;
## only `AudioError` escapes.

import ./opus_types
import ./opus_range
import ./../errors

const
  LtpMaxSubframes* = 4
  LtpFilterTaps* = 5
  LtpScalingDefaultQ14* = 15565'u16
  LtpScalingValuesQ14*: array[3, uint16] = [15565'u16, 12288, 8192]

  LagHighIcdf*: array[32, uint8] = [
    253'u8, 250, 244, 233, 212, 182, 150, 131, 120, 110, 98, 85,
    72, 60, 49, 40, 32, 25, 19, 15, 13, 11, 9, 8, 7, 6, 5, 4,
    3, 2, 1, 0]
    ## Table 29.

  LagLowIcdfNb*: array[4, uint8] = [192'u8, 128, 64, 0]
  LagLowIcdfMb*: array[6, uint8] = [213'u8, 171, 128, 85, 43, 0]
  LagLowIcdfWb*: array[8, uint8] = [224'u8, 192, 160, 128, 96, 64, 32, 0]
    ## Table 30 low-part PDFs.

  LagDeltaIcdf*: array[21, uint8] = [
    210'u8, 208, 206, 203, 199, 193, 183, 168, 142, 104, 74, 52,
    37, 27, 20, 14, 10, 6, 4, 2, 0]
    ## Table 31.

  ContourIcdfNb10ms*: array[3, uint8] = [113'u8, 63, 0]
  ContourIcdfNb20ms*: array[11, uint8] = [188'u8, 176, 155, 138, 119,
    97, 67, 43, 26, 10, 0]
  ContourIcdfMbWb10ms*: array[12, uint8] = [165'u8, 119, 80, 61, 47,
    35, 27, 20, 14, 9, 4, 0]
  ContourIcdfMbWb20ms*: array[34, uint8] = [
    223'u8, 201, 183, 167, 152, 138, 124, 111, 98, 88, 79, 70,
    62, 56, 50, 44, 39, 35, 31, 27, 24, 21, 18, 16, 14, 12,
    10, 8, 6, 4, 3, 2, 1, 0]
    ## Table 32.

  ContourNb10ms*: array[3, array[2, int8]] = [[0'i8, 0], [1, 0], [0, 1]]
  ContourNb20ms*: array[11, array[4, int8]] = [
    [0'i8, 0, 0, 0], [2, 1, 0, -1], [-1, 0, 1, 2], [-1, 0, 0, 1],
    [-1, 0, 0, 0], [0, 0, 0, 1], [0, 0, 1, 1], [1, 1, 0, 0],
    [1, 0, 0, 0], [0, 0, 0, -1], [1, 0, 0, -1]]
  ContourMbWb10ms*: array[12, array[2, int8]] = [
    [0'i8, 0], [0, 1], [1, 0], [-1, 1], [1, -1], [-1, 2],
    [2, -1], [-2, 2], [2, -2], [-2, 3], [3, -2], [-3, 3]]
  ContourMbWb20ms*: array[34, array[4, int8]] = [
    [0'i8, 0, 0, 0], [0, 0, 1, 1], [1, 1, 0, 0], [-1, 0, 0, 0],
    [0, 0, 0, 1], [1, 0, 0, 0], [-1, 0, 0, 1], [0, 0, 0, -1],
    [-1, 0, 1, 2], [1, 0, 0, -1], [-2, -1, 1, 2], [2, 1, 0, -1],
    [-2, 0, 0, 2], [-2, 0, 1, 3], [2, 1, -1, -2], [-3, -1, 1, 3],
    [2, 0, 0, -2], [3, 1, 0, -2], [-3, -1, 2, 4], [-4, -1, 1, 4],
    [3, 1, -1, -3], [-4, -1, 2, 5], [4, 2, -1, -3], [4, 1, -1, -4],
    [-5, -1, 2, 6], [5, 2, -1, -4], [-6, -2, 2, 6], [-5, -2, 2, 5],
    [6, 2, -1, -5], [-7, -2, 3, 8], [6, 2, -2, -6], [5, 2, -2, -5],
    [8, 3, -2, -7], [-9, -3, 3, 9]]
    ## Tables 33–36.

  PeriodicityIcdf*: array[3, uint8] = [179'u8, 99, 0]
    ## Table 37.

  LtpFilterIcdfP0*: array[8, uint8] = [71'u8, 56, 43, 30, 21, 12, 6, 0]
  LtpFilterIcdfP1*: array[16, uint8] = [199'u8, 165, 144, 124, 109,
    96, 84, 71, 61, 51, 42, 32, 23, 15, 8, 0]
  LtpFilterIcdfP2*: array[32, uint8] = [
    241'u8, 225, 211, 199, 187, 175, 164, 153, 142, 132, 123,
    114, 105, 96, 88, 80, 72, 64, 57, 50, 44, 38, 33, 29, 24,
    20, 16, 12, 9, 5, 2, 0]
    ## Table 38.

  LtpTapsP0*: array[8, array[5, int8]] = [
    [4'i8, 6, 24, 7, 5], [0, 0, 2, 0, 0], [12, 28, 41, 13, -4],
    [-9, 15, 42, 25, 14], [1, -2, 62, 41, -9], [-10, 37, 65, -4, 3],
    [-6, 4, 66, 7, -8], [16, 14, 38, -3, 33]]
  LtpTapsP1*: array[16, array[5, int8]] = [
    [13'i8, 22, 39, 23, 12], [-1, 36, 64, 27, -6],
    [-7, 10, 55, 43, 17], [1, 1, 8, 1, 1], [6, -11, 74, 53, -9],
    [-12, 55, 76, -12, 8], [-3, 3, 93, 27, -4], [26, 39, 59, 3, -8],
    [2, 0, 77, 11, 9], [-8, 22, 44, -6, 7], [40, 9, 26, 3, 9],
    [-7, 20, 101, -7, 4], [3, -8, 42, 26, 0], [-15, 33, 68, 2, 23],
    [-2, 55, 46, -2, 15], [3, -1, 21, 16, 41]]
  LtpTapsP2*: array[32, array[5, int8]] = [
    [-6'i8, 27, 61, 39, 5], [-11, 42, 88, 4, 1],
    [-2, 60, 65, 6, -4], [-1, -5, 73, 56, 1],
    [-9, 19, 94, 29, -9], [0, 12, 99, 6, 4],
    [8, -19, 102, 46, -13], [3, 2, 13, 3, 2],
    [9, -21, 84, 72, -18], [-11, 46, 104, -22, 8],
    [18, 38, 48, 23, 0], [-16, 70, 83, -21, 11],
    [5, -11, 117, 22, -8], [-6, 23, 117, -12, 3],
    [3, -8, 95, 28, 4], [-10, 15, 77, 60, -15],
    [-1, 4, 124, 2, -4], [3, 38, 84, 24, -25],
    [2, 13, 42, 13, 31], [21, -4, 56, 46, -1],
    [-1, 35, 79, -13, 19], [-7, 65, 88, -9, -14],
    [20, 4, 81, 49, -29], [20, 0, 75, 3, -17],
    [5, -9, 44, 92, -8], [1, -3, 22, 69, 31],
    [-6, 95, 41, -12, 5], [39, 67, 16, -4, 1],
    [0, -6, 120, 55, -36], [-13, 44, 122, 4, -24],
    [81, 5, 11, 3, 7], [2, 0, 9, 10, 88]]
    ## Tables 39–41 (5-tap Q7).

  LtpScalingIcdf*: array[3, uint8] = [128'u8, 64, 0]
    ## Table 42.

type
  LagCoding* = enum
    ## How the §4.2.7.6.1 primary lag is coded.
    lcAbsolute
    lcRelative

  LtpConfig* = object
    bw*: OpusSilkBandwidth
    voiced*: bool      ## False consumes no bits (empty result).
    numSubframes*: int ## 2 (10 ms) or 4 (20 ms / Hybrid).
    lagCoding*: LagCoding
    prevLag*: int32    ## Base for relative coding (unclamped carry).
    scalingPresent*: bool ## §4.2.7.6.3 symbol present.

  LtpParams* = object
    voiced*: bool
    primaryLag*: int32 ## Unclamped; next frame's relative base.
    contourIdx*: uint8
    pitchLags*: array[LtpMaxSubframes, int32]
    periodicity*: uint8
    taps*: array[LtpMaxSubframes, array[LtpFilterTaps, int8]]
    filterIdx*: array[LtpMaxSubframes, uint8]
    scalingQ14*: uint16
    len*: int

proc lagSpec*(bw: OpusSilkBandwidth): tuple[scale, lagMin, lagMax: int32] =
  ## Table 30 geometry (low-part size = scale).
  case bw
  of osbNb: (4'i32, 16, 144)
  of osbMb: (6'i32, 24, 216)
  of osbWb: (8'i32, 32, 288)

proc decodeAbsoluteLag(d: var OpusRangeDecoder;
    bw: OpusSilkBandwidth): int32 =
  let (scale, lagMin, _) = lagSpec(bw)
  let hi = d.decIcdf(LagHighIcdf, 8).int32
  let lo =
    case bw
    of osbNb: d.decIcdf(LagLowIcdfNb, 8).int32
    of osbMb: d.decIcdf(LagLowIcdfMb, 8).int32
    of osbWb: d.decIcdf(LagLowIcdfWb, 8).int32
  hi * scale + lo + lagMin

proc contourLen*(bw: OpusSilkBandwidth; numSubframes: int): int =
  ## Table 33–36 codebook length for (bandwidth, subframes).
  if numSubframes != 2 and numSubframes != 4:
    raise decodeError("opus: invalid LTP subframe count")
  if bw == osbNb:
    if numSubframes == 2: ContourNb10ms.len else: ContourNb20ms.len
  else:
    if numSubframes == 2: ContourMbWb10ms.len
    else: ContourMbWb20ms.len

proc contourOffset*(bw: OpusSilkBandwidth; numSubframes: int;
    idx: int; k: int): int8 =
  ## Tables 33–36 offset for (index, subframe).
  if idx < 0 or idx >= contourLen(bw, numSubframes) or
      k < 0 or k >= numSubframes:
    raise decodeError("opus: contour index out of range")
  if bw == osbNb:
    if numSubframes == 2: ContourNb10ms[idx][k]
    else: ContourNb20ms[idx][k]
  else:
    if numSubframes == 2: ContourMbWb10ms[idx][k]
    else: ContourMbWb20ms[idx][k]

proc filterTapsFor*(periodicity, idx: int):
    array[LtpFilterTaps, int8] =
  ## Tables 39–41 vector for (periodicity, filter index).
  if periodicity == 0:
    if idx < 0 or idx >= LtpTapsP0.len:
      raise decodeError("opus: LTP filter index out of range")
    LtpTapsP0[idx]
  elif periodicity == 1:
    if idx < 0 or idx >= LtpTapsP1.len:
      raise decodeError("opus: LTP filter index out of range")
    LtpTapsP1[idx]
  elif periodicity == 2:
    if idx < 0 or idx >= LtpTapsP2.len:
      raise decodeError("opus: LTP filter index out of range")
    LtpTapsP2[idx]
  else:
    raise decodeError("opus: periodicity index out of range")

proc decodeLtp*(d: var OpusRangeDecoder; cfg: LtpConfig): LtpParams =
  ## Full §4.2.7.6 decode for one SILK frame.
  if cfg.numSubframes != 2 and cfg.numSubframes != 4:
    raise decodeError("opus: invalid LTP subframe count")
  if not cfg.voiced:
    return LtpParams(voiced: false,
      scalingQ14: LtpScalingDefaultQ14, len: cfg.numSubframes)
  let (_, lagMin, lagMax) = lagSpec(cfg.bw)
  # --- §4.2.7.6.1 primary lag ---
  let lag =
    case cfg.lagCoding
    of lcAbsolute: decodeAbsoluteLag(d, cfg.bw)
    of lcRelative:
      let delta = d.decIcdf(LagDeltaIcdf, 8).int32
      if delta == 0: decodeAbsoluteLag(d, cfg.bw)
      else: cfg.prevLag + (delta - 9)
  # --- contour → per-subframe lags ---
  let contourCells = contourLen(cfg.bw, cfg.numSubframes)
  var contourIdx = 0
  case cfg.bw
  of osbNb:
    contourIdx =
      if cfg.numSubframes == 2: d.decIcdf(ContourIcdfNb10ms, 8).int
      else: d.decIcdf(ContourIcdfNb20ms, 8).int
  else:
    contourIdx =
      if cfg.numSubframes == 2: d.decIcdf(ContourIcdfMbWb10ms, 8).int
      else: d.decIcdf(ContourIcdfMbWb20ms, 8).int
  if contourIdx >= contourCells:
    raise decodeError("opus: contour index out of range")
  var lags: array[LtpMaxSubframes, int32]
  for k in 0 ..< cfg.numSubframes:
    lags[k] = clamp(lag +
      contourOffset(cfg.bw, cfg.numSubframes, contourIdx, k).int32,
      lagMin, lagMax)
  # --- §4.2.7.6.2 filters ---
  let periodicity = d.decIcdf(PeriodicityIcdf, 8).int
  if periodicity > 2:
    raise decodeError("opus: periodicity index out of range")
  let filterCells =
    if periodicity == 0: LtpTapsP0.len
    elif periodicity == 1: LtpTapsP1.len
    else: LtpTapsP2.len
  var fIdx: array[LtpMaxSubframes, uint8]
  var taps: array[LtpMaxSubframes, array[LtpFilterTaps, int8]]
  for k in 0 ..< cfg.numSubframes:
    let fi =
      case periodicity
      of 0: d.decIcdf(LtpFilterIcdfP0, 8).int
      of 1: d.decIcdf(LtpFilterIcdfP1, 8).int
      else: d.decIcdf(LtpFilterIcdfP2, 8).int
    if fi >= filterCells:
      raise decodeError("opus: LTP filter index out of range")
    fIdx[k] = fi.uint8
    taps[k] = filterTapsFor(periodicity, fi)
  # --- §4.2.7.6.3 scaling ---
  let scaling =
    if cfg.scalingPresent:
      let s = d.decIcdf(LtpScalingIcdf, 8).int
      if s > 2:
        raise decodeError("opus: LTP scaling index out of range")
      LtpScalingValuesQ14[s]
    else: LtpScalingDefaultQ14
  if d.hasError():
    raise decodeError("opus: corrupt LTP parameters")
  LtpParams(voiced: true, primaryLag: lag,
    contourIdx: contourIdx.uint8, pitchLags: lags,
    periodicity: periodicity.uint8, taps: taps, filterIdx: fIdx,
    scalingQ14: scaling, len: cfg.numSubframes)
