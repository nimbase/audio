## Opus CELT whole-frame entropy decode — RFC 6716 §4.3 (Table 56).
##
## Sequences every entropy stage in Table-56 order: silence flag,
## §4.3.7.1 post-filter parameters, transient/intra, §4.3.2.1 coarse
## energy (Laplace with small-energy/bit/implicit fallbacks as the
## budget shrinks), §4.3.1 TF, §4.3.4.3 spread, §4.3.3 dynalloc
## boosts + trim + implicit allocation, §4.3.2.2 fine energy, §4.3.4
## band shapes, §4.3.5 anti-collapse (bit + noise), §4.3.2.3 final
## fine-energy backfill. Output is normalized shapes plus linear
## per-band gains (RFC 8251 §8 cap at 2^32); synthesis lives in
## `opus_celt_synthesis`. Cross-frame energy history and the folding
## seed roll exactly as the reference frame tail does (silence
## floors at -28, mono channel-copy, transient split). Only
## `AudioError` escapes.

import std/math
import std/options
import ./opus_celt_alloc
import ./opus_celt_bands
import ./opus_celt_boost
import ./opus_celt_energy
import ./opus_celt_fine
import ./opus_celt_header
import ./opus_celt_laplace
import ./opus_celt_layout
import ./opus_celt_rate
import ./opus_celt_spread
import ./opus_celt_synth
import ./opus_celt_tf
import ./opus_range
import ./../errors

