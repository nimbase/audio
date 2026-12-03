## Opus range coder (RFC 6716 §4.1) — decode Step B.
##
## The shared entropy primitive behind both the SILK (§4.2) and CELT
## (§4.3) layers. Transcribed from the RFC prose and pseudocode
## equations; cross-checked against `oxideav-opus` behavior on the
## shared vectors (init invariant, `tell` identity, icdf/logp
## equivalence, LSB-first raw reads).
##
## Zero-copy: the decoder borrows the frame buffer (`base` + `bufLen`)
## and never allocates. The caller must keep the buffer alive for the
## decoder's lifetime. Corrupt input latches a sticky error flag and
## yields saturated values — only `AudioError` escapes, never a defect.

import std/bitops

const
  RngMin* = 1'u32 shl 23 ## Renormalization invariant: `rng > 2**23`.

proc satAdd(a, b: uint32): uint32 {.inline.} =
  let s = a.uint64 + b.uint64
  if s > 0xFFFFFFFF'u64: 0xFFFFFFFF'u32 else: s.uint32

proc satSub(a, b: uint32): uint32 {.inline.} =
  if a < b: 0'u32 else: a - b

proc satMul(a, b: uint32): uint32 {.inline.} =
  let p = a.uint64 * b.uint64
  if p > 0xFFFFFFFF'u64: 0xFFFFFFFF'u32 else: p.uint32

type
  OpusRangeDecoder* = object
    base: ptr UncheckedArray[uint8]
    bufLen: int
    fwd: int      ## Next byte for the range coder (advances forward).
    back: int     ## Raw bytes consumed, measured from the end.
    backAvail: uint32
    backWindow: uint32
    rem: uint32   ## Buffered LSB of the previous forward byte.
    rng: uint32
    val: uint32
    nbitsTotal: uint32
    nbitsRaw: uint32
    error: bool   ## Sticky corrupt-frame flag.

