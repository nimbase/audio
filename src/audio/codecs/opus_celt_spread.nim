## Opus CELT spread + allocation trim — RFC 6716 §4.3.4.3 + §4.3.3.
##
## Two table-driven pre-allocation symbols in Table-56 order: the
## §4.3.4.3 `spread` symbol (Table 59 PDF, rotation factor `f_r`,
## gain `g_r = N/(N + f_r*K)`, angle `theta = pi*g_r^2/4`) and the
## §4.3.3 `trim` symbol (Table 58, gated on the 1/8-bit frame budget:
## read only when `tell_frac + 48 <= frame_bytes*64 - total_boost`,
## else the default 5). Only `AudioError` escapes.

import std/math
import std/options
import ./opus_range
import ./../errors

const
  SpreadValueCount* = 4
  SpreadMax* = 3'u8
  SpreadPdf*: array[4, uint8] = [7'u8, 2, 21, 2]
  SpreadFtb* = 5'u32
  SpreadIcdf*: array[4, uint8] = [25'u8, 23, 2, 0]

  AllocTrimLen* = 11
  AllocTrimFtb* = 7'u32
  AllocTrimDefault* = 5'u8
  AllocTrimMin* = 0'u8
  AllocTrimMax* = 10'u8
  AllocTrimSignalCost* = 48'u32 ## Worst-case cost in 1/8 bits.
  EighthBitsPerByte* = 64'u32
  AllocTrimPdf*: array[11, uint8] = [2'u8, 2, 5, 10, 22, 46, 22,
    10, 5, 2, 2]
  AllocTrimIcdf*: array[11, uint8] = [126'u8, 124, 119, 109, 87,
    41, 19, 9, 4, 2, 0]

proc spreadFR*(spread: uint8): Option[uint32] =
  ## Table 59 rotation factor; `none` is the infinite row.
  case spread
  of 0: none(uint32)
  of 1: some(15'u32)
  of 2: some(10'u32)
  of 3: some(5'u32)
  else: raise decodeError("opus: spread out of range")

proc decodeSpread*(d: var OpusRangeDecoder): uint8 =
  ## Reads one Table 59 symbol (§4.3.4.3, 4b gate handled by caller).
  let s = d.decIcdf(SpreadIcdf, SpreadFtb)
  if s > SpreadMax:
    raise decodeError("opus: spread out of range")
  s.uint8

proc rotationGain*(n: int; k, fr: uint32): float64 =
  ## `g_r = N / (N + f_r * K)`; `K = 0` yields exactly 1.
  if n <= 0:
    raise decodeError("opus: rotation over zero dimensions")
  n.float64 / (n.float64 + fr.float64 * k.float64)

proc rotationTheta*(gain: float64): float64 {.inline.} =
  ## `theta = pi * g_r^2 / 4`.
  PI * gain * gain / 4.0

proc frameEighthBits*(frameBytes: uint32): uint32 =
  ## Frame size in 1/8 bits; rejects `u32` overflow.
  if frameBytes > high(uint32) div EighthBitsPerByte:
    raise decodeError("opus: frame size overflows 1/8-bit budget")
  frameBytes * EighthBitsPerByte

proc trimIsSignalled*(tellFrac, frameEighth, totalBoost: uint32): bool =
  ## §4.3.3 gate with saturating arithmetic.
  if totalBoost > frameEighth:
    return false
  let budget = frameEighth - totalBoost
  if tellFrac > high(uint32) - AllocTrimSignalCost:
    return false
  tellFrac + AllocTrimSignalCost <= budget

proc decodeAllocTrim*(d: var OpusRangeDecoder; tellFrac: uint32;
    frameBytes: uint32; totalBoost: uint32): uint8 =
  ## §4.3.3 trim: default 5 unless the budget gate passes, then one
  ## Table 58 symbol.
  let frameEighth = frameEighthBits(frameBytes)
  if totalBoost > frameEighth:
    raise decodeError("opus: band boost exceeds frame budget")
  if not trimIsSignalled(tellFrac, frameEighth, totalBoost):
    return AllocTrimDefault
  let s = d.decIcdf(AllocTrimIcdf, AllocTrimFtb)
  if s > AllocTrimMax:
    raise decodeError("opus: trim out of range")
  s.uint8
