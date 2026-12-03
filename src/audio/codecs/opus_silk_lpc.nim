## Opus SILK NLSF→LPC + bandwidth expansion — RFC 6716 §4.2.7.5.6–5.8.
##
## §4.2.7.5.6 (`silk_NLSF2A`): Table 28 Q12 cosine interpolation +
## Table 27 reordering into `c_Q17[]`, the P/Q polynomial recurrence
## in 64-bit precision, and the last-row sum/difference assembly to
## `a32_Q17[]` (wrapping cast; §4.2.7.5.7 clamps next).
## §4.2.7.5.7: up to 10 chirp rounds (`silk_bwexpander_32`) until the
## coefficients fit signed Q12, else a fixed Q12 saturation.
## §4.2.7.5.8: up to 16 chirp rounds driven by the
## `silk_LPC_inverse_pred_gain_QA` stability test (DC response +
## fixed-point Levinson on the real Q12 coefficients); round 15
## zeroes everything, so the final `a_Q12[]` is always stable.
## Only `AudioError` escapes.

import std/bitops
import ./opus
import ./opus_silk_lsf
import ./../errors

const
  OrderingNbMb*: array[10, uint8] = [0'u8, 9, 6, 3, 4, 5, 8, 1, 2, 7]
  OrderingWb*: array[16, uint8] = [0'u8, 15, 8, 7, 4, 11, 12, 3,
    2, 13, 10, 5, 6, 9, 14, 1]
    ## Table 27 LSF orderings (permutations of 0..d_LPC).

  CosQ12*: array[129, int32] = [
    4096'i32, 4095, 4091, 4085, 4076, 4065, 4052, 4036,
    4017, 3997, 3973, 3948, 3920, 3889, 3857, 3822,
    3784, 3745, 3703, 3659, 3613, 3564, 3513, 3461,
    3406, 3349, 3290, 3229, 3166, 3102, 3035, 2967,
    2896, 2824, 2751, 2676, 2599, 2520, 2440, 2359,
    2276, 2191, 2106, 2019, 1931, 1842, 1751, 1660,
    1568, 1474, 1380, 1285, 1189, 1093, 995, 897,
    799, 700, 601, 501, 401, 301, 201, 101,
    0, -101, -201, -301, -401, -501, -601, -700,
    -799, -897, -995, -1093, -1189, -1285, -1380, -1474,
    -1568, -1660, -1751, -1842, -1931, -2019, -2106, -2191,
    -2276, -2359, -2440, -2520, -2599, -2676, -2751, -2824,
    -2896, -2967, -3035, -3102, -3166, -3229, -3290, -3349,
    -3406, -3461, -3513, -3564, -3613, -3659, -3703, -3745,
    -3784, -3822, -3857, -3889, -3920, -3948, -3973, -3997,
    -4017, -4036, -4052, -4065, -4076, -4085, -4091, -4095,
    -4096]
    ## Table 28 Q12 cosine table (anti-symmetric about index 64).

type
  LpcQ17* = object
    ## §4.2.7.5.6 raw Q17 coefficients (pre-clamp).
    len*: int
    a32*: array[DLpcMax, int32]

  LpcQ12* = object
    ## §4.2.7.5.8 final stable Q12 filter.
    len*: int
    a*: array[DLpcMax, int32]
    rounds*: int ## Chirp rounds run (0 = stable as-is).

proc orderingFor*(bw: OpusSilkBandwidth; dLpc: int): array[DLpcMax, uint8] =
  ## Table 27 row for the bandwidth (zero-padded past `d_LPC`).
  if bw == osbWb:
    if dLpc != DLpcWb:
      raise decodeError("opus: WB ordering length mismatch")
    for k in 0 ..< DLpcWb: result[k] = OrderingWb[k]
  else:
    if dLpc != DLpcNbMb:
      raise decodeError("opus: NB/MB ordering length mismatch")
    for k in 0 ..< DLpcNbMb: result[k] = OrderingNbMb[k]

proc nlsfToCQ17*(bw: OpusSilkBandwidth; nlsf: array[DLpcMax, int16];
    dLpc: int): array[DLpcMax, int32] =
  ## §4.2.7.5.6 cosine interpolation + reordering.
  let ord = orderingFor(bw, dLpc)
  for k in 0 ..< dLpc:
    let n = nlsf[k].int32
    if n < 0 or n > 32767:
      raise decodeError("opus: NLSF out of range for LPC")
    let i = (n shr 8).int
    let f = n and 0xFF
    # `i <= 127` by the range check, so `i + 1` is a valid cell.
    let v = (CosQ12[i] * 256 + (CosQ12[i + 1] - CosQ12[i]) * f + 4) shr 3
    result[ord[k].int] = v

proc findPoly*(cQ17: array[DLpcMax, int32]; dLpc, parity: int):
    array[DLpcMax div 2 + 1, int64] =
  ## One side of the §4.2.7.5.6 P/Q recurrence; returns the last row.
  let d2 = dLpc div 2
  var prev: array[DLpcMax div 2 + 1, int64]
  var curr: array[DLpcMax div 2 + 1, int64]
  prev[0] = 1'i64 shl 16
  prev[1] = -(cQ17[parity].int64)
  for k in 1 ..< d2:
    let c = cQ17[2 * k + parity].int64
    for j in 0 .. k + 1:
      let pj0 = if j == k + 1: prev[k - 1] else: prev[j]
      let pjm2 = if j >= 2: prev[j - 2] else: 0'i64
      let pjm1 = if j >= 1: prev[j - 1] else: 0'i64
      curr[j] = pj0 + pjm2 - ((c * pjm1 + 32768) shr 16)
    for j in 0 .. k + 1:
      prev[j] = curr[j]
  prev

proc lpcFromNlsf*(bw: OpusSilkBandwidth; nlsf: array[DLpcMax, int16];
    dLpc: int): LpcQ17 =
  ## Full §4.2.7.5.6 core conversion to wrapping `a32_Q17[]`.
  let cQ17 = nlsfToCQ17(bw, nlsf, dLpc)
  let d2 = dLpc div 2
  let pLast = findPoly(cQ17, dLpc, 0)
  let qLast = findPoly(cQ17, dLpc, 1)
  var a: array[DLpcMax, int32]
  for k in 0 ..< d2:
    let qDiff = qLast[k + 1] - qLast[k]
    let pSum = pLast[k + 1] + pLast[k]
    let lo = -(qDiff + pSum)
    let hi = qDiff - pSum
    # Overflow into 32-bit is expected (§4.2.7.5.6); wrap into
    # int32 for the §4.2.7.5.7 clamp. `cast` (not a converting cast)
    # keeps this free of range defects on hostile input.
    a[k] = cast[int32](lo and 0xFFFFFFFF'i64)
    a[dLpc - k - 1] = cast[int32](hi and 0xFFFFFFFF'i64)
  LpcQ17(len: dLpc, a32: a)

proc bwexpander32*(a: var array[DLpcMax, int32]; dLpc: int;
    scQ16_0: int64) =
  ## `silk_bwexpander_32`: chirp the coefficients, advance the factor
  ## unsigned (spec warning) to avoid 32-bit overflow.
  var scK: uint64 = scQ16_0.uint64
  for k in 0 ..< dLpc:
    a[k] = ((a[k].int64 * scK.int64) shr 16).int32
    scK = (scQ16_0.uint64 * scK + 32768) shr 16

proc limitLpcRange*(a: var array[DLpcMax, int32]; dLpc: int) =
  ## In-place §4.2.7.5.7 range limiting.
  for _ in 0 ..< 10:
    var maxIdx = 0
    var maxAbs: int64 = abs(a[0].int64)
    for k in 1 ..< dLpc:
      let m = abs(a[k].int64)
      if m > maxAbs:
        maxAbs = m
        maxIdx = k
    let maxQ12 = min((maxAbs + 16) shr 5, 163838)
    if maxQ12 <= 32767:
      return
    let numer = (maxQ12 - 32767) shl 14
    let denom = (maxQ12 * (maxIdx + 1).int64) shr 2
    bwexpander32(a, dLpc, 65470 - numer div denom)
  var maxAbs: int64 = 0
  for k in 0 ..< dLpc:
    maxAbs = max(maxAbs, abs(a[k].int64))
  if ((maxAbs + 16) shr 5) > 32767:
    for k in 0 ..< dLpc:
      a[k] = clamp(((a[k].int64 + 16) shr 5), -32768, 32767).int32 shl 5

proc ilog64*(n: int64): int64 {.inline.} =
  ## RFC §1.1.10 `ilog` over non-negative 64-bit (0 for n ≤ 0).
  if n <= 0: 0
  else: (64 - countLeadingZeroBits(n.uint64).int64)

proc isLpcStable*(aQ12: array[DLpcMax, int32]; dLpc: int): bool =
  ## `silk_LPC_inverse_pred_gain_QA` (§4.2.7.5.8): DC check + Levinson.
  var dc: int64 = 0
  for k in 0 ..< dLpc:
    dc += aQ12[k].int64
  if dc > 4096:
    return false
  var row: array[DLpcMax, int64]
  for k in 0 ..< dLpc:
    row[k] = aQ12[k].int64 shl 12
    if row[k] < low(int32).int64 or row[k] > high(int32).int64:
      return false
  var invGain: int64 = 1 shl 30
  for k in countdown(dLpc - 1, 0):
    let akk = row[k]
    if abs(akk) > 16_773_022:
      return false
    let rc = -akk shl 7
    let divQ = (1'i64 shl 30) - ((rc * rc) shr 32)
    invGain = ((invGain * divQ) shr 32) shl 2
    if invGain < 107_374:
      return false
    if k > 0:
      let b1 = ilog64(divQ)
      let b2 = b1 - 16
      let invQb2 = ((1'i64 shl 29) - 1) div (divQ shr (b2 + 1))
      let errQ = (1'i64 shl 29) - (((divQ shl (15 - b2)) * invQb2) shr 16)
      let gainQ = (invQb2 shl 16) + ((errQ * invQb2) shr 13)
      var cur = row
      let roundB = 1'i64 shl (b1 - 1)
      for n in 0 ..< k:
        let num = cur[n] - (((cur[k - n - 1] * rc) + (1'i64 shl 30)) shr 31)
        if num < low(int32).int64 or num > high(int32).int64:
          return false
        let nxt = ((num * gainQ) + roundB) shr b1
        if nxt < low(int32).int64 or nxt > high(int32).int64:
          return false
        row[n] = nxt
  true

proc rangeLimited*(lpc: LpcQ17): LpcQ17 =
  ## Applies §4.2.7.5.7 to a §4.2.7.5.6 result (stays in Q17).
  var a = lpc.a32
  limitLpcRange(a, lpc.len)
  LpcQ17(len: lpc.len, a32: a)

proc predictionGainLimited*(lpc: LpcQ17): LpcQ12 =
  ## Applies §4.2.7.5.8 to a range-limited result; always stable.
  var a17 = lpc.a32
  for round in 0 ..< 16:
    var a12: array[DLpcMax, int32]
    for k in 0 ..< lpc.len:
      a12[k] = (a17[k] + 16) shr 5
    if isLpcStable(a12, lpc.len):
      var outA: array[DLpcMax, int32]
      for k in 0 ..< lpc.len:
        outA[k] = a12[k]
      return LpcQ12(len: lpc.len, a: outA, rounds: round)
    bwexpander32(a17, lpc.len, 65536 - (2'i64 shl round))
  var outA: array[DLpcMax, int32]
  for k in 0 ..< lpc.len:
    outA[k] = (a17[k] + 16) shr 5
  LpcQ12(len: lpc.len, a: outA, rounds: 16)
