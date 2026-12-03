## Opus CELT band split recursion — RFC 6716 §4.3.4 (quant_band).
##
## Recursive mid/side or half-band splitting down to PVQ leaves:
## mono level-0 TF reorganization (recombine + time-divide +
## Hadamard de-interleave), cache-run split, itheta angle decode
## (step/uniform/triangular PDFs, N=2 stereo orthogonal trick),
## mid/side recursion with rebalancing, stereo resynthesis, the
## no-split leaf path (PVQ / folding / noise + renormalise), and
## the level-0 mono inverse tail. Only `AudioError` escapes.

import std/math
import ./opus_celt_layout
import ./opus_celt_rate
import ./opus_celt_pvq
import ./opus_range
import ./../errors

type
  QuantBandCtx* = object
    ## Running band-decode state (range decoder threaded separately).
    remainingBits*: int32
    intensity*: int
    spread*: uint8
    seed*: uint32

proc isqrt32*(v: uint32): uint32 {.inline.} =
  ## Integer square root (floor).
  v.float64.sqrt.uint32

proc pulseCap*(band, lm: int): int32 =
  ## `LOG_N_400[band] + lm * 8` pulse-cap curve point.
  LogN400[band] + (lm.int32 shl BitRes)

proc quantBand*(ctx: var QuantBandCtx; d: var OpusRangeDecoder;
    band: int; x: var openArray[float64]; y: var openArray[float64];
    stereo: bool; b: int32; blocks: int; tfChange: int;
    lowband: openArray[float64]; hasLowband: bool; lm: int;
    lowbandOut: var openArray[float64]; hasLowbandOut: bool;
    level: int; gain: float64; fill: uint32): uint32 =
  ## Decodes one band into `x` (and `y` when stereo); returns the
  ## collapse mask.
  let n0 = x.len
  var n = n0
  var nB = n div blocks
  let longBlocks = blocks == 1
  var blocksV = blocks
  var tfC = tfChange
  var lmV = lm
  var bV = b
  var b0 = blocks
  var timeDivide = 0
  var recombine = 0
  var inv = false
  var cm: uint32
  var fillV = fill
  # Local lowband copy (transforms must not alias the caller buffer).
  var lowbandLocal: seq[float64] = @[]
  var hasLocal = false
  if hasLowband:
    lowbandLocal = @(lowband.toOpenArray(0, lowband.len - 1))
    hasLocal = true
  if n == 1:
    if ctx.remainingBits >= 1 shl BitRes:
      let s = d.decBits(1)
      ctx.remainingBits -= 1 shl BitRes
      x[0] = if s == 1: -1.0 else: 1.0
    else:
      x[0] = 1.0
    if stereo:
      if ctx.remainingBits >= 1 shl BitRes:
        let s = d.decBits(1)
        ctx.remainingBits -= 1 shl BitRes
        y[0] = if s == 1: -1.0 else: 1.0
      else:
        y[0] = 1.0
    if hasLowbandOut:
      lowbandOut[0] = x[0]
    return 1
  if not stereo and level == 0:
    if tfC > 0:
      recombine = tfC
    for k in 0 ..< recombine:
      if hasLocal:
        haar1(lowbandLocal, n shr k, 1 shl k)
      fillV = BitInterleaveTable[fillV and 0xF] or
        (BitInterleaveTable[(fillV shr 4) and 0xF] shl 2)
    blocksV = blocksV shr recombine
    nB = nB shl recombine
    while (nB and 1) == 0 and tfC < 0:
      if hasLocal:
        haar1(lowbandLocal, nB, blocksV)
      fillV = fillV or (fillV shl blocksV)
      blocksV = blocksV shl 1
      nB = nB shr 1
      inc timeDivide
      inc tfC
    b0 = blocksV
    let nB0 = nB
    if b0 > 1 and hasLocal:
      deinterleaveHadamard(lowbandLocal, nB shr recombine,
        b0 shl recombine, longBlocks)
    discard nB0
  var split = stereo
  var midHalf = -1
  if not stereo and lmV != -1:
    let run = cacheRun(band, lmV)
    if run.len > 0 and n > 2 and
        bV > run[run[0].int].int32 + 12:
      n = n shr 1
      split = true
      dec lmV
      if blocksV == 1:
        fillV = (fillV and 1) or (fillV shl 1)
      blocksV = (blocksV + 1) shr 1
      midHalf = n
  if split:
    var itheta = 0'i32
    let pc = pulseCap(band, lmV)
    let off = (pc shr 1) -
      (if stereo and n == 2: 16'i32 else: 4'i32)
    var qn = computeQn(n.int32, bV, off, pc, stereo)
    if stereo and band >= ctx.intensity:
      qn = 1
    let tell = d.tellFrac().int32
    if qn != 1:
      if stereo and n > 2:
        let p0 = 3'i32
        let x0 = qn div 2
        let ft = (p0 * (x0 + 1) + x0).uint32
        let fs = d.ecDecode(ft).int32
        let xv =
          if fs < (x0 + 1) * p0: fs div p0
          else: x0 + 1 + (fs - (x0 + 1) * p0)
        let (fl, fh) =
          if xv <= x0: (p0 * xv, p0 * (xv + 1))
          else: ((xv - 1 - x0) + (x0 + 1) * p0, (xv - x0) + (x0 + 1) * p0)
        d.ecDecUpdate(fl.uint32, fh.uint32, ft)
        itheta = xv
      elif b0 > 1 or stereo:
        itheta = d.decUint((qn + 1).uint32).int32
      else:
        let half = qn shr 1
        let ft = ((half + 1) * (half + 1)).uint32
        let fm = d.ecDecode(ft).int32
        let (iv, fs, fl) =
          if fm < (half * (half + 1)) shr 1:
            let iv = (isqrt32((8 * fm + 1).uint32).int32 - 1) shr 1
            (iv, iv + 1, (iv * (iv + 1)) shr 1)
          else:
            let iv = (2 * (qn + 1) -
              isqrt32((8 * (ft.int32 - fm - 1) + 1).uint32).int32) shr 1
            (iv, qn + 1 - iv,
              ft.int32 - (((qn + 1 - iv) * (qn + 2 - iv)) shr 1))
        itheta = iv
        d.ecDecUpdate(fl.uint32, (fl + fs).uint32, ft)
      if d.hasError():
        raise decodeError("opus: corrupt CELT split angle")
      itheta = itheta * 16384 div qn
    elif stereo:
      inv =
        if bV > 2 shl BitRes and ctx.remainingBits > 2 shl BitRes:
          d.decBitLogp(2) == 1
        else: false
      itheta = 0
    let qalloc = d.tellFrac().int32 - tell
    bV -= qalloc
    var origFill = fillV
    var imid, iside: int32
    var mid, side, delta: float64
    if itheta == 0:
      imid = 32767
      iside = 0
      fillV = fillV and ((1'u32 shl max(blocksV, 1)) - 1)
      delta = -16384.0
    elif itheta == 16384:
      imid = 0
      iside = 32767
      fillV = fillV and (((1'u32 shl max(blocksV, 1)) - 1) shl max(blocksV, 1))
      delta = 16384.0
    else:
      imid = bitexactCos(itheta)
      iside = bitexactCos(16384 - itheta)
      delta = fracMul16((n.int32 - 1) shl 7,
        bitexactLog2tan(iside, imid)).float64
    mid = imid.float64 / 32768.0
    side = iside.float64 / 32768.0
    if n == 2 and stereo:
      let cSwap = itheta > 8192
      var sbits = 0'i32
      if itheta != 0 and itheta != 16384:
        sbits = 1 shl BitRes
      let mbits = bV - sbits
      ctx.remainingBits -= qalloc + sbits
      var sign = 0'i32
      if sbits != 0:
        sign = d.decBits(1).int32
      let sgn = 1 - 2 * sign
      if cSwap:
        cm = ctx.quantBand(d, band, y, x, false, mbits, blocksV,
          tfC, lowbandLocal, hasLocal, lmV, lowbandOut, hasLowbandOut,
          level, gain, origFill)
      else:
        cm = ctx.quantBand(d, band, x, y, false, mbits, blocksV,
          tfC, lowbandLocal, hasLocal, lmV, lowbandOut, hasLowbandOut,
          level, gain, origFill)
      let (x20, x21) =
        if cSwap: (y[0], y[1]) else: (x[0], x[1])
      if cSwap:
        x[0] = -(sgn.float64) * x21
        x[1] = sgn.float64 * x20
      else:
        y[0] = -(sgn.float64) * x21
        y[1] = sgn.float64 * x20
      x[0] *= mid
      x[1] *= mid
      y[0] *= side
      y[1] *= side
      var t = x[0]
      x[0] = t - y[0]
      y[0] += t
      t = x[1]
      x[1] = t - y[1]
      y[1] += t
    else:
      if b0 > 1 and not stereo and (itheta and 0x3FFF) != 0:
        if itheta > 8192:
          delta -= delta / float64(1 shl (4 - lmV))
        else:
          delta = min(delta, delta + (n.int32 shl BitRes).float64 /
            float64(1 shl (5 - lmV)))
      var mbits = max(0'i32, min(bV, (bV - delta.int32) div 2))
      var sbits = bV - mbits
      ctx.remainingBits -= qalloc
      let nextLevel = if stereo: level else: level + 1
      let sideShift: uint32 = if stereo: 0 else: (b0.uint32 shr 1)
      if midHalf >= 0:
        # NB: `n` may already be halved by the cache-run split above;
        # the halves tile the ORIGINAL length `n0`.
        var xMidS = newSeq[float64](midHalf)
        for k in 0 ..< midHalf: xMidS[k] = x[k]
        var xSideS = newSeq[float64](n0 - midHalf)
        for k in 0 ..< n0 - midHalf: xSideS[k] = x[midHalf + k]
        var lbMidS = newSeq[float64](midHalf)
        var lbSideS = newSeq[float64](n0 - midHalf)
        for k in 0 ..< midHalf: lbMidS[k] =
          if hasLocal: lowbandLocal[k] else: 0.0
        for k in 0 ..< n0 - midHalf: lbSideS[k] =
          if hasLocal: lowbandLocal[midHalf + k] else: 0.0
        let rebalance = ctx.remainingBits
        if mbits >= sbits:
          cm = ctx.quantBand(d, band, xMidS, y, false, mbits,
            blocksV, tfC, lbMidS, hasLocal, lmV, lowbandOut, false,
            nextLevel, gain * mid, fillV)
          let reb = mbits - (rebalance - ctx.remainingBits)
          if reb > 3 shl BitRes and itheta != 0:
            sbits += reb - (3 shl BitRes)
          cm = cm or (ctx.quantBand(d, band, xSideS, y, false,
            sbits, blocksV, tfC, lbSideS, hasLocal, lmV, lowbandOut,
            false, nextLevel, gain * side,
            fillV shr max(blocksV, 1)) shl sideShift)
        else:
          cm = ctx.quantBand(d, band, xSideS, y, false, sbits,
            blocksV, tfC, lbSideS, hasLocal, lmV, lowbandOut,
            false, nextLevel, gain * side,
            fillV shr max(blocksV, 1)) shl sideShift
          let reb = sbits - (rebalance - ctx.remainingBits)
          if reb > 3 shl BitRes and itheta != 16384:
            mbits += reb - (3 shl BitRes)
          cm = cm or ctx.quantBand(d, band, xMidS, y, false, mbits,
            blocksV, tfC, lbMidS, hasLocal, lmV, lowbandOut,
            false, nextLevel, gain * mid, fillV)
        for k in 0 ..< midHalf: x[k] = xMidS[k]
        for k in 0 ..< n0 - midHalf: x[midHalf + k] = xSideS[k]
      else:
        let rebalance = ctx.remainingBits
        if mbits >= sbits:
          cm = ctx.quantBand(d, band, x, y, false, mbits, blocksV,
            tfC, lowbandLocal, hasLocal, lmV, lowbandOut,
            hasLowbandOut, nextLevel, 1.0, fillV)
          # Side recursion: no folding source, no lowband_out.
          let reb = mbits - (rebalance - ctx.remainingBits)
          if reb > 3 shl BitRes and itheta != 0:
            sbits += reb - (3 shl BitRes)
          # Side recursion writes into y; mono callers pass a scratch.
          cm = cm or (ctx.quantBand(d, band, y, x, false, sbits,
            blocksV, tfC, lowbandLocal, false, lmV, lowbandOut,
            false, nextLevel, gain * side,
            fillV shr max(blocksV, 1)) shl sideShift)
        else:
          cm = ctx.quantBand(d, band, y, x, false, sbits, blocksV,
            tfC, lowbandLocal, false, lmV, lowbandOut,
            hasLowbandOut, nextLevel, gain * side,
            fillV shr max(blocksV, 1)) shl sideShift
          # Mid recursion: folding source present, lowband_out spent.
          let reb = sbits - (rebalance - ctx.remainingBits)
          if reb > 3 shl BitRes and itheta != 16384:
            mbits += reb - (3 shl BitRes)
          cm = cm or ctx.quantBand(d, band, x, y, false, mbits,
            blocksV, tfC, lowbandLocal, hasLocal, lmV, lowbandOut,
            false, nextLevel, 1.0, fillV)
      if stereo:
        if n != 2:
          stereoMerge(x, y, mid)
        if inv:
          for v in y.mitems: v = -v
  else:
    let q = bits2pulses(band, lmV, bV)
    var currBits = pulses2bits(band, lmV, q)
    var qq = q
    ctx.remainingBits -= currBits
    while ctx.remainingBits < 0 and qq > 0:
      ctx.remainingBits += currBits
      dec qq
      currBits = pulses2bits(band, lmV, qq)
      ctx.remainingBits -= currBits
    if qq != 0:
      let k = getPulses(qq)
      cm = algUnquant(d, x, k, ctx.spread, blocksV, gain)
    else:
      let cmMask = (1'u32 shl max(blocksV, 1)) - 1
      fillV = fillV and cmMask
      if fillV == 0:
        for v in x.mitems: v = 0.0
        cm = 0
      elif hasLocal:
        for k in 0 ..< min(x.len, lowbandLocal.len):
          ctx.seed = celtLcgRand(ctx.seed)
          let tmp = if (ctx.seed and 0x8000) != 0: 1.0 / 256.0
            else: -1.0 / 256.0
          x[k] = lowbandLocal[k] + tmp
        cm = fillV
        renormaliseVector(x, gain)
      else:
        for v in x.mitems:
          ctx.seed = celtLcgRand(ctx.seed)
          # Bit reinterpret (not a converting cast): hostile seeds
          # must not raise here; the range decoder latches instead.
          v = (cast[int32](ctx.seed) shr 20).float64
        cm = cmMask
        renormaliseVector(x, gain)
  if not stereo and level == 0:
    if b0 > 1:
      interleaveHadamard(x, nB shr recombine, b0 shl recombine,
        longBlocks)
    var blocksBack = b0
    var nBBack = nB
    for _ in 0 ..< timeDivide:
      blocksBack = blocksBack shr 1
      nBBack = nBBack shl 1
      cm = cm or (cm shr blocksBack)
      haar1(x, nBBack, blocksBack)
    for k in 0 ..< recombine:
      cm = BitDeinterleaveTable[cm and 0xF]
      haar1(x, n0 shr k, 1 shl k)
    let blocksFinal = blocksBack shl recombine
    if hasLowbandOut:
      let g = sqrt(n0.float64)
      for k in 0 ..< min(lowbandOut.len, n0):
        lowbandOut[k] = g * x[k]
    cm = cm and ((1'u32 shl max(blocksFinal, 1)) - 1)
  if d.hasError():
    raise decodeError("opus: corrupt CELT band")
  cm

