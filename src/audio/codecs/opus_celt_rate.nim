## Opus CELT rate allocation search — RFC 6716 §4.3.3 (pure half).
##
## Exact integer arithmetic in 1/8-bit units (`BITRES = 3`): per-band
## no-PVQ thresholds, trim tilt offsets, the Table 57 coarse quality
## bisection (`lo`/`hi`), and the interpolation endpoints
## (`bits1`/`bits2` + skip-start detection). The range-reading
## interpolation/skip/intensity tail lands in a later step; this half
## is pure given (bands, channels, LM, trim, boost offsets, caps,
## budget). Only `AudioError` escapes.

import ./opus_celt_layout
import ./opus_celt_alloc
import ./../errors

const
  BitRes* = 3
  NAllocVectors* = 11
  AllocSteps* = 6
  FineOffset* = 21
  MaxFineBits* = 8

  LogN400*: array[21, int32] = [0'i32, 0, 0, 0, 0, 0, 0, 0, 8, 8,
    8, 8, 16, 16, 16, 21, 21, 24, 29, 34, 36]
    ## Q3 `log2` of each band's short-MDCT width.

  Log2FracTable*: array[24, uint8] = [0'u8, 8, 13, 16, 19, 21, 23,
    24, 26, 27, 28, 29, 30, 31, 32, 32, 33, 34, 34, 35, 36, 36,
    37, 37]
    ## Conservative `log2(n)` in 1/8 bits (intensity reservation).

proc bandEdge*(band: int): int32 =
  ## Cumulative short-MDCT bins below `band` (Table 55 column 0).
  if band < 0:
    raise decodeError("opus: CELT band out of range")
  for b in 0 ..< min(band, CeltNumBands):
    result += CeltTable55Bins[b][0].int32

proc bandWidth*(band: int): int32 =
  ## Short-MDCT bins of `band` (Table 55 column 0).
  if band < 0 or band >= CeltNumBands:
    raise decodeError("opus: CELT band out of range")
  CeltTable55Bins[band][0].int32

proc log2Frac*(n: int): uint8 =
  ## Intensity reservation cost for `n` coded bands.
  if n < 0 or n >= Log2FracTable.len:
    raise decodeError("opus: CELT band count out of range")
  Log2FracTable[n]

proc allocThresholds*(start, last, channels, lm, trim: int): tuple[
    thresh: array[21, int32]; tilt: array[21, int32]] =
  ## Per-band no-PVQ thresholds and trim tilt offsets.
  if lm < 0 or lm > 3:
    raise decodeError("opus: CELT LM out of range")
  if channels < 1 or channels > 2:
    raise decodeError("opus: CELT channel count out of range")
  let c = channels.int32
  for j in start ..< min(last, CeltNumBands):
    let w = bandWidth(j)
    result.thresh[j] = max(c shl BitRes,
      ((((3 * w) shl lm) shl BitRes) shr 4))
    result.tilt[j] = (c * w * (trim - 5 - lm).int32 *
      (last - j - 1).int32 * (1'i32 shl (lm + 3))) shr 6
    if (w shl lm) == 1:
      result.tilt[j] -= c shl BitRes

proc coarseAllocBounds*(start, last, channels, lm, trim: int;
    offsets: array[21, int32]; cap: array[21, int32];
    total: int32): tuple[lo, hi: int32] =
  ## Table 57 coarse bisection: highest `q` whose thresholded,
  ## capped allocation fits `total`.
  let c = channels.int32
  let (thresh, tilt) = allocThresholds(start, last, channels, lm, trim)
  let s0 = max(start, 0)
  let s1 = min(last, CeltNumBands)
  var lo = 1'i32
  var hi = NAllocVectors.int32 - 1
  while lo <= hi:
    var done = false
    var psum = 0'i32
    let mid = (lo + hi) shr 1
    for j in countdown(s1 - 1, s0):
      let n = bandWidth(j)
      var bits = (c * n * staticAllocCell(j, mid.int).int32) shl lm shr 2
      if bits > 0:
        bits = max(0'i32, bits + tilt[j])
      bits += offsets[j]
      if bits >= thresh[j] or done:
        done = true
        psum += min(bits, cap[j])
      elif bits >= c shl BitRes:
        psum += c shl BitRes
    if psum > total:
      hi = mid - 1
    else:
      lo = mid + 1
  (lo: lo - 1, hi: lo)

proc interpEndpoints*(start, last, channels, lm, trim: int;
    offsets: array[21, int32]; cap: array[21, int32];
    lo, hi: int32): tuple[bits1, bits2: array[21, int32];
    skipStart: int] =
  ## Per-band interpolation interval ends + skip-start band.
  let c = channels.int32
  let (_, tilt) = allocThresholds(start, last, channels, lm, trim)
  let s0 = max(start, 0)
  let s1 = min(last, CeltNumBands)
  var skipStart = s0
  for j in s0 ..< s1:
    let n = bandWidth(j)
    var b1 = (c * n * staticAllocCell(j, lo.int).int32) shl lm shr 2
    var b2 =
      if hi >= NAllocVectors: cap[j]
      else: (c * n * staticAllocCell(j, hi.int).int32) shl lm shr 2
    if b1 > 0:
      b1 = max(0'i32, b1 + tilt[j])
    if b2 > 0:
      b2 = max(0'i32, b2 + tilt[j])
    if lo > 0:
      b1 += offsets[j]
    b2 += offsets[j]
    if offsets[j] > 0:
      skipStart = j
    result.bits2[j] = max(0'i32, b2 - b1)
    result.bits1[j] = b1
  result.skipStart = skipStart
