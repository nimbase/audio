## Opus SILK LCG seed + excitation — RFC 6716 §4.2.7.7 and §4.2.7.8.
##
## §4.2.7.7: one 2-bit LCG seed per SILK frame (Table 43 uniform).
## §4.2.7.8: the PVQ excitation — one Table 45 rate level per frame,
## per-shell-block Table 46 pulse counts (value 17 chains into
## levels 9/10 for extra LSBs), recursive 16→8→4→2→1 partition
## (Tables 47–50), per-coefficient Table 51 LSBs, per-coefficient
## Table 52 signs (by signal × offset × pulse bin), then §4.2.7.8.6
## reconstruction with the Table 53 offset and the LCG sign flip:
## `e = (raw<<8) − sgn(raw)*20 + off`,
## `seed = 196314165*seed + 907633515 (mod 2^32)`, negate when the
## top seed bit is set, `seed += raw (mod 2^32)`.
## Only `AudioError` escapes.

import std/options
import ./opus
import ./opus_silk_frame
import ./opus_range
import ./../errors

const
  ShellBlockSamples* = 16
  MaxShellBlocks* = 20
  MaxExcitationSamples* = MaxShellBlocks * ShellBlockSamples

  LcgSeedIcdf*: array[4, uint8] = [192'u8, 128, 64, 0]
    ## Table 43 uniform `{64 × 4}/256`.

  RateLevelIcdfInactive*: array[9, uint8] = [241'u8, 190, 178, 132,
    87, 74, 41, 14, 0]
  RateLevelIcdfVoiced*: array[9, uint8] = [223'u8, 193, 157, 140,
    106, 57, 39, 18, 0]
    ## Table 45.

  PulseCountIcdfL0*: array[18, uint8] = [125'u8, 51, 26, 18, 15, 12,
    11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0]
  PulseCountIcdfL1*: array[18, uint8] = [198'u8, 105, 45, 22, 15, 12,
    11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0]
  PulseCountIcdfL2*: array[18, uint8] = [213'u8, 162, 116, 83, 59,
    43, 32, 24, 18, 15, 12, 9, 7, 6, 5, 3, 2, 0]
  PulseCountIcdfL3*: array[18, uint8] = [239'u8, 187, 116, 59, 28,
    16, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0]
  PulseCountIcdfL4*: array[18, uint8] = [250'u8, 229, 188, 135, 86,
    51, 30, 19, 13, 10, 8, 6, 5, 4, 3, 2, 1, 0]
  PulseCountIcdfL5*: array[18, uint8] = [249'u8, 235, 213, 185, 156,
    128, 103, 83, 66, 53, 42, 33, 26, 21, 17, 13, 10, 0]
  PulseCountIcdfL6*: array[18, uint8] = [254'u8, 249, 235, 206, 164,
    118, 77, 46, 27, 16, 10, 7, 5, 4, 3, 2, 1, 0]
  PulseCountIcdfL7*: array[18, uint8] = [255'u8, 253, 249, 239, 220,
    191, 156, 119, 85, 57, 37, 23, 15, 10, 6, 4, 2, 0]
  PulseCountIcdfL8*: array[18, uint8] = [255'u8, 253, 251, 246, 237,
    223, 203, 179, 152, 124, 98, 75, 55, 40, 29, 21, 15, 0]
  PulseCountIcdfL9*: array[18, uint8] = [255'u8, 254, 253, 247, 220,
    162, 106, 67, 42, 28, 18, 12, 9, 6, 4, 3, 2, 0]
  PulseCountIcdfL10*: array[18, uint8] = [254'u8, 253, 247, 220, 162,
    106, 67, 42, 28, 18, 12, 9, 6, 4, 3, 2, 0, 0]
    ## Table 46 (levels 0–8 normal, 9–10 extra-LSB chain).

  Split16*: array[16, array[17, uint8]] = [
    [130'u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [200, 58, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [231, 130, 26, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [244, 184, 76, 12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [249, 214, 130, 43, 6, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [252, 232, 173, 87, 24, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [253, 241, 203, 131, 56, 14, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [254, 246, 221, 167, 94, 35, 8, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [254, 249, 232, 193, 130, 65, 23, 5, 1, 0, 0, 0, 0, 0, 0, 0, 0],
    [255, 251, 239, 211, 162, 99, 45, 15, 4, 1, 0, 0, 0, 0, 0, 0, 0],
    [255, 251, 243, 223, 186, 131, 74, 33, 11, 3, 1, 0, 0, 0, 0, 0, 0],
    [255, 252, 245, 230, 202, 158, 105, 57, 24, 8, 2, 1, 0, 0, 0, 0, 0],
    [255, 253, 247, 235, 214, 179, 132, 84, 44, 19, 7, 2, 1, 0, 0, 0, 0],
    [255, 254, 250, 240, 223, 196, 159, 112, 69, 36, 15, 6, 2, 1, 0, 0, 0],
    [255, 254, 253, 245, 231, 209, 176, 136, 93, 55, 27, 11, 3, 2, 1, 0, 0],
    [255, 254, 253, 252, 239, 221, 194, 158, 117, 76, 42, 18, 4, 3, 2, 1, 0]]
    ## Table 47 (row `pulses − 1`, zero-padded past `pulses + 1`).

  Split8*: array[16, array[17, uint8]] = [
    [129'u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [203, 54, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [234, 129, 23, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [245, 184, 73, 10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [250, 215, 129, 41, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [252, 232, 173, 86, 24, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [253, 240, 200, 129, 56, 15, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [253, 244, 217, 164, 94, 38, 10, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [253, 245, 226, 189, 132, 71, 27, 7, 1, 0, 0, 0, 0, 0, 0, 0, 0],
    [253, 246, 231, 203, 159, 105, 56, 23, 6, 1, 0, 0, 0, 0, 0, 0, 0],
    [255, 248, 235, 213, 179, 133, 85, 47, 19, 5, 1, 0, 0, 0, 0, 0, 0],
    [255, 254, 243, 221, 194, 159, 117, 70, 37, 12, 2, 1, 0, 0, 0, 0, 0],
    [255, 254, 248, 234, 208, 171, 128, 85, 48, 22, 8, 2, 1, 0, 0, 0, 0],
    [255, 254, 250, 240, 220, 189, 149, 107, 67, 36, 16, 6, 2, 1, 0, 0, 0],
    [255, 254, 251, 243, 227, 201, 166, 128, 90, 55, 29, 13, 5, 2, 1, 0, 0],
    [255, 254, 252, 246, 234, 213, 183, 147, 109, 73, 43, 22, 10, 4, 2, 1, 0]]
    ## Table 48.

  Split4*: array[16, array[17, uint8]] = [
    [129'u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [207, 50, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [236, 129, 20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [245, 185, 72, 10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [249, 213, 129, 42, 6, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [250, 226, 169, 87, 27, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [251, 233, 194, 130, 62, 20, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [250, 236, 207, 160, 99, 47, 17, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [255, 240, 217, 182, 131, 81, 41, 11, 1, 0, 0, 0, 0, 0, 0, 0, 0],
    [255, 254, 233, 201, 159, 107, 61, 20, 2, 1, 0, 0, 0, 0, 0, 0, 0],
    [255, 249, 233, 206, 170, 128, 86, 50, 23, 7, 1, 0, 0, 0, 0, 0, 0],
    [255, 250, 238, 217, 186, 148, 108, 70, 39, 18, 6, 1, 0, 0, 0, 0, 0],
    [255, 252, 243, 226, 200, 166, 128, 90, 56, 30, 13, 4, 1, 0, 0, 0, 0],
    [255, 252, 245, 231, 209, 180, 146, 110, 76, 47, 25, 11, 4, 1, 0, 0, 0],
    [255, 253, 248, 237, 219, 194, 163, 128, 93, 62, 37, 19, 8, 3, 1, 0, 0],
    [255, 254, 250, 241, 226, 205, 177, 145, 111, 79, 51, 30, 15, 6, 2, 1, 0]]
    ## Table 49.

  Split2*: array[16, array[17, uint8]] = [
    [128'u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [214, 42, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [235, 128, 21, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [244, 184, 72, 11, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [248, 214, 128, 42, 7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [248, 225, 170, 80, 25, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [251, 236, 198, 126, 54, 18, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [250, 238, 211, 159, 82, 35, 15, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    [250, 231, 203, 168, 128, 88, 53, 25, 6, 0, 0, 0, 0, 0, 0, 0, 0],
    [252, 238, 216, 185, 148, 108, 71, 40, 18, 4, 0, 0, 0, 0, 0, 0, 0],
    [253, 243, 225, 199, 166, 128, 90, 57, 31, 13, 3, 0, 0, 0, 0, 0, 0],
    [254, 246, 233, 212, 183, 147, 109, 73, 44, 23, 10, 2, 0, 0, 0, 0, 0],
    [255, 250, 240, 223, 198, 166, 128, 90, 58, 33, 16, 6, 1, 0, 0, 0, 0],
    [255, 251, 244, 231, 210, 181, 146, 110, 75, 46, 25, 12, 5, 1, 0, 0, 0],
    [255, 253, 248, 238, 221, 196, 164, 128, 92, 60, 35, 18, 8, 3, 1, 0, 0],
    [255, 253, 249, 242, 229, 208, 180, 146, 110, 76, 48, 27, 14, 7, 3, 1, 0]]
    ## Table 50.

  LsbIcdf*: array[2, uint8] = [120'u8, 0]
    ## Table 51 `{136, 120}/256`.

  SignIcdfInactiveLow*: array[7, array[2, uint8]] = [
    [254'u8, 0], [49, 0], [67, 0], [77, 0], [82, 0], [93, 0], [99, 0]]
  SignIcdfInactiveHigh*: array[7, array[2, uint8]] = [
    [198'u8, 0], [11, 0], [18, 0], [24, 0], [31, 0], [36, 0], [45, 0]]
  SignIcdfUnvoicedLow*: array[7, array[2, uint8]] = [
    [255'u8, 0], [46, 0], [66, 0], [78, 0], [87, 0], [94, 0], [104, 0]]
  SignIcdfUnvoicedHigh*: array[7, array[2, uint8]] = [
    [208'u8, 0], [14, 0], [21, 0], [32, 0], [42, 0], [51, 0], [66, 0]]
  SignIcdfVoicedLow*: array[7, array[2, uint8]] = [
    [255'u8, 0], [94, 0], [104, 0], [109, 0], [112, 0], [115, 0], [118, 0]]
  SignIcdfVoicedHigh*: array[7, array[2, uint8]] = [
    [248'u8, 0], [53, 0], [69, 0], [80, 0], [88, 0], [95, 0], [102, 0]]
    ## Table 52 (bin = min(pulses, 6)).

type
  SilkExcSize* = enum
    ## SILK frame size: selects Table 44 row length.
    sesTenMs
    sesTwentyMs

  SilkExcitation* = object
    ## Decoded §4.2.7.8 excitation for one SILK frame.
    rateLevel*: uint8
    blocks*: int
    pulses*: array[MaxShellBlocks, uint8]
    lsbCounts*: array[MaxShellBlocks, uint8]
    eQ23*: array[MaxExcitationSamples, int32]
    len*: int ## Parsed samples (16 × blocks; MB 10 ms reads 128).

  SilkExcConfig* = object
    bw*: OpusSilkBandwidth
    size*: SilkExcSize
    sig*: SilkSignalType
    qoff*: SilkQoffType
    lcgSeed*: uint8 ## §4.2.7.7 seed, 0..3.

proc shellBlockCount*(bw: OpusSilkBandwidth; size: SilkExcSize): int =
  ## Table 44 shell-block count.
  case bw
  of osbNb:
    if size == sesTenMs: 5 else: 10
  of osbMb:
    if size == sesTenMs: 8 else: 15
  of osbWb:
    if size == sesTenMs: 10 else: 20

proc excitationSamples*(bw: OpusSilkBandwidth; size: SilkExcSize): int =
  ## Nominal output samples (10 ms MB parses 128, uses 120).
  let n = shellBlockCount(bw, size) * ShellBlockSamples
  if bw == osbMb and size == sesTenMs: n - 8 else: n

proc decodeLcgSeed*(d: var OpusRangeDecoder): uint8 {.inline.} =
  ## §4.2.7.7 seed (Table 43 uniform).
  d.decIcdf(LcgSeedIcdf, 8).uint8

proc pulseCountIcdf*(level: int): array[18, uint8] {.inline.} =
  ## Table 46 row for rate level 0..10.
  case level
  of 0: PulseCountIcdfL0
  of 1: PulseCountIcdfL1
  of 2: PulseCountIcdfL2
  of 3: PulseCountIcdfL3
  of 4: PulseCountIcdfL4
  of 5: PulseCountIcdfL5
  of 6: PulseCountIcdfL6
  of 7: PulseCountIcdfL7
  of 8: PulseCountIcdfL8
  of 9: PulseCountIcdfL9
  else: PulseCountIcdfL10

proc splitIcdf*(partition, pulses: int): array[17, uint8] {.inline.} =
  ## Tables 47–50 row for (`partition`, `pulses`); `pulses` in 1..16.
  if pulses < 1 or pulses > 16:
    raise decodeError("opus: split pulse count out of range")
  case partition
  of 16: Split16[pulses - 1]
  of 8: Split8[pulses - 1]
  of 4: Split4[pulses - 1]
  of 2: Split2[pulses - 1]
  else: raise decodeError("opus: invalid partition size")

proc signIcdf*(sig: SilkSignalType; qoff: SilkQoffType;
    pulses: int): array[2, uint8] {.inline.} =
  ## Table 52 row for (signal, offset, min(pulses, 6)).
  let b = min(pulses, 6)
  case sig
  of stInactive:
    if qoff == qoLow: SignIcdfInactiveLow[b] else: SignIcdfInactiveHigh[b]
  of stUnvoiced:
    if qoff == qoLow: SignIcdfUnvoicedLow[b] else: SignIcdfUnvoicedHigh[b]
  of stVoiced:
    if qoff == qoLow: SignIcdfVoicedLow[b] else: SignIcdfVoicedHigh[b]

proc quantOffsetQ23*(sig: SilkSignalType; qoff: SilkQoffType): int32 {.inline.} =
  ## Table 53.
  case sig
  of stInactive, stUnvoiced:
    if qoff == qoLow: 25 else: 60
  of stVoiced:
    if qoff == qoLow: 8 else: 25

proc decodePulseLocations(d: var OpusRangeDecoder;
    mags: var openArray[int32]; at, partition, pulses: int) =
  ## §4.2.7.8.3 recursive partition (preorder, left then right).
  if pulses == 0:
    return
  if partition == 1:
    mags[at] = pulses.int32
    return
  let left = d.decIcdf(splitIcdf(partition, pulses), 8).int
  if d.hasError():
    raise decodeError("opus: corrupt pulse locations")
  let half = partition div 2
  if left > 0:
    decodePulseLocations(d, mags, at, half, left)
  let right = pulses - left
  if right > 0:
    decodePulseLocations(d, mags, at + half, half, right)

proc reconstructEQ23*(mags: openArray[int32]; signs: openArray[int32];
    sig: SilkSignalType; qoff: SilkQoffType;
    seed: uint32): array[MaxExcitationSamples, int32] =
  ## §4.2.7.8.6 reconstruction (shared, pure).
  let off = quantOffsetQ23(sig, qoff)
  var s = seed
  for i in 0 ..< mags.len:
    let mag = mags[i]
    let eRaw = signs[i] * mag
    let sgn = if mag == 0: 0'i32 else: signs[i]
    var e = (eRaw shl 8) - sgn * 20 + off
    s = s * 196314165'u32 + 907633515'u32
    if (s and 0x80000000'u32) != 0:
      e = -e
    s = s + cast[uint32](eRaw)
    result[i] = e

proc decodeExcitation*(d: var OpusRangeDecoder;
    cfg: SilkExcConfig): SilkExcitation =
  ## Full §4.2.7.8 decode for one SILK frame.
  if cfg.lcgSeed > 3:
    raise decodeError("opus: LCG seed out of range")
  let blocks = shellBlockCount(cfg.bw, cfg.size)
  let total = blocks * ShellBlockSamples
  # --- §4.2.7.8.1 rate level ---
  let rateIcdf =
    if cfg.sig == stVoiced: RateLevelIcdfVoiced
    else: RateLevelIcdfInactive
  let rateLevel = d.decIcdf(rateIcdf, 8).int
  if d.hasError() or rateLevel > 8:
    raise decodeError("opus: corrupt rate level")
  # --- §4.2.7.8.2 pulse counts + LSB-chain ---
  var pulses: array[MaxShellBlocks, uint8]
  var lsbs: array[MaxShellBlocks, uint8]
  for b in 0 ..< blocks:
    var sym = d.decIcdf(pulseCountIcdf(rateLevel), 8)
    var extra = 0
    while sym == 17:
      inc extra
      if extra >= 10:
        sym = d.decIcdf(pulseCountIcdf(10), 8)
        if sym == 17:
          raise decodeError("opus: pulse count chain unterminated")
        break
      sym = d.decIcdf(pulseCountIcdf(9), 8)
    if sym > 16:
      raise decodeError("opus: pulse count out of range")
    pulses[b] = sym.uint8
    lsbs[b] = extra.uint8
    if d.hasError():
      raise decodeError("opus: corrupt pulse counts")
  # --- §4.2.7.8.3 locations ---
  var mags: array[MaxExcitationSamples, int32]
  for b in 0 ..< blocks:
    if pulses[b] > 0:
      decodePulseLocations(d, mags, b * ShellBlockSamples, 16,
        pulses[b].int)
  # --- §4.2.7.8.4 LSBs (MSB-first over every coefficient) ---
  for b in 0 ..< blocks:
    for k in 0 ..< ShellBlockSamples:
      var mag = mags[b * ShellBlockSamples + k]
      for _ in 0 ..< lsbs[b].int:
        mag = (mag shl 1) or d.decIcdf(LsbIcdf, 8).int32
      mags[b * ShellBlockSamples + k] = mag
    if d.hasError():
      raise decodeError("opus: corrupt excitation LSBs")
  # --- §4.2.7.8.5 signs ---
  var signs: array[MaxExcitationSamples, int32]
  for i in 0 ..< total:
    signs[i] = 1
  for b in 0 ..< blocks:
    let icdf = signIcdf(cfg.sig, cfg.qoff, pulses[b].int)
    for k in 0 ..< ShellBlockSamples:
      let at = b * ShellBlockSamples + k
      if mags[at] > 0:
        signs[at] = if d.decIcdf(icdf, 8) == 0: -1 else: 1
    if d.hasError():
      raise decodeError("opus: corrupt excitation signs")
  # --- §4.2.7.8.6 reconstruction ---
  let e = reconstructEQ23(mags.toOpenArray(0, total - 1),
    signs.toOpenArray(0, total - 1), cfg.sig, cfg.qoff,
    cfg.lcgSeed.uint32)
  SilkExcitation(rateLevel: rateLevel.uint8, blocks: blocks,
    pulses: pulses, lsbCounts: lsbs, eQ23: e, len: total)
