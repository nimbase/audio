## Opus CELT fine energy — RFC 6716 §4.3.2.2 and §4.3.2.3.
##
## The coarse log-energy is refined twice: §4.3.2.2 reads `B_i` bits
## per band and adds `(q2 + 0.5) / 2^B_i - 0.5`; §4.3.2.3 spends
## leftover whole bits in priority order (priority-0 bands band-0
## upward, then priority-1), adding `(q2 - 0.5) / 2^(B_i + 1)` per
## granted bit. bands at max precision are ineligible (`None`).
## Pure arithmetic + planner; only `AudioError` escapes.

import std/options
import ./../errors

const
  FineEnergyMaxBits* = 14'u32
  FineEnergyQ15One* = 32768'i32
  FineEnergyHalfQ15* = 16384'i32

type
  FineEnergyChannels* = enum
    fecMono
    fecStereo

  FinalBitPriority* = enum
    fbpPriority0
    fbpPriority1

  FinalFineBitPlan* = object
    granted*: seq[bool]
    bitsUsed*: uint32
    bitsUnused*: uint32

proc costPerBand*(c: FineEnergyChannels): uint32 {.inline.} =
  if c == fecMono: 1 else: 2

proc channelCount*(c: FineEnergyChannels): uint32 {.inline.} =
  if c == fecMono: 1 else: 2

proc fineEnergyLevels*(bits: uint32): uint32 =
  ## `2^bits` refinement levels; rejects `bits > 14`.
  if bits > FineEnergyMaxBits:
    raise decodeError("opus: fine-energy bits out of range")
  1'u32 shl bits

proc fineCorrectionRatio*(bits, f: uint32): tuple[num, den: int32] =
  ## Exact `(2*f + 1 - 2^B, 2^(B+1))` correction rational.
  let levels = fineEnergyLevels(bits)
  if f >= levels:
    raise decodeError("opus: fine-energy refinement out of range")
  ((2 * f.int64 + 1 - levels.int64).int32, (levels.int64 * 2).int32)

proc fineCorrectionQ15*(bits, f: uint32): int32 =
  ## Correction scaled by 2^15 (exact for every `bits <= 14`).
  let (num, den) = fineCorrectionRatio(bits, f)
  ((num.int64 * FineEnergyQ15One.int64) div den.int64).int32

proc fineCorrectionQ*(bits, f, shift: uint32): int64 =
  ## Correction scaled by `2^shift` (truncating; exact if
  ## `shift >= bits + 1`).
  let (num, den) = fineCorrectionRatio(bits, f)
  (num.int64 * (1'i64 shl shift)) div den.int64

proc fineOffset222*(bits: uint32; q2: float64): float64 {.inline.} =
  ## §4.3.2.2 offset: `(q2 + 0.5) / 2^bits - 0.5`.
  (q2 + 0.5) / (1'u32 shl bits).float64 - 0.5

proc fineOffset223*(bits: uint32; q2: float64): float64 {.inline.} =
  ## §4.3.2.3 backfill offset: `(q2 - 0.5) / 2^(bits + 1)`.
  (q2 - 0.5) / (1'u32 shl (bits + 1)).float64

proc applyFine222*(row: float64; bits: uint32; q2: uint32): float64 =
  ## Adds the §4.3.2.2 refinement for decoded bits `q2`.
  row + fineOffset222(bits, q2.float64)

proc applyFine223*(row: float64; bits: uint32; q2: uint32): float64 =
  ## Adds one §4.3.2.3 backfill bit for decoded bit `q2`.
  row + fineOffset223(bits, q2.float64)

proc planFinalFineBits*(prios: openArray[Option[FinalBitPriority]];
    channels: FineEnergyChannels; leftover: uint32): FinalFineBitPlan =
  ## §4.3.2.3 grant sweep: priority-0 band-0 upward, then priority-1.
  let cost = channels.costPerBand()
  var granted = newSeq[bool](prios.len)
  var remaining = leftover
  var used = 0'u32
  for pass in [fbpPriority0, fbpPriority1]:
    for b, prio in prios:
      if prio != some(pass):
        continue
      if remaining < cost:
        break
      granted[b] = true
      remaining -= cost
      used += cost
    if remaining < cost:
      break
  FinalFineBitPlan(granted: granted, bitsUsed: used,
    bitsUnused: remaining)
