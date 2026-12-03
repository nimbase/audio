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
import ./opus_celt_pvq
import ./opus_range
import ./../errors

const
  BitRes* = 3
  NAllocVectors* = 11
  AllocSteps* = 6
  FineOffset* = 21
  MaxFineBits* = 8

  CacheIndexLen* = 105
  CacheBitsLen* = 392
  CacheIndexSentinel* = -1'i16
  CacheMaxPulses* = 40'u8

  CacheIndex50*: array[105, int16] = [
    -1'i16, -1, -1, -1, -1, -1, -1, -1, 0, 0, 0, 0, 41, 41, 41, 82, 82, 123, 164, 200, 222,
    0, 0, 0, 0, 0, 0, 0, 0, 41, 41, 41, 41, 123, 123, 123, 164, 164, 240, 266, 283, 295,
    41, 41, 41, 41, 41, 41, 41, 41, 123, 123, 123, 123, 240, 240, 240, 266, 266, 305, 318, 328, 336,
    123, 123, 123, 123, 123, 123, 123, 123, 240, 240, 240, 240, 305, 305, 305, 318, 318, 343, 351, 358, 364,
    240, 240, 240, 240, 240, 240, 240, 240, 305, 305, 305, 305, 343, 343, 343, 351, 351, 370, 376, 382, 387]

  CacheBits50*: array[392, uint8] = [
    40'u8, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7,
    7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 40, 15, 23, 28, 31, 34, 36, 38, 39, 41, 42, 43, 44, 45, 46, 47,
    47, 49, 50, 51, 52, 53, 54, 55, 55, 57, 58, 59, 60, 61, 62, 63, 63, 65, 66, 67, 68, 69, 70, 71,
    71, 40, 20, 33, 41, 48, 53, 57, 61, 64, 66, 69, 71, 73, 75, 76, 78, 80, 82, 85, 87, 89, 91, 92,
    94, 96, 98, 101, 103, 105, 107, 108, 110, 112, 114, 117, 119, 121, 123, 124, 126, 128, 40, 23,
    39, 51, 60, 67, 73, 79, 83, 87, 91, 94, 97, 100, 102, 105, 107, 111, 115, 118, 121, 124, 126,
    129, 131, 135, 139, 142, 145, 148, 150, 153, 155, 159, 163, 166, 169, 172, 174, 177, 179, 35,
    28, 49, 65, 78, 89, 99, 107, 114, 120, 126, 132, 136, 141, 145, 149, 153, 159, 165, 171, 176,
    180, 185, 189, 192, 199, 205, 211, 216, 220, 225, 229, 232, 239, 245, 251, 21, 33, 58, 79, 97,
    112, 125, 137, 148, 157, 166, 174, 182, 189, 195, 201, 207, 217, 227, 235, 243, 251, 17, 35,
    63, 86, 106, 123, 139, 152, 165, 177, 187, 197, 206, 214, 222, 230, 237, 250, 25, 31, 55, 75,
    91, 105, 117, 128, 138, 146, 154, 161, 168, 174, 180, 185, 190, 200, 208, 215, 222, 229, 235,
    240, 245, 255, 16, 36, 65, 89, 110, 128, 144, 159, 173, 185, 196, 207, 217, 226, 234, 242, 250,
    11, 41, 74, 103, 128, 151, 172, 191, 209, 225, 241, 255, 9, 43, 79, 110, 138, 163, 186, 207,
    227, 246, 12, 39, 71, 99, 123, 144, 164, 182, 198, 214, 228, 241, 253, 9, 44, 81, 113, 142,
    168, 192, 214, 235, 255, 7, 49, 90, 127, 160, 191, 220, 247, 6, 51, 95, 134, 170, 203, 234, 7,
    47, 87, 123, 155, 184, 212, 237, 6, 52, 97, 137, 174, 208, 240, 5, 57, 106, 151, 192, 231, 5,
    59, 111, 158, 202, 243, 5, 55, 103, 147, 187, 224, 5, 60, 113, 161, 206, 248, 4, 65, 122, 175,
    224, 4, 67, 127, 182, 234]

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

proc cacheRun*(band, lm: int): seq[uint8] =
  ## Cost-curve run `[maxK, qbits[1..maxK]]` for (`band`, `lm`);
  ## empty for sentinel tuples.
  if band < 0 or band >= CeltNumBands or lm < -1 or lm > 3:
    return @[]
  let off = CacheIndex50[(lm + 1) * CeltNumBands + band]
  if off < 0:
    return @[]
  let o = off.int
  let maxK = CacheBits50[o].int
  @(CacheBits50.toOpenArray(o, o + maxK))

proc bits2pulses*(band, lm: int; bits: int32): int32 =
  ## Pseudo-pulse count whose cached cost best matches `bits`.
  let cache = cacheRun(band, lm)
  if cache.len == 0:
    return 0
  var lo = 0'i32
  var hi = cache[0].int32
  let b = bits - 1
  for _ in 0 ..< 6:
    let mid = (lo + hi + 1) shr 1
    if cache[mid].int32 >= b:
      hi = mid
    else:
      lo = mid
  let loCost = if lo == 0: -1'i32 else: cache[lo].int32
  if b - loCost <= cache[hi].int32 - b: lo else: hi

proc pulses2bits*(band, lm: int; pulses: int32): int32 =
  ## Cached cost of `pulses` pseudo-pulses (0 is free).
  let cache = cacheRun(band, lm)
  if pulses == 0 or cache.len == 0:
    0
  else:
    cache[pulses].int32 + 1

proc getPulses*(i: int32): int32 =
  ## Pseudo-pulse → pulse-count expansion.
  if i < 8: i
  else: (8 + (i and 7)) shl ((i shr 3) - 1)

proc computeQn*(n, b, offset, pulseCap: int32; stereo: bool): int32 =
  ## Split-angle quantization levels for the given budget.
  var n2 = 2 * n - 1
  if stereo and n == 2:
    n2 -= 1
  var qb = (b + n2 * offset) div n2
  qb = min(qb, b - pulseCap - (4 shl BitRes))
  qb = min(qb, 8 shl BitRes)
  if qb < (1 shl BitRes) shr 1:
    1
  else:
    let qn = (Exp2Table8[qb and 0x7] shr (14 - (qb shr BitRes)) + 1) shr 1 shl 1
    qn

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
