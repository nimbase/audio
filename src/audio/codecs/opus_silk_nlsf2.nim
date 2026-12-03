## Opus SILK NLSF stabilization + interpolation — RFC 6716
## §4.2.7.5.4 and §4.2.7.5.5.
##
## Stabilization enforces the Table 25 minimum spacing: up to 20
## distortion-minimizing re-centring passes over the pair with the
## smallest `NLSF[i] − NLSF[i−1] − NDeltaMin[i]` (boundaries
## `NLSF[−1] = 0`, `NLSF[d] = 32768`), then a guaranteed sort +
## forward-`max` (16-bit saturating, RFC 8251 §7) + backward-`min`
## sweep. Interpolation (20 ms SILK only) blends the stabilized
## vector `n2` with the previous coded frame's `n0` via a Table 26
## Q2 factor: `n1[k] = n0[k] + (w*(n2[k] − n0[k]) >> 2)`. After a
## reset or an uncoded side frame the factor is still read but
## discarded in favor of 4 (`n1 == n2`); 10 ms frames carry no
## factor. Pure except for the Table 26 read; only `AudioError`
## escapes.

import std/options
import ./opus_types
import ./opus_range
import ./opus_silk_lsf
import ./opus_silk_nlsf
import ./../errors

const
  NlsfUpperQ15* = 32768'i32 ## Implicit `NLSF[d_LPC]` upper edge.

  NdeltaMinQ15NbMb*: array[11, int32] = [250'i32, 3, 6, 3, 3, 3, 4, 3, 3, 3, 461]
    ## Table 25, NB/MB column (d_LPC + 1 entries).

  NdeltaMinQ15Wb*: array[17, int32] = [100'i32, 3, 40, 3, 3, 3, 5, 14,
    14, 10, 11, 3, 8, 9, 7, 3, 347]
    ## Table 25, WB column.

  LsfInterpIcdf*: array[5, uint8] = [243'u8, 221, 192, 181, 0]
    ## Table 26 `{13, 22, 29, 11, 181}/256` as iCDF + terminator.

  WQ2Reset* = 4'u8 ## Forced factor after reset / uncoded side frame.

type
  NlsfStabilized* = object
    ## §4.2.7.5.4 output: spacing-satisfied `NLSF_Q15[]`.
    len*: int
    nlsfQ15*: array[DLpcMax, int16]

  LsfInterpContext* = enum
    ## Whether the §4.2.7.5.5 factor is read and honored.
    licTwentyMs             ## Normal 20 ms frame: decode + use.
    licTwentyMsAfterReset   ## 20 ms after reset/uncoded side: decode,
      ## discard, use 4.
    licTenMs                ## 10 ms frame: no factor, no first half.

  LsfInterpolated* = object
    ## §4.2.7.5.5 output: decoded factor plus first-half vector.
    wQ2*: Option[uint8] ## Decoded factor (`None` for 10 ms).
    len*: int
    n1Q15*: array[DLpcMax, int16]
    hasFirstHalf*: bool

proc addSat16*(a, b: int32): int32 {.inline.} =
  ## 16-bit saturating addition (RFC 8251 §7).
  clamp(a + b, -32768, 32767)

proc stabilizeNlsf*(nlsf: var array[DLpcMax, int32]; dLpc: int;
    ndelta: openArray[int32]) =
  ## In-place §4.2.7.5.4 stabilization over the first `dLpc` entries.
  ## `ndelta` carries the Table 25 column (`d_LPC + 1` entries).
  for _ in 0 ..< 20:
    var minI = 0
    var minSpacing = high(int32)
    for i in 0 .. dLpc:
      let upper = if i == dLpc: NlsfUpperQ15 else: nlsf[i]
      let lower = if i == 0: 0'i32 else: nlsf[i - 1]
      let spacing = upper - lower - ndelta[i]
      if spacing < minSpacing:
        minSpacing = spacing
        minI = i
    if minSpacing >= 0:
      return
    let i = minI
    if i == 0:
      nlsf[0] = ndelta[0]
    elif i == dLpc:
      nlsf[dLpc - 1] = NlsfUpperQ15 - ndelta[dLpc]
    else:
      let half = ndelta[i] shr 1
      var minCenter = half
      for j in 0 ..< i:
        minCenter += ndelta[j]
      var maxCenter = NlsfUpperQ15 - half
      for j in i + 1 .. dLpc:
        maxCenter -= ndelta[j]
      let midpoint = (nlsf[i - 1] + nlsf[i] + 1) shr 1
      let center = max(minCenter, min(midpoint, maxCenter))
      nlsf[i - 1] = center - half
      nlsf[i] = nlsf[i - 1] + ndelta[i]
  # Fallback: sort, forward-max (saturating), backward-min.
  var tmp: array[DLpcMax, int32]
  for k in 0 ..< dLpc:
    tmp[k] = nlsf[k]
  # Insertion sort ascending over the populated prefix.
  for k in 1 ..< dLpc:
    let v = tmp[k]
    var j = k
    while j > 0 and tmp[j - 1] > v:
      tmp[j] = tmp[j - 1]
      dec j
    tmp[j] = v
  for k in 0 ..< dLpc:
    let prev = if k == 0: 0'i32 else: tmp[k - 1]
    tmp[k] = max(tmp[k], addSat16(prev, ndelta[k]))
  for k in countdown(dLpc - 1, 0):
    let next = if k + 1 == dLpc: NlsfUpperQ15 else: tmp[k + 1]
    tmp[k] = min(tmp[k], next - ndelta[k + 1])
  for k in 0 ..< dLpc:
    nlsf[k] = tmp[k]

proc stabilizeReconstructed*(bw: OpusSilkBandwidth;
    recon: NlsfReconstructed): NlsfStabilized =
  ## Stabilizes a §4.2.7.5.3 vector for the bandwidth's Table 25 column.
  let dLpc = recon.len
  if (bw == osbWb) != (dLpc == DLpcWb):
    raise decodeError("opus: stabilized length mismatches bandwidth")
  var v: array[DLpcMax, int32]
  for k in 0 ..< dLpc:
    v[k] = recon.nlsfQ15[k].int32
  if bw == osbWb:
    stabilizeNlsf(v, dLpc, NdeltaMinQ15Wb)
  else:
    stabilizeNlsf(v, dLpc, NdeltaMinQ15NbMb)
  var outVec: array[DLpcMax, int16]
  for k in 0 ..< dLpc:
    outVec[k] = v[k].int16
  NlsfStabilized(len: dLpc, nlsfQ15: outVec)

proc interpolateNlsf*(n2: NlsfStabilized; n0: Option[array[DLpcMax, int16]];
    decodedWQ2: uint8; ctx: LsfInterpContext): LsfInterpolated =
  ## Non-bitstream tail of §4.2.7.5.5 for a 20 ms frame: applies the
  ## (already decoded or caller-supplied) factor. Shared by the decode
  ## path below so the factor source stays in one place.
  if decodedWQ2 > 4:
    raise decodeError("opus: interpolation factor out of range")
  let useReset = ctx == licTwentyMsAfterReset or n0.isNone
  let w = if useReset: WQ2Reset else: decodedWQ2
  var n1: array[DLpcMax, int16]
  if n0.isSome:
    let base = n0.get
    for k in 0 ..< n2.len:
      let interp = base[k].int32 +
        ((w.int32 * (n2.nlsfQ15[k].int32 - base[k].int32)) shr 2)
      n1[k] = interp.int16
  else:
    for k in 0 ..< n2.len:
      n1[k] = n2.nlsfQ15[k]
  LsfInterpolated(wQ2: some(decodedWQ2), len: n2.len, n1Q15: n1,
    hasFirstHalf: true)

proc decodeLsfInterp*(d: var OpusRangeDecoder; n2: NlsfStabilized;
    n0: Option[array[DLpcMax, int16]];
    ctx: LsfInterpContext): LsfInterpolated =
  ## Full §4.2.7.5.5: reads the Table 26 factor when present (20 ms),
  ## then interpolates. 10 ms frames carry no factor and no first half.
  if ctx == licTenMs:
    return LsfInterpolated(wQ2: none(uint8), len: n2.len,
      n1Q15: default(array[DLpcMax, int16]), hasFirstHalf: false)
  let w = d.decIcdf(LsfInterpIcdf, 8).uint8
  if d.hasError():
    raise decodeError("opus: corrupt LSF interpolation factor")
  interpolateNlsf(n2, n0, w, ctx)
