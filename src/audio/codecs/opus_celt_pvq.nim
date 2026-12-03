## Opus CELT PVQ helpers — RFC 6716 §4.3.4 (tables + integer core).
##
## Small transcriptions for the shape layer: the Q14 `2^(i/8)` table,
## Hadamard order rows, collapse-mask interleave tables, the folding
## LCG, Q15 `frac_mul16`, `ec_ilog`, the bit-exact `cos`/`log2tan`
## approximations, and the `haar1` + Hadamard (de)interleave float
## kernels. Pure; only `AudioError` escapes (index gates).

import std/bitops
import std/math
import ./opus_range
import ./../errors

const
  Exp2Table8*: array[8, int32] = [16384'i32, 17866, 19483, 21247,
    23170, 25267, 27554, 30048]
    ## Q14 `2^(i/8)` for `i = 0..8`.

  OrderyTable*: array[30, int] = [1, 0,
    3, 0, 2, 1,
    7, 0, 4, 3, 6, 1, 5, 2,
    15, 0, 8, 7, 12, 3, 11, 4, 14, 1, 9, 6, 13, 2, 10, 5]
    ## Hadamard rows for strides 2/4/8/16, packed back-to-back.

  BitInterleaveTable*: array[16, uint32] = [0'u32, 1, 1, 1, 2, 3,
    3, 3, 2, 3, 3, 3, 2, 3, 3, 3]

  BitDeinterleaveTable*: array[16, uint32] = [0x00'u32, 0x03, 0x0C,
    0x0F, 0x30, 0x33, 0x3C, 0x3F, 0xC0, 0xC3, 0xCC, 0xCF, 0xF0,
    0xF3, 0xFC, 0xFF]

proc celtLcgRand*(seed: uint32): uint32 {.inline.} =
  ## §4.3.4/§4.3.5 folding-noise LCG.
  seed * 1_664_525'u32 + 1_013_904_223'u32

proc fracMul16*(a, b: int32): int32 {.inline.} =
  ## Q15 multiply with rounding.
  ((16384 + a * b) shr 15).int32

proc ecIlog*(x: uint32): int32 {.inline.} =
  ## MSB position counting from 1 (`ecIlog(0) = 0`).
  if x == 0: 0
  else: (32 - countLeadingZeroBits(x)).int32

proc bitexactCos*(x: int32): int32 =
  ## Q14 angle → Q15 cosine over `x in (0, 16384)`.
  let tmp = (4096 + x * x) shr 13
  var x2 = tmp
  x2 = (32767 - x2) + fracMul16(x2,
    -7651 + fracMul16(x2, 8277 + fracMul16(-626, x2)))
  1 + x2

