## Opus SILK subframe gains — RFC 6716 §4.2.7.4.
##
## One quantization gain per 5 ms subframe (2 subframes in a 10 ms
## SILK frame, 4 in a 20 ms frame). The first subframe is coded
## independently (Table 11 signal-type MSB + Table 12 uniform LSB,
## with the `max(index, prev - 16)` clamp) when it starts a new
## coded run; every other subframe is a Table 13 delta folded in via
## `clamp(0, max(2*d - 16, prev + d - 4), 63)`. The tail-end
## `log_gain → gain_Q16` conversion (`silk_log2lin`) is included so
## the §4.2.7.9 synthesis stages can consume gains directly.
## Only `AudioError` escapes.

import std/options
import ./opus_silk_frame
import ./opus_range
import ./../errors

const
  SilkMaxSubframes* = 4
    ## Upper bound: 20 ms SILK frames carry four 5 ms subframes.

  GainMsbIcdfInactive*: array[8, uint8] = [
    224'u8, 112, 44, 15, 3, 2, 1, 0]
    ## Table 11 inactive PDF `{32,112,68,29,12,1,1,1}/256`.

  GainMsbIcdfUnvoiced*: array[8, uint8] = [
    254'u8, 237, 192, 132, 70, 23, 4, 0]
    ## Table 11 unvoiced PDF `{2,17,45,60,62,47,19,4}/256`.

  GainMsbIcdfVoiced*: array[8, uint8] = [
    255'u8, 252, 226, 155, 61, 11, 2, 0]
    ## Table 11 voiced PDF `{1,3,26,71,94,50,9,2}/256`.

  GainLsbIcdf*: array[8, uint8] = [
    224'u8, 192, 160, 128, 96, 64, 32, 0]
    ## Table 12 uniform `{32 × 8}/256`.

  GainDeltaIcdf*: array[41, uint8] = [
    250'u8, 245, 234, 203, 71, 50, 42, 38, 35, 33, 31, 29, 28,
    27, 26, 25, 24, 23, 22, 21, 20, 19, 18, 17, 16, 15, 14, 13,
    12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0]
    ## Table 13 delta PDF (41 cells); monotone non-increasing.

  SilkLogGainMultiplier* = 0x1D1C71'u32 ## §4.2.7.4 `inLog_Q7` scale.
  SilkLogGainBias* = 2090'u32           ## §4.2.7.4 `inLog_Q7` bias.
  SilkGainQ16Min* = 81_920'u32     ## `gain_Q16` at `log_gain` 0 (1.25x).
  SilkGainQ16Max* = 1_686_110_208'u32 ## `gain_Q16` at `log_gain` 63.

type
  SilkGainsConfig* = object
    ## Decides independent vs delta coding of the first subframe.
    signalType*: SilkSignalType
    numSubframes*: int ## 2 (10 ms SILK) or 4 (20 ms SILK / Hybrid).
    firstIndependent*: bool ## New coded run (§4.2.7.4 enumeration).
    prevLogGain*: Option[uint8] ## Last gain of the previous coded
      ## frame in this channel; `None` skips the independent clamp
      ## (reset, uncoded side channel, packet loss).

  SilkSubframeGains* = object
    ## Decoded `log_gain` per subframe, in order.
    gains*: array[SilkMaxSubframes, uint8]
    len*: int

proc gainMsbIcdf*(sig: SilkSignalType): array[8, uint8] {.inline.} =
  case sig
  of stInactive: GainMsbIcdfInactive
  of stUnvoiced: GainMsbIcdfUnvoiced
  of stVoiced: GainMsbIcdfVoiced

proc silkLog2lin*(inLogQ7: uint32): uint32 =
  ## `2^(inLog_Q7/128)` piecewise-linear approximation (§4.2.7.4).
  ## `i = inLog_Q7 >> 7` must be ≤ 30 (holds for every reachable
  ## `inLog_Q7 ≤ 3923`); all intermediates fit `int32`.
  let q7 = inLogQ7.int32
  let i = q7 shr 7
  let f = q7 and 127
  let base = 1'i32 shl i
  let bowed = (-174'i32 * f * (128 - f)) shr 16
  let scaled = (bowed + f) * (base shr 7)
  (base + scaled).uint32

proc silkGainsDequant*(logGain: uint8): uint32 {.inline.} =
  ## `log_gain` → `gain_Q16` in `[81920, 1686110208]`.
  if logGain > 63:
    raise decodeError("opus: log gain out of range")
  silkLog2lin(((SilkLogGainMultiplier * logGain.uint32) shr 16) +
    SilkLogGainBias)

proc deltaLogGain*(delta, prev: uint8): uint8 {.inline.} =
  ## §4.2.7.4 delta reconstruction (shared, pure).
  let d = min(delta, 40).int32
  max(2 * d - 16, prev.int32 + d - 4).clamp(0, 63).uint8

proc decodeIndependentGain(d: var OpusRangeDecoder;
    sig: SilkSignalType; prev: Option[uint8]): uint8 =
  let msb = d.decIcdf(gainMsbIcdf(sig), 8)
  let lsb = d.decIcdf(GainLsbIcdf, 8)
  let idx = ((msb shl 3) or (lsb and 7)).uint8
  if prev.isSome:
    let p = prev.get
    max(idx, if p >= 16: p - 16 else: 0)
  else: idx

proc decodeSilkGains*(d: var OpusRangeDecoder;
    cfg: SilkGainsConfig): SilkSubframeGains =
  ## Decodes the §4.2.7.4 gains for one SILK frame.
  if cfg.numSubframes != 2 and cfg.numSubframes != 4:
    raise decodeError("opus: invalid SILK subframe count")
  var prev = cfg.prevLogGain
  for k in 0 ..< cfg.numSubframes:
    let g =
      if k == 0 and cfg.firstIndependent:
        decodeIndependentGain(d, cfg.signalType, prev)
      else:
        # Delta path needs a base: for subframes 2..N it is the
        # gain just decoded; for subframe 0 the spec guarantees a
        # coded previous frame whenever independence is off.
        if prev.isNone:
          raise decodeError("opus: delta gain without previous gain")
        deltaLogGain(d.decIcdf(GainDeltaIcdf, 8).uint8, prev.get)
    result.gains[k] = g
    prev = some(g)
    if d.hasError():
      raise decodeError("opus: corrupt SILK subframe gains")
  result.len = cfg.numSubframes

proc lastLogGain*(g: SilkSubframeGains): uint8 {.inline.} =
  ## Last subframe's gain: feeds the next frame's `prevLogGain`.
  if g.len <= 0:
    raise decodeError("opus: empty subframe gains")
  g.gains[g.len - 1]

proc dequantQ16*(g: SilkSubframeGains): array[SilkMaxSubframes, uint32] =
  ## Linear Q16 gains for the §4.2.7.9 synthesis filters.
  for k in 0 ..< g.len:
    result[k] = silkGainsDequant(g.gains[k])
