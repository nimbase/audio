## Opus SILK fixed-point primitives — the RFC 6716 §A listing's
## integer arithmetic shared by synthesis, stereo unmix, and
## resampling. Wrapping where the listing tolerates overflow;
## arithmetic shifts throughout. Only `AudioError` escapes
## (via `lpcAnalysisFilter` bounds, never arithmetic).

import std/bitops
import ./../errors

proc uabs32*(a: int32): uint32 {.inline.} =
  ## Magnitude without the `abs(low(int32))` overflow defect.
  if a == low(int32): 0x80000000'u32 else: abs(a).uint32

proc smulwb*(a, b: int32): int32 {.inline.} =
  ## `(a * low16(b)) >> 16` (truncating, §A `silk_SMLAWB` core).
  ((a.int64 * cast[int16](b and 0xFFFF).int64) shr 16).int32

proc smlawb*(a, b, c: int32): int32 {.inline.} =
  a +% smulwb(b, c)

proc smulbb*(a, b: int32): int32 {.inline.} =
  cast[int16](a and 0xFFFF).int32 *% cast[int16](b and 0xFFFF).int32

proc smlabb*(a, b, c: int32): int32 {.inline.} =
  a +% smulbb(b, c)

proc smmul*(a, b: int32): int32 {.inline.} =
  cast[int32]((a.int64 * b.int64) shr 32)

proc rshiftRound*(a: int32; shift: int): int32 {.inline.} =
  ## Rounding right shift (`shift >= 1`).
  if shift == 1: (a shr 1) + (a and 1)
  else: ((a shr (shift - 1)) + 1) shr 1

proc sat16*(a: int32): int16 {.inline.} =
  clamp(a, -32768, 32767).int16

proc smulww*(a, b: int32): int32 {.inline.} =
  smulwb(a, b) +% (a *% rshiftRound(b, 16))

proc lshiftSat32*(a: int32; shift: int): int32 {.inline.} =
  let lo = low(int32) shr shift
  let hi = high(int32) shr shift
  clamp(a, lo, hi) shl shift

proc inverse32VarQ*(b32: int32; qres: int): int32 =
  ## Listing `silk_INVERSE32_varQ`.
  let head = (countLeadingZeroBits(uabs32(b32)).int) - 1
  let nrm = b32 shl head
  let inv = (high(int32) shr 2) div (nrm shr 16)
  var res = inv shl 16
  let err = ((1'i32 shl 29) -% smulwb(nrm, inv)) shl 3
  res = res +% smulwb(err, inv) +% (err *% rshiftRound(inv, 16))
  let lshift = 61 - head - qres
  if lshift <= 0: lshiftSat32(res, -lshift)
  elif lshift < 32: res shr lshift
  else: 0

proc div32VarQ*(a32, b32: int32; qres: int): int32 =
  ## Listing `silk_DIV32_varQ`.
  let aHead = (countLeadingZeroBits(uabs32(a32)).int) - 1
  let aNrm = a32 shl aHead
  let bHead = (countLeadingZeroBits(uabs32(b32)).int) - 1
  let bNrm = b32 shl bHead
  let inv = (high(int32) shr 2) div (bNrm shr 16)
  var res = smulwb(aNrm, inv)
  let aRes = aNrm -% cast[int32]((cast[uint32](smmul(bNrm, res)) shl 3))
  res = smlawb(res, aRes, inv)
  let lshift = 29 + aHead - bHead - qres
  if lshift < 0: lshiftSat32(res, -lshift)
  elif lshift < 32: res shr lshift
  else: 0

proc ilog64*(n: int64): int64 {.inline.} =
  ## RFC §1.1.10 `ilog` over non-negative 64-bit (0 for n ≤ 0).
  if n <= 0: 0
  else: (64 - countLeadingZeroBits(n.uint64).int64)

proc lpcAnalysisFilter*(output: var openArray[int16];
    input: openArray[int16]; aQ12: openArray[int16]; order: int) =
  ## Listing `silk_LPC_analysis_filter` (re-whitening).
  let n = output.len
  for ix in order ..< n:
    var acc = 0'i32
    for j in 0 ..< order:
      acc = smlabb(acc, input[ix - 1 - j].int32, aQ12[j].int32)
    acc = (input[ix].int32 shl 12) -% acc
    output[ix] = sat16(rshiftRound(acc, 12))
  for k in 0 ..< order:
    output[k] = 0