const
  CeltEnergyFloor* = -28.0
  CeltBandGainCapLog2* = 32.0
  SpreadNormal* = 2'u8
  SmallEnergyIcdf*: array[3, uint8] = [2'u8, 1, 0]

type
  CeltEnergyState* = object
    ## Cross-frame energy history: this frame sans means
    ## (`oldBandE`), previous (`oldLogE`), two back (`oldLogE2`),
    ## and the carried folding seed (latched range state).
    oldBandE*: array[2, array[CeltNumBands, float64]]
    oldLogE*: array[2, array[CeltNumBands, float64]]
    oldLogE2*: array[2, array[CeltNumBands, float64]]
    rng*: uint32

  CeltFrameResult* = object
    ## Entropy-half output of one CELT frame.
    silence*: bool
    transient*: bool
    postFilter*: Option[CeltPostFilter]
    x*: seq[float64] ## Planar normalized shapes, `channels * plane`.
    plane*: int
    bandGain*: array[2, array[CeltNumBands, float64]]

proc newCeltEnergyState*(): CeltEnergyState =
  ## Stream-start state: coarse history zeroed, anti-collapse
  ## references at the -28 floor (no previous frame energy).
  for c in 0 ..< 2:
    for i in 0 ..< CeltNumBands:
      result.oldLogE[c][i] = CeltEnergyFloor
      result.oldLogE2[c][i] = CeltEnergyFloor

proc resetCeltEnergy*(s: var CeltEnergyState) {.inline.} =
  s = newCeltEnergyState()

proc finishEnergyState(s: var CeltEnergyState; start, last, channels: int;
    silence, transient: bool) =
  ## Rolls history exactly as the reference frame tail.
  if silence:
    for c in 0 ..< channels:
      for i in 0 ..< CeltNumBands:
        s.oldBandE[c][i] = CeltEnergyFloor
  if channels == 1:
    s.oldBandE[1] = s.oldBandE[0]
  if not transient:
    s.oldLogE2 = s.oldLogE
    s.oldLogE = s.oldBandE
  else:
    for c in 0 ..< 2:
      for i in 0 ..< CeltNumBands:
        s.oldLogE[c][i] = min(s.oldLogE[c][i], s.oldBandE[c][i])
  for c in 0 ..< 2:
    for i in 0 ..< CeltNumBands:
      if i < start or i >= last:
        s.oldBandE[c][i] = 0.0
        s.oldLogE[c][i] = CeltEnergyFloor
        s.oldLogE2[c][i] = CeltEnergyFloor

proc unquantCoarseEnergy(d: var OpusRangeDecoder; frameBytes: int;
    start, last, lm, channels: int; intra: bool;
    state: var CeltEnergyState) =
  ## §4.3.2.1 coarse energy with budget fallbacks, per channel row.
  let mode = energyModeFromIntra(intra)
  let coef = energyPredCoef(lm, mode)
  let alpha = coef.alpha()
  let beta = coef.beta()
  let budget = (frameBytes.uint32 * 8'u32)
  var prev = [0.0, 0.0]
  for band in start ..< last:
    for c in 0 ..< channels:
      let tell = d.tell()
      let remain = budget - min(budget, tell)
      let qi: int32 =
        if remain >= 15:
          let pair = eProbPair(lm, mode, band)
          ecLaplaceDecode(d, probToFs(pair.prob),
            decayByteToQ14(pair.decay)).int32
        elif remain >= 2:
          let q = d.decIcdf(SmallEnergyIcdf, 2).int32
          (q shr 1) xor (-(q and 1'i32))
        elif remain >= 1:
          -(d.decBitLogp(1).int32)
        else:
          -1
      let q = qi.float64
      let old = max(state.oldBandE[c][band], -9.0)
      state.oldBandE[c][band] = alpha * old + prev[c] + q
      prev[c] += q - beta * q

proc tfDecodeFrame(d: var OpusRangeDecoder; frameBytes: int;
    start, last, lm: int; transient: bool): array[CeltNumBands, int32] =
  ## §4.3.1 TF with the reserved tf_select bit and budget gates.
  var budget = frameBytes.uint32 * 8'u32
  let size = CeltFrameSize(lm)
  var logp: uint32 = if transient: 2'u32 else: 4'u32
  let tell0 = d.tell()
  let selectRsv = lm > 0 and tell0 + logp < budget
  if selectRsv:
    budget -= 1
  var tfChanged = false
  var curr = false
  var flags = newSeq[bool](CeltNumBands)
  for i in start ..< last:
    if d.tell() + logp <= budget:
      curr = curr xor (d.decBitLogp(logp) == 1)
      tfChanged = tfChanged or curr
    flags[i] = curr
    logp = if transient: 4'u32 else: 5'u32
  let select = selectRsv and
    tfAdjustment(size, transient, false, tfChanged) !=
      tfAdjustment(size, transient, true, tfChanged) and
    d.decBitLogp(1) == 1
  for i in start ..< last:
    result[i] = tfAdjustment(size, transient, select, flags[i]).int32

proc decodeCeltFrame*(d: var OpusRangeDecoder; frameBytes: int;
    start, last, lm, channels: int;
    state: var CeltEnergyState): CeltFrameResult =
  ## One CELT frame's entropy decode over bands `start..<last`,
  ## advancing `state`. `frameBytes` is the whole Opus frame size.
  if channels < 1 or channels > 2:
    raise decodeError("opus: CELT channel count out of range")
  if lm < 0 or lm > 3 or start < 0 or last <= start or last > CeltNumBands:
    raise decodeError("opus: CELT frame geometry out of range")
  if frameBytes < 0:
    raise decodeError("opus: CELT frame size out of range")
  let c = channels
  let m = 1 shl lm
  let plane = m * bandEdge(CeltNumBands).int
  let totalBits = frameBytes * 8
  if c == 1:
    for i in 0 ..< CeltNumBands:
      state.oldBandE[0][i] = max(state.oldBandE[0][i], state.oldBandE[1][i])
  let hdr = decodeCeltFrameHeader(d, start, lm, totalBits)
  if hdr.silence:
    finishEnergyState(state, start, last, c, true, false)
    state.rng = d.rangeSize()
    return CeltFrameResult(silence: true, transient: false,
      postFilter: none(CeltPostFilter),
      x: newSeq[float64](c * plane), plane: plane)
  let transient = hdr.transient
  unquantCoarseEnergy(d, frameBytes, start, last, lm, c, hdr.intra, state)
  let tfRes = tfDecodeFrame(d, frameBytes, start, last, lm, transient)
  let spread =
    if d.tell().int + 4 <= totalBits: decodeSpread(d)
    else: SpreadNormal
  # §4.3.3 caps and dynalloc boosts.
  var cap = default(array[CeltNumBands, int32])
  var offsets = default(array[CeltNumBands, int32])
  var capsWindow = newSeq[uint32](last - start)
  var nBinsWindow = newSeq[uint32](last - start)
  for i in start ..< last:
    let bins = (bandWidth(i) shl lm).uint32
    cap[i] = capForBandBits(lm, c == 2, i, c.uint32, bins).int32
    capsWindow[i - start] = cap[i].max(0).uint32
    nBinsWindow[i - start] = c.uint32 * bins
  let boosts = decodeBandBoosts(d, start, last, capsWindow, nBinsWindow,
    frameBytes.uint32)
  for i, bb in boosts.perBand:
    offsets[start + i] = bb.boostEighth.int32
  let trim = decodeAllocTrim(d, d.tellFrac(), frameBytes.uint32,
    boosts.totalBoostEighth)
  # Anti-collapse reservation, then implicit allocation. The coarse
  # bisection runs on the reservation-reduced total (reference
  # `compute_allocation_decode`); `interpTail` re-derives the same
  # reservations from the unreduced total.
  var bits64 = (totalBits.int64 shl BitRes) - d.tellFrac().int64 - 1
  let antiRsv: int32 =
    if transient and lm >= 2 and bits64 >= ((lm + 2) shl BitRes).int64:
      (1 shl BitRes).int32
    else:
      0
  bits64 -= antiRsv
  if bits64 < 0 or bits64 > high(int32).int64:
    raise decodeError("opus: CELT allocation budget out of range")
  let bitsTotal = bits64.int32
  var coarseTotal = max(bitsTotal, 0'i32)
  let skipRsv: int32 = if coarseTotal >= (1 shl BitRes): (1 shl BitRes) else: 0
  coarseTotal -= skipRsv
  if c == 2:
    var intensityRsv = log2Frac(last - start).int32
    if intensityRsv > coarseTotal:
      intensityRsv = 0
    else:
      coarseTotal -= intensityRsv
      let dualRsv: int32 =
        if coarseTotal >= (1 shl BitRes): (1 shl BitRes) else: 0
      coarseTotal -= dualRsv
  let (lo, hi) = coarseAllocBounds(start, last, c, lm, trim.int,
    offsets, cap, coarseTotal)
  let (bits1, bits2, skipStart) = interpEndpoints(start, last, c, lm,
    trim.int, offsets, cap, lo, hi)
  let (thresh, _) = allocThresholds(start, last, c, lm, trim.int)
  let alloc = interpTail(d, start, last, c, lm, bits1, bits2, thresh,
    cap, bitsTotal, skipStart)
  # §4.3.2.2 fine energy.
  for i in start ..< last:
    if alloc.fineBits[i] <= 0:
      continue
    for r in 0 ..< c:
      let q2 = d.decBits(alloc.fineBits[i].uint32).float64
      state.oldBandE[r][i] = applyFine222(state.oldBandE[r][i],
        alloc.fineBits[i].uint32, q2.uint32)
  # §4.3.4 band shapes.
  let bandResult = quantAllBandsDecode(d, start, last, c, lm,
    transient, spread, alloc.dualStereo, alloc.intensity, tfRes,
    ((totalBits shl BitRes) - antiRsv.int).int32, alloc.balance,
    alloc.codedBands, state.rng, alloc.pvqBits)
  # §4.3.5 anti-collapse bit.
  let antiOn = antiRsv > 0 and d.decBits(1) == 1
  # §4.3.2.3 final fine-energy backfill.
  var bitsLeft = (totalBits - d.tell().int).int32
  for prio in [false, true]:
    var i = start
    while i < last and bitsLeft >= c.int32:
      if alloc.fineBits[i] < MaxFineBits.int32 and
          alloc.finePriority[i] == prio:
        for r in 0 ..< c:
          let q2 = d.decBits(1)
          state.oldBandE[r][i] = applyFine223(state.oldBandE[r][i],
            alloc.fineBits[i].uint32, q2)
          bitsLeft -= 1
      inc i
  var x = bandResult.x
  if antiOn:
    discard antiCollapse(x, plane, bandResult.collapseMasks, lm, c,
      start, last, state.oldBandE, state.oldLogE, state.oldLogE2,
      alloc.pvqBits, bandResult.seed)
  var bandGain = default(array[2, array[CeltNumBands, float64]])
  for ch in 0 ..< c:
    for i in start ..< last:
      let lg = min(state.oldBandE[ch][i] + eMean(i), CeltBandGainCapLog2)
      bandGain[ch][i] = pow(2.0, lg)
  finishEnergyState(state, start, last, c, false, transient)
  state.rng = d.rangeSize()
  if d.hasError():
    raise decodeError("opus: corrupt CELT frame")
  let pf =
    if hdr.postFilter: some(hdr.post)
    else: none(CeltPostFilter)
  CeltFrameResult(silence: false, transient: transient, postFilter: pf,
    x: x, plane: plane, bandGain: bandGain)
