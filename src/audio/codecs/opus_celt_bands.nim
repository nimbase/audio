## Opus CELT band frame driver — RFC 6716 §4.3.4 (quant_all_bands).
##
## Decodes every coded band in order into planar normalized spectra:
## per-band bit budgeting with balance carry, folding-source tracking
## (RFC 8251 §9, incl. first-band duplication), the intensity switch,
## dual-stereo / joint / mono dispatch into `quantBand`, collapse
## masks, and the carried folding seed. Only `AudioError` escapes.

import ./opus_celt_layout
import ./opus_celt_rate
import ./opus_celt_pvq
import ./opus_celt_qband
import ./opus_range
import ./../errors

const
  SpreadAggressive* = 3'u8

type
  BandFrameResult* = object
    x*: seq[float64]
    plane*: int
    collapseMasks*: seq[uint8]
    seed*: uint32

proc quantAllBandsDecode*(d: var OpusRangeDecoder; start, last,
    channels, lm: int; shortBlocks: bool; spread: uint8;
    dualStereo: bool; intensity: int; tfRes: array[21, int32];
    totalBitsQ3: int32; balance: int32; codedBands: int;
    seed: uint32; pulses: array[21, int32]): BandFrameResult =
  ## Full §4.3.4 band loop over `start..<last`.
  let m = 1 shl lm
  let bBlocks = if shortBlocks: m else: 1
  let plane = m * bandEdge(CeltNumBands).int
  var xOut = newSeq[float64](channels * plane)
  var collapseMasks = newSeq[uint8](channels * CeltNumBands)
  var norm = newSeq[float64](channels * plane)
  var ctx = QuantBandCtx(remainingBits: 0,
    intensity: intensity, spread: spread, seed: seed)
  var balanceV = balance
  var dualSt = dualStereo
  var lowbandOffset = 0
  var updateLowband = true
  var dummyY: seq[float64] = @[]
  for i in start ..< last:
    let bandOff = m * bandEdge(i).int
    let n = m * bandWidth(i).int
    let tell = d.tellFrac().int32
    if i != start:
      balanceV -= tell
    let remainingBits = totalBitsQ3 - tell - 1
    ctx.remainingBits = remainingBits
    let b =
      if i < codedBands:
        let currBalance = balanceV div min(3, codedBands - i).int32
        max(0'i32, min(remainingBits + 1,
          min(pulses[i] + currBalance, 16383)))
      else: 0'i32
    if (bandOff.int32 - n.int32 >= (m * bandEdge(start).int).int32 or
        i == start + 1) and (updateLowband or lowbandOffset == 0):
      lowbandOffset = i
    if i == start + 1:
      let n1 = m * bandWidth(start).int
      let n2 = m * bandWidth(start + 1).int
      let off = m * bandEdge(start).int
      if n2 > n1:
        for c in 0 ..< channels:
          for j in 0 ..< n2 - n1:
            norm[c * plane + off + n1 + j] =
              norm[c * plane + off + 2 * n1 - n2 + j]
    let tfChange = tfRes[i]
    var xCm, yCm: uint32
    var effectiveLowband = -1
    if lowbandOffset != 0 and (spread != SpreadAggressive or
        bBlocks > 1 or tfChange < 0):
      var eff = max(m * bandEdge(start).int,
        m * bandEdge(lowbandOffset).int - n)
      effectiveLowband = eff
      var foldStart = lowbandOffset
      while m * bandEdge(foldStart - 1).int > eff:
        dec foldStart
      dec foldStart
      var foldEnd = lowbandOffset - 1
      while foldEnd + 1 < i and
          m * bandEdge(foldEnd + 1).int < eff + n:
        inc foldEnd
      inc foldEnd
      xCm = 0
      yCm = 0
      var foldI = foldStart
      while true:
        xCm = xCm or collapseMasks[foldI * channels].uint32
        yCm = yCm or collapseMasks[foldI * channels + channels - 1].uint32
        inc foldI
        if foldI >= foldEnd:
          break
    else:
      xCm = (1'u32 shl max(bBlocks, 1)) - 1
      yCm = xCm
    if dualSt and i == intensity:
      dualSt = false
      let base = m * bandEdge(start).int
      for j in base ..< bandOff:
        let a = norm[j]
        let bqq = norm[plane + j]
        norm[j] = 0.5 * (a + bqq)
    if dualSt and channels == 2:
      var low0 = newSeq[float64](n)
      var low1 = newSeq[float64](n)
      if effectiveLowband >= 0:
        for k in 0 ..< n:
          low0[k] = norm[effectiveLowband + k]
          low1[k] = norm[plane + effectiveLowband + k]
      var n0 = newSeq[float64](n)
      var n1 = newSeq[float64](n)
      var x0 = newSeq[float64](n)
      var y0 = newSeq[float64](n)
      let hasLb = effectiveLowband >= 0
      xCm = ctx.quantBand(d, i, x0, dummyY, false, b div 2,
        bBlocks, tfChange.int, low0, hasLb, lm, n0, true, 0, 1.0,
        xCm)
      yCm = ctx.quantBand(d, i, y0, dummyY, false, b div 2,
        bBlocks, tfChange.int, low1, hasLb, lm, n1, true, 0, 1.0,
        yCm)
      for k in 0 ..< n:
        xOut[bandOff + k] = x0[k]
        xOut[plane + bandOff + k] = y0[k]
        norm[bandOff + k] = n0[k]
        norm[plane + bandOff + k] = n1[k]
    elif channels == 2:
      var low = newSeq[float64](n)
      let hasLb = effectiveLowband >= 0
      if hasLb:
        for k in 0 ..< n:
          low[k] = norm[effectiveLowband + k]
      var nOut = newSeq[float64](n)
      var x0 = newSeq[float64](n)
      var y0 = newSeq[float64](n)
      # Joint stereo: single call with both channels.
      for k in 0 ..< n:
        x0[k] = xOut[bandOff + k]
        y0[k] = xOut[plane + bandOff + k]
      let cm = ctx.quantBand(d, i, x0, y0, true, b, bBlocks,
        tfChange.int, low, hasLb, lm, nOut, true, 0, 1.0,
        xCm or yCm)
      xCm = cm
      yCm = cm
      for k in 0 ..< n:
        xOut[bandOff + k] = x0[k]
        xOut[plane + bandOff + k] = y0[k]
        norm[bandOff + k] = nOut[k]
    else:
      var low = newSeq[float64](n)
      let hasLb = effectiveLowband >= 0
      if hasLb:
        for k in 0 ..< n:
          low[k] = norm[effectiveLowband + k]
      var nOut = newSeq[float64](n)
      var x0 = newSeq[float64](n)
      let cm = ctx.quantBand(d, i, x0, dummyY, false, b, bBlocks,
        tfChange.int, low, hasLb, lm, nOut, true, 0, 1.0,
        xCm or yCm)
      xCm = cm
      yCm = cm
      for k in 0 ..< n:
        xOut[bandOff + k] = x0[k]
        norm[bandOff + k] = nOut[k]
    collapseMasks[i * channels] = xCm.uint8
    collapseMasks[i * channels + channels - 1] = yCm.uint8
    balanceV += pulses[i] + tell
    updateLowband = b > (n.int32 shl BitRes)
    if d.hasError():
      raise decodeError("opus: corrupt CELT bands")
  BandFrameResult(x: xOut, plane: plane,
    collapseMasks: collapseMasks, seed: ctx.seed)
