## Opus CELT PVQ helpers — RFC 6716 §4.3.4 (tables + integer core).
##
## Small transcriptions for the shape layer: the Q14 `2^(i/8)` table,
## Hadamard order rows, collapse-mask interleave tables, the folding
## LCG, Q15 `frac_mul16`, `ec_ilog`, the bit-exact `cos`/`log2tan`
## approximations, and the `haar1` + Hadamard (de)interleave float
## kernels. Pure; only `AudioError` escapes (index gates).

import std/bitops
import std/math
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
