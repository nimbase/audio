## Opus CELT rate allocation — RFC 6716 §4.3.3.
##
## Exact integer arithmetic in 1/8-bit units (`BITRES = 3`): per-band
## no-PVQ thresholds, trim tilt offsets, the Table 57 coarse quality
## bisection (`lo`/`hi`), interpolation endpoints (`bits1`/`bits2` +
## skip-start), and the interpolation tail (fraction bisection, skip
## loop, intensity/dual decode, remaining spread, fine/PVQ split with
## balance). Only `AudioError` escapes.

import ./opus_celt_layout
import ./opus_celt_alloc
import ./opus_range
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
type
  RateAllocation* = object
    ## §4.3.3 allocation result for the coded range.
    codedBands*: int
    pvqBits*: array[21, int32]
    fineBits*: array[21, int32]
    finePriority*: array[21, bool]
    intensity*: int
    dualStereo*: bool
    balance*: int32

proc interpTail*(d: var OpusRangeDecoder; start, last, channels,
    lm: int; bits1, bits2: array[21, int32];
    thresh: array[21, int32]; cap: array[21, int32];
    total: int32; skipStart: int): RateAllocation =
  ## Interpolation fraction bisection, skip loop, intensity/dual
  ## decode, remaining-bit spread, and the fine/PVQ split with
  ## balance carry. `total` is the 1/8-bit budget entering this tail.
  let s0 = max(start, 0)
  let s1 = min(last, CeltNumBands)
  let c = channels.int32
  let stereo = if c > 1: 1'i32 else: 0'i32
  let allocFloor = c shl BitRes
  let logM = (lm.int32) shl BitRes
  # Skip / intensity / dual-stereo reservations against the frame
  # budget (the bisection and skip loop run on the reduced total).
  var codedBands = s1
  var skipRsv: int32 =
    if total >= 1'i32 shl BitRes: 1'i32 shl BitRes else: 0
  var intensityRsv: int32 = 0
  var dualRsv: int32 = 0
  var tot = total - skipRsv
  if c == 2:
    intensityRsv = log2Frac(s1 - s0).int32
    if intensityRsv > tot:
      intensityRsv = 0
    else:
      tot -= intensityRsv
      dualRsv =
        if tot >= 1'i32 shl BitRes: 1'i32 shl BitRes else: 0
      tot -= dualRsv
  # Fine-grained bisection of the interpolation fraction.
  var loFrac = 0'i32
  var hiFrac = 1'i32 shl AllocSteps
  for _ in 0 ..< AllocSteps:
    let mid = (loFrac + hiFrac) shr 1
    var psum = 0'i32
    var done = false
    for j in countdown(s1 - 1, s0):
      let tmp = bits1[j] + ((mid * bits2[j]) shr AllocSteps.int32)
      if tmp >= thresh[j] or done:
        done = true
        psum += min(tmp, cap[j])
      elif tmp >= allocFloor:
        psum += allocFloor
    if psum > tot:
      hiFrac = mid
    else:
      loFrac = mid
  var psum = 0'i32
  var done = false
  var bits: array[21, int32]
  for j in countdown(s1 - 1, s0):
    var tmp = bits1[j] + ((loFrac * bits2[j]) shr AllocSteps.int32)
    if tmp < thresh[j] and not done:
      tmp = if tmp >= allocFloor: allocFloor else: 0
    else:
      done = true
    tmp = min(tmp, cap[j])
    bits[j] = tmp
    psum += tmp
  # Skip loop, working backwards from the end.
  codedBands = s1
  while true:
    let j = codedBands - 1
    if j <= skipStart:
      tot += skipRsv
      break
    var left = tot - psum
    let codedWidth = bandEdge(codedBands) - bandEdge(s0)
    let percoeff = left div codedWidth
    left -= codedWidth * percoeff
    let rem = max(0'i32, left - (bandEdge(j) - bandEdge(s0)))
    let bandBins = bandEdge(codedBands) - bandEdge(j)
    var bandBits = bits[j] + percoeff * bandBins + rem
    if bandBits >= max(thresh[j], allocFloor + (1'i32 shl BitRes)):
      if d.decBitLogp(1) == 1:
        break
      psum += 1'i32 shl BitRes
      bandBits -= 1'i32 shl BitRes
    psum -= bits[j] + intensityRsv
    if intensityRsv > 0:
      intensityRsv = log2Frac(j - s0).int32
    psum += intensityRsv
    if bandBits >= allocFloor:
      psum += allocFloor
      bits[j] = allocFloor
    else:
      bits[j] = 0
    dec codedBands
  # Intensity / dual-stereo parameters.
  var intensity = 0
  if intensityRsv > 0:
    intensity = s0 + d.decUint((codedBands + 1 - s0).uint32).int
  if intensity <= s0:
    tot += dualRsv
    dualRsv = 0
  let dualStereo = dualRsv > 0 and d.decBitLogp(1) == 1
  if d.hasError():
    raise decodeError("opus: corrupt CELT allocation")
  # Spread the remaining bits across the coded bands.
  var left = tot - psum
  let codedWidth = bandEdge(codedBands) - bandEdge(s0)
  let percoeff = left div codedWidth
  left -= codedWidth * percoeff
  for j in s0 ..< codedBands:
    bits[j] += percoeff * bandWidth(j)
  for j in s0 ..< codedBands:
    let tmp = min(left, bandWidth(j))
    bits[j] += tmp
    left -= tmp
  # Fine/PVQ split with balance carry.
  var ebits: array[21, int32]
  var prio: array[21, bool]
  var balance = 0'i32
  for j in s0 ..< codedBands:
    let n0 = bandWidth(j)
    let n = n0 shl lm
    bits[j] += balance
    var excess: int32
    if n > 1:
      excess = max(0'i32, bits[j] - cap[j])
      bits[j] -= excess
      let den = c * n +
        (if c == 2 and n > 2 and not dualStereo and
          j < intensity: 1 else: 0)
      let nclogN = den * (LogN400[j] + logM)
      var offset = (nclogN shr 1) - den * FineOffset.int32
      if n == 2:
        offset += (den shl BitRes) shr 2
      if bits[j] + offset < (den * 2) shl BitRes:
        offset += nclogN shr 2
      elif bits[j] + offset < (den * 3) shl BitRes:
        offset += nclogN shr 3
      ebits[j] = max(0'i32, (bits[j] + offset +
        (den shl (BitRes - 1))) div (den shl BitRes))
      if c * ebits[j] > bits[j] shr BitRes:
        ebits[j] = bits[j] shr stereo shr BitRes
      ebits[j] = min(ebits[j], MaxFineBits.int32)
      prio[j] = ebits[j] * (den shl BitRes) >= bits[j] + offset
      bits[j] -= (c * ebits[j]) shl BitRes
    else:
      excess = max(0'i32, bits[j] - (c shl BitRes))
      bits[j] -= excess
      ebits[j] = 0
      prio[j] = true
    if excess > 0:
      let extraFine = min(excess shr (stereo + BitRes.int32),
        MaxFineBits.int32 - ebits[j])
      ebits[j] += extraFine
      let extraBits = (extraFine * c) shl BitRes
      prio[j] = extraBits >= excess - balance
      excess -= extraBits
    balance = excess
  for j in codedBands ..< s1:
    ebits[j] = bits[j] shr stereo shr BitRes
    bits[j] = 0
    prio[j] = ebits[j] < 1
  if d.hasError():
    raise decodeError("opus: corrupt CELT allocation")
  RateAllocation(codedBands: codedBands, pvqBits: bits,
    fineBits: ebits, finePriority: prio, intensity: intensity,
    dualStereo: dualStereo, balance: balance)