proc bitexactLog2tan*(isin, icos: int32): int32 =
  ## Bit-exact `log2(tan)` for the mid/side bit split.
  let lc = ecIlog(icos.uint32)
  let ls = ecIlog(isin.uint32)
  let icosN = icos shl (15 - lc)
  let isinN = isin shl (15 - ls)
  (ls - lc) * (1'i32 shl 11) +
    fracMul16(isinN, fracMul16(isinN, -2597) + 7932) -
    fracMul16(icosN, fracMul16(icosN, -2597) + 7932)

proc haar1*(x: var openArray[float64]; n0, stride: int) =
  ## Orthonormal Haar butterfly (`1/sqrt(2)` scaling).
  const InvSqrt2 = 0.7071067811865476
  let h = n0 shr 1
  for i in 0 ..< stride:
    for j in 0 ..< h:
      let a = InvSqrt2 * x[stride * 2 * j + i]
      let b = InvSqrt2 * x[stride * (2 * j + 1) + i]
      x[stride * 2 * j + i] = a + b
      x[stride * (2 * j + 1) + i] = a - b

proc deinterleaveHadamard*(x: var openArray[float64]; n0, stride: int;
    hadamard: bool) =
  ## Short-block de-interleave into time order (+ Hadamard reorder).
  let n = n0 * stride
  var tmp = newSeq[float64](n)
  if hadamard:
    let base = stride - 2
    for i in 0 ..< stride:
      for j in 0 ..< n0:
        tmp[OrderyTable[base + i] * n0 + j] = x[j * stride + i]
  else:
    for i in 0 ..< stride:
      for j in 0 ..< n0:
        tmp[i * n0 + j] = x[j * stride + i]
  for k in 0 ..< n:
    x[k] = tmp[k]

proc interleaveHadamard*(x: var openArray[float64]; n0, stride: int;
    hadamard: bool) =
  ## Inverse of `deinterleaveHadamard`.
  let n = n0 * stride
  var tmp = newSeq[float64](n)
  if hadamard:
    let base = stride - 2
    for i in 0 ..< stride:
      for j in 0 ..< n0:
        tmp[j * stride + i] = x[OrderyTable[base + i] * n0 + j]
  else:
    for i in 0 ..< stride:
      for j in 0 ..< n0:
        tmp[j * stride + i] = x[i * n0 + j]
  for k in 0 ..< n:
    x[k] = tmp[k]

const
  PvqVNMax* = 352'u32
  PvqVKMax* = 4096'u32
  PvqVMax* = 0xFFFFFFFF'u64

var pvqCodebookCache: seq[seq[uint32]] = @[]
var pvqCodebookReady = false

proc buildPvqCodebook() =
  ## Fills `pvqCodebookCache` row by row from the §4.3.4.2 recurrence
  ## (`V(N,0) = 1`; `V(N,K) = V(N-1,K) + V(N,K-1) + V(N-1,K-1)`),
  ## stopping each row at the first value past `2^32 - 1`.
  pvqCodebookCache = @[]
  pvqCodebookCache.add(@[1'u32])
  for n in 1 .. PvqVNMax.int:
    var row: seq[uint32] = @[1'u32]
    let prev = pvqCodebookCache[n - 1]
    let prevAt = proc(k: int): uint64 =
      if n == 1:
        (if k == 0: 1'u64 else: 0'u64)
      elif k < prev.len: prev[k].uint64
      else: raise newException(ValueError, "past row end")
    var k = 1
    while k <= PvqVKMax.int:
      var up, diag: uint64
      try:
        up = prevAt(k)
        diag = prevAt(k - 1)
      except ValueError:
        break
      let v = up + row[k - 1].uint64 + diag
      if v > PvqVMax:
        break
      row.add(v.uint32)
      inc k
    pvqCodebookCache.add(row)
  pvqCodebookReady = true

proc pvqCodebookSize*(n, k: uint32): uint32 =
  ## `V(N, K)` lattice-point count (§4.3.4.2).
  if n > PvqVNMax:
    raise decodeError("opus: PVQ dimension out of range")
  if k > PvqVKMax:
    raise decodeError("opus: PVQ pulse count out of range")
  if k == 0:
    return 1
  if n == 0:
    return 0
  if not pvqCodebookReady:
    buildPvqCodebook()
  let row = pvqCodebookCache[n.int]
  if k.int >= row.len:
    raise decodeError("opus: PVQ codebook size overflows uint range")
  row[k.int]

proc decodePvqVector*(n, k, index: uint32): seq[int32] =
  ## §4.3.4.2 five-step index → signed pulse vector recovery.
  let size = pvqCodebookSize(n, k)
  if index >= size:
    raise decodeError("opus: PVQ index out of range")
  result = newSeq[int32](n.int)
  if n == 0:
    return
  var iv = index.uint64
  var kCur = k
  for j in 0'u32 ..< n:
    let vLower = pvqCodebookSize(n - j - 1, kCur).uint64
    let vUpper = pvqCodebookSize(n - j, kCur).uint64
    var p = (vLower + vUpper) div 2
    let sgn: int32 =
      if iv < p: 1
      else:
        iv -= p
        -1
    let k0 = kCur
    p -= vLower
    while p > iv:
      dec kCur
      p -= pvqCodebookSize(n - j - 1, kCur).uint64
    result[j.int] = sgn * (k0 - kCur).int32
    iv -= p

proc pvqL1Norm*(x: openArray[int32]): uint64 =
  ## `sum |X[j]|`; conforming codewords satisfy `== K`.
  for v in x:
    result += abs(v.int64).uint64

proc pvqL2NormSquared*(x: openArray[int32]): uint64 =
  ## `sum X[j]^2` (caller applies `1/sqrt`).
  for v in x:
    result += (v.int64 * v.int64).uint64

proc extractCollapseMask*(iy: openArray[int32]; blocks: int): uint32 =
  ## Collapse mask: bit `i` set when block `i` holds a nonzero entry
  ## (`blocks <= 1` always yields 1).
  if blocks <= 1:
    return 1
  let n0 = iy.len div blocks
  for i in 0 ..< blocks:
    for j in 0 ..< n0:
      if iy[i * n0 + j] != 0:
        result = result or (1'u32 shl i)
        break

proc renormaliseVector*(x: var openArray[float64]; gain: float64) =
  ## Scales `x` to L2 norm `gain`.
  var e = 1e-15
  for v in x:
    e += v * v
  let g = gain / sqrt(e)
  for v in x.mitems:
    v *= g

proc stereoMerge*(x, y: var openArray[float64]; mid: float64) =
  ## Decode-side mid/side merge (in place: `x` → left, `y` → right).
  var xp = 0.0
  var side = 0.0
  for k in 0 ..< min(x.len, y.len):
    xp += x[k] * y[k]
    side += y[k] * y[k]
  xp *= mid
  let el = mid * mid + side - 2 * xp
  let er = mid * mid + side + 2 * xp
  if er < 6e-4 or el < 6e-4:
    for k in 0 ..< min(x.len, y.len):
      y[k] = x[k]
    return
  let lgain = 1.0 / sqrt(el)
  let rgain = 1.0 / sqrt(er)
  for k in 0 ..< min(x.len, y.len):
    let l = mid * x[k]
    let r = y[k]
    x[k] = lgain * (l - r)
    y[k] = rgain * (l + r)

proc expRotation1*(x: var openArray[float64]; stride: int; c, s: float64) =
  ## One spreading-rotation sweep (forward pairing then the trailing
  ## element pass).
  let n = x.len
  if n < 2 * stride:
    return
  for i in 0 ..< n - stride:
    let x1 = x[i]
    let x2 = x[i + stride]
    x[i + stride] = c * x2 + s * x1
    x[i] = c * x1 - s * x2
  var i = n - 2 * stride - 1
  while i >= 0:
    let x1 = x[i]
    let x2 = x[i + stride]
    x[i + stride] = c * x2 + s * x1
    x[i] = c * x1 - s * x2
    dec i

proc expRotation*(x: var openArray[float64]; dir, stride, k: int;
    spread: uint8) =
  ## §4.3.4.3 spreading rotation; `dir = -1` is the decode direction.
  const SpreadFactor = [15'i32, 10, 5]
  let n = x.len
  if 2 * k >= n or spread == 0:
    return
  let factor = SpreadFactor[spread.int - 1]
  let gain = n.float64 / (n.float64 + (factor * k.int32).float64)
  let theta = 0.5 * gain * gain
  let c = cos(0.5 * PI * theta)
  let s = cos(0.5 * PI * (1.0 - theta))
  var stride2 = 0
  if n >= 8 * stride:
    stride2 = 1
    while (stride2 * stride2 + stride2) * stride + (stride shr 2) < n:
      inc stride2
  let sub = n div stride
  for i in 0 ..< stride:
    let a = i * sub
    let b = (i + 1) * sub
    if dir < 0:
      if stride2 != 0:
        expRotation1(x.toOpenArray(a, b - 1), stride2, s, c)
      expRotation1(x.toOpenArray(a, b - 1), 1, c, s)
    else:
      expRotation1(x.toOpenArray(a, b - 1), 1, c, -s)
      if stride2 != 0:
        expRotation1(x.toOpenArray(a, b - 1), stride2, s, -c)

proc algUnquant*(d: var OpusRangeDecoder; x: var openArray[float64];
    k: int32; spread: uint8; blocks: int; gain: float64): uint32 =
  ## §4.3.4.2 leaf-band PVQ decode into `x` at L2 norm `gain`;
  ## returns the collapse mask.
  let n = x.len
  if k <= 0 or n <= 1:
    raise decodeError("opus: PVQ leaf needs pulses and dimensions")
  let ft = pvqCodebookSize(n.uint32, k.uint32)
  let index = d.decUint(ft)
  if d.hasError():
    raise decodeError("opus: corrupt PVQ codeword")
  let vec = decodePvqVector(n.uint32, k.uint32, index)
  var ryy = 0.0
  for v in vec:
    ryy += (v.float64) * (v.float64)
  let g = gain / sqrt(max(ryy, 1e-15))
  for i in 0 ..< n:
    x[i] = g * vec[i].float64
  expRotation(x, -1, 1, k.int, spread)
  extractCollapseMask(vec, blocks)