proc initOpusRangeDecoder*(data: openArray[uint8]): OpusRangeDecoder =
  ## Initializes over `data` per §4.1.1 (`rng = 128`,
  ## `val = 127 - (b0 >> 1)`, leftover bit buffered, then normalize).
  ## Borrows `data`; an empty buffer decodes as all-zero input.
  result.bufLen = data.len
  if data.len > 0:
    result.base = cast[ptr UncheckedArray[uint8]](unsafeAddr data[0])
    result.fwd = 1
  let b0 = if data.len > 0: data[0].uint32 else: 0'u32
  result.rem = b0 and 1
  result.rng = 128
  result.val = 127 - (b0 shr 1)
  # §4.1.6: `nbits_total` starts at 9 before renormalization completes.
  result.nbitsTotal = 9
  # Inline `normalize` (cannot call it before `result` is complete in
  # all paths; kept identical to the method below).
  while result.rng <= RngMin:
    let byte =
      if result.fwd < result.bufLen:
        let b = result.base[result.fwd].uint32
        inc result.fwd
        b
      else: 0'u32
    let sym = (result.rem shl 7) or (byte shr 1)
    result.rem = byte and 1
    result.rng = result.rng shl 8
    result.val = ((result.val shl 8) + (255'u32 - sym)) and 0x7FFFFFFF'u32
    result.nbitsTotal = result.nbitsTotal + 8

proc hasError*(d: OpusRangeDecoder): bool {.inline.} =
  d.error

proc shrinkBuffer*(d: var OpusRangeDecoder; newLen: int) =
  ## Reduces the buffer to its first `newLen` bytes (§4.5.1.3: Hybrid
  ## redundant-CELT tail split). Impossible shrinks latch the error.
  if newLen < 0 or newLen > d.bufLen or d.fwd > newLen or d.back != 0:
    d.error = true
    return
  d.bufLen = newLen

proc rangeSize*(d: OpusRangeDecoder): uint32 {.inline.} =
  ## Current `rng` (carried as the next frame's folding-noise LCG seed).
  d.rng

proc ilog(d: OpusRangeDecoder): uint32 {.inline.} =
  ## Position of the top set bit of `rng`, counting from 1 (always
  ## >= 24 by the renormalization invariant).
  32'u32 - countLeadingZeroBits(d.rng).uint32

proc tell*(d: OpusRangeDecoder): uint32 {.inline.} =
  ## Whole bits consumed (§4.1.6.1): `nbits_total - ilog(rng) + raw`.
  satAdd(satSub(d.nbitsTotal, d.ilog()), d.nbitsRaw)

proc tellFrac*(d: OpusRangeDecoder): uint32 =
  ## 1/8th-bit-precision budget (§4.1.6.2). By construction
  ## `tell() == ceil(tellFrac() / 8)`.
  let lg0 = d.ilog()
  var rQ15 = d.rng shr (lg0 - 16)
  var lgFrac = lg0
  for _ in 0 ..< 3:
    rQ15 = (rQ15 * rQ15) shr 15
    let bit = rQ15 shr 16
    lgFrac = 2 * lgFrac + bit
    if bit == 1:
      rQ15 = rQ15 shr 1
  satAdd(satSub(satMul(d.nbitsTotal, 8), lgFrac),
    satMul(d.nbitsRaw, 8))

proc normalize(d: var OpusRangeDecoder) {.inline.} =
  ## `ec_dec_normalize` (§4.1.2.1): shift in fresh bytes until
  ## `rng > 2**23`, buffering each byte's LSB for the next round.
  while d.rng <= RngMin:
    let byte =
      if d.fwd < d.bufLen:
        let b = d.base[d.fwd].uint32
        inc d.fwd
        b
      else: 0'u32
    let sym = (d.rem shl 7) or (byte shr 1)
    d.rem = byte and 1
    d.rng = d.rng shl 8
    d.val = ((d.val shl 8) + (255'u32 - sym)) and 0x7FFFFFFF'u32
    d.nbitsTotal = satAdd(d.nbitsTotal, 8)

proc decodeSym(d: var OpusRangeDecoder; ft: uint32): uint32 {.inline.} =
  ## `ec_decode(ft)` core: `fs = ft - min(val / (rng / ft) + 1, ft)`.
  let s = d.rng div ft
  let approx = d.val div s + 1
  ft - min(approx, ft)

proc updateSym(d: var OpusRangeDecoder; fl, fh, ft: uint32) {.inline.} =
  ## `ec_dec_update(fl, fh, ft)` core: narrow to `[fl, fh)`, renormalize.
  let s = d.rng div ft
  d.val -= s * (ft - fh)
  if fl > 0:
    d.rng = s * (fh - fl)
  else:
    d.rng -= s * (ft - fh)
  d.normalize()

proc decBitLogp*(d: var OpusRangeDecoder; logp: uint32): uint32 =
  ## One binary symbol with P(1) = 2^-logp (§4.1.3.2).
  if logp > 31:
    d.error = true
    return 0
  let r = d.rng
  let v = d.val
  let s = r shr logp
  if v < s:
    d.rng = s
    d.normalize()
    1
  else:
    d.val = v - s
    d.rng = r - s
    d.normalize()
    0

proc decBits*(d: var OpusRangeDecoder; bits: uint32): uint32 =
  ## `bits` raw bits, LSB-first from the end of the frame (§4.1.4).
  ## Zero-extends past the frame end; `bits > 32` latches the error.
  if bits == 0:
    return 0
  if bits > 32:
    d.error = true
    return 0
  var window = d.backWindow.uint64
  var avail = d.backAvail
  while avail < bits:
    let byte =
      if d.back < d.bufLen:
        d.base[d.bufLen - 1 - d.back]
      else: 0'u8
    inc d.back
    window = window or (byte.uint64 shl avail)
    avail += 8
  let mask =
    if bits >= 32: 0xFFFFFFFF'u64
    else: (1'u64 shl bits) - 1
  result = (window and mask).uint32
  d.backWindow = (window shr bits).uint32
  d.backAvail = avail - bits
  d.nbitsRaw += bits

proc decUint*(d: var OpusRangeDecoder; ft: uint32): uint32 =
  ## Uniform value in `0 ..< ft` (§4.1.5). `ft <= 1` is the constant 0
  ## with no consumption; overshoot saturates to `ft - 1` and latches.
  if ft <= 1:
    return 0
  let ftb = 32'u32 - countLeadingZeroBits(ft - 1).uint32
  if ftb <= 8:
    let t = d.decodeSym(ft)
    d.updateSym(t, t + 1, ft)
    t
  else:
    let split = ftb - 8
    let topFt = ((ft - 1) shr split) + 1
    let tHi = d.decodeSym(topFt)
    d.updateSym(tHi, tHi + 1, topFt)
    let tLo = d.decBits(split)
    let t = (tHi shl split) or tLo
    if t >= ft:
      d.error = true
      ft - 1
    else: t

proc decodeBin*(d: var OpusRangeDecoder; ftb: uint32): uint32 =
  ## `ec_decode_bin` (§4.1.3.1): symbol proxy for `ft = 1<<ftb`.
  if ftb >= 32:
    d.error = true
    return 0
  let s = d.rng shr ftb
  if s == 0:
    return 0 # Unreachable while the invariant holds; saturate.
  let ft = 1'u32 shl ftb
  ft - min(d.val div s + 1, ft)

proc decIcdf*(d: var OpusRangeDecoder; icdf: openArray[uint8];
    ftb: uint32): uint32 =
  ## Symbol via inverse-CDF table (§4.1.3.3). `icdf[k] = ft - fh[k]`,
  ## terminated by 0. Missing terminator latches the error, returns 0.
  if ftb >= 32:
    d.error = true
    return 0
  let s = d.rng shr ftb
  var t = d.rng
  for k in 0 ..< icdf.len:
    let next =
      if s == 0 or icdf[k] == 0: 0'u32
      else:
        let p = s.uint64 * icdf[k].uint64
        if p > 0xFFFFFFFF'u64: 0xFFFFFFFF'u32 else: p.uint32
    # Note: `icdf[k] == 0` (terminator) forces `next = 0 <= val`, so
    # the terminator always matches — exactly the RFC's implicit
    # `fh[last] == ft` row.
    if d.val >= next:
      d.val -= next
      d.rng = t - next
      d.normalize()
      return k.uint32
    t = next
  d.error = true
  0

proc ecDecode*(d: var OpusRangeDecoder; ft: uint32): uint32 =
  ## `ec_decode(ft)` (§4.1.2): the symbol proxy for a run-time frequency
  ## model. `ft == 0` latches the error and returns 0.
  if ft == 0:
    d.error = true
    return 0
  d.decodeSym(ft)

proc ecDecUpdate*(d: var OpusRangeDecoder; fl, fh, ft: uint32) =
  ## `ec_dec_update(fl, fh, ft)` (§4.1.2): narrow + renormalize.
  ## Malformed tuples latch the error and leave state unchanged.
  if ft == 0 or fh > ft or fl >= fh:
    d.error = true
    return
  d.updateSym(fl, fh, ft)
