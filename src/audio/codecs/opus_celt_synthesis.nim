## Opus CELT frame synthesis — RFC 6716 §4.3.6–§4.3.7.2.
##
## Signal half of the CELT decode: inverse MDCT (long block, or
## `2^LM` interleaved short blocks of 120 bins) with the low-overlap
## window and overlap-add, the §4.3.7.1 pitch comb post-filter over a
## 1024-sample history (first 120 samples crossfade old→prev filter,
## remainder prev→current), and §4.3.7.2 one-pole de-emphasis to
## interleaved i16. The IMDCT kernel is the direct rotation
## recurrence (no N-dependent scale); a fast mixed-radix kernel is a
## later optimization. Only `AudioError` escapes.

import std/math
import std/options
import ./opus_celt_header
import ./opus_celt_window
import ./../errors

const
  CombMinPeriod* = 15
  CombMaxPeriod* = 1024
  CombHistLen* = CombMaxPeriod + 2
  DeemphCoef* = 27853.0 / 32768.0

  PostFilterTaps*: array[3, array[3, float64]] = [
    [0.306640625, 0.2170410156, 0.1296386719],
    [0.4638671875, 0.2680664062, 0.0],
    [0.7998046875, 0.1000976562, 0.0]]

type
  CeltSynthesis* = object
    ## Cross-frame CELT synthesis state for one stream.
    channels*: int
    n*: int ## Frame samples per channel (120/240/480/960).
    overlapMem*: seq[float64] ## `channels * min(120, n)`.
    hist*: seq[float64] ## Comb history, `channels * CombHistLen`.
    deemphMem*: seq[float64] ## Per channel.
    pfPeriod*: int
    pfPeriodOld*: int
    pfGain*: float64
    pfGainOld*: float64
    pfTapset*: int
    pfTapsetOld*: int

proc newCeltSynthesis*(channels, n: int): CeltSynthesis =
  ## Fresh zeroed state; rejects non-CELT frame geometries.
  if channels < 1 or channels > 2:
    raise decodeError("opus: CELT synthesis channel count out of range")
  if n notin [120, 240, 480, 960]:
    raise decodeError("opus: CELT synthesis frame size out of range")
  let ov = min(CeltOverlap48k, n)
  CeltSynthesis(channels: channels, n: n,
    overlapMem: newSeq[float64](channels * ov),
    hist: newSeq[float64](channels * CombHistLen),
    deemphMem: newSeq[float64](channels))

proc resetCeltSynthesis*(s: var CeltSynthesis) {.inline.} =
  ## Clears overlap, comb history, de-emphasis and post-filter state.
  for v in s.overlapMem.mitems: v = 0.0
  for v in s.hist.mitems: v = 0.0
  for v in s.deemphMem.mitems: v = 0.0
  s.pfPeriod = 0
  s.pfPeriodOld = 0
  s.pfGain = 0.0
  s.pfGainOld = 0.0
  s.pfTapset = 0
  s.pfTapsetOld = 0

proc setCeltGeometry*(s: var CeltSynthesis; channels, n: int) =
  ## Changes geometry without dropping carried state (§4.5.1.4):
  ## mono→stereo duplicates channel state, stereo→mono averages;
  ## the 120-sample overlap is frame-size independent.
  if channels < 1 or channels > 2:
    raise decodeError("opus: CELT synthesis channel count out of range")
  if n notin [120, 240, 480, 960]:
    raise decodeError("opus: CELT synthesis frame size out of range")
  if channels != s.channels:
    let overlap = min(CeltOverlap48k, s.n)
    var om = newSeq[float64](channels * overlap)
    var hi = newSeq[float64](channels * CombHistLen)
    var de = newSeq[float64](channels)
    if s.channels == 1:
      for c in 0 ..< channels:
        for j in 0 ..< overlap:
          om[c * overlap + j] = s.overlapMem[j]
        for j in 0 ..< CombHistLen:
          hi[c * CombHistLen + j] = s.hist[j]
        de[c] = s.deemphMem[0]
    else:
      let oldC = s.channels.float64
      for j in 0 ..< overlap:
        var acc = 0.0
        for c in 0 ..< s.channels:
          acc += s.overlapMem[c * overlap + j] / oldC
        for c in 0 ..< channels:
          om[c * overlap + j] = acc
      for j in 0 ..< CombHistLen:
        var acc = 0.0
        for c in 0 ..< s.channels:
          acc += s.hist[c * CombHistLen + j] / oldC
        for c in 0 ..< channels:
          hi[c * CombHistLen + j] = acc
      var accDe = 0.0
      for c in 0 ..< s.channels:
        accDe += s.deemphMem[c] / oldC
      for c in 0 ..< channels:
        de[c] = accDe
    s.overlapMem = om
    s.hist = hi
    s.deemphMem = de
    s.channels = channels
  if n != s.n:
    let oldOv = min(CeltOverlap48k, s.n)
    let newOv = min(CeltOverlap48k, n)
    if newOv != oldOv:
      var om = newSeq[float64](s.channels * newOv)
      let keep = min(newOv, oldOv)
      for c in 0 ..< s.channels:
        for j in 0 ..< keep:
          om[c * newOv + j] = s.overlapMem[c * oldOv + j]
      s.overlapMem = om
    s.n = n

proc imdctViaRotation*(spec: openArray[float64];
    outp: var openArray[float64]) =
  ## §4.3.7 inverse MDCT: `y(t) = Σ_k X(k) cos[(π/N)(t + 1/2 +
  ## N/2)(k + 1/2)]`, unit scale (the reference transform's 1/2 and
  ## the folded doubling net to the plain cosine sum).
  let n = spec.len
  if n == 0 or outp.len != 2 * n:
    raise decodeError("opus: CELT IMDCT size out of range")
  let nf = n.float64
  for t in 0 ..< 2 * n:
    let base = PI / nf * (t.float64 + 0.5 + nf / 2.0)
    let stepC = cos(base)
    let stepS = sin(base)
    var re = cos(base * 0.5)
    var im = sin(base * 0.5)
    var acc = 0.0
    for k in 0 ..< n:
      acc += spec[k] * re
      let nre = re * stepC - im * stepS
      im = re * stepS + im * stepC
      re = nre
    outp[t] = acc

proc combFilter(buf: var openArray[float64]; base, t0, t1, n: int;
    g0, g1: float64; tap0, tap1: int;
    window: openArray[float64]; overlap: int) =
  ## §4.3.7.1 comb over `buf[base..<base+n]`, in place; feedback taps
  ## read already-filtered samples. First `overlap` samples crossfade
  ## (window²-weighted) from filter 0 to filter 1.
  let g00 = g0 * PostFilterTaps[tap0][0]
  let g01 = g0 * PostFilterTaps[tap0][1]
  let g02 = g0 * PostFilterTaps[tap0][2]
  let g10 = g1 * PostFilterTaps[tap1][0]
  let g11 = g1 * PostFilterTaps[tap1][1]
  let g12 = g1 * PostFilterTaps[tap1][2]
  let ov = min(overlap, n)
  for i in 0 ..< ov:
    let f = window[i] * window[i]
    let p = base + i
    buf[p] += (1.0 - f) * (g00 * buf[p - t0] +
        g01 * (buf[p - t0 - 1] + buf[p - t0 + 1]) +
        g02 * (buf[p - t0 - 2] + buf[p - t0 + 2])) +
      f * (g10 * buf[p - t1] +
        g11 * (buf[p - t1 - 1] + buf[p - t1 + 1]) +
        g12 * (buf[p - t1 - 2] + buf[p - t1 + 2]))
  for i in ov ..< n:
    let p = base + i
    buf[p] += g10 * buf[p - t1] +
      g11 * (buf[p - t1 - 1] + buf[p - t1 + 1]) +
      g12 * (buf[p - t1 - 2] + buf[p - t1 + 2])

proc sigToI16(v: float64): int16 {.inline.} =
  ## Round-to-nearest, clamped; NaN renders as silence.
  if v != v:
    return 0'i16
  let r = clamp(round(v), -32768.0, 32767.0)
  r.int16

proc synthesizeCeltFrame*(s: var CeltSynthesis; freq: openArray[float64];
    blocks: int; pf: Option[CeltPostFilter];
    outp: var openArray[int16]) =
  ## One frame: `freq` is per-channel planar denormalised spectra
  ## (`channels * n` bins, uncoded bins zero), `blocks` the short
  ## count (1 long, `2^LM` transient). Emits `channels * n`
  ## interleaved i16.
  let n = s.n
  let channels = s.channels
  if blocks < 1 or (blocks and (blocks - 1)) != 0 or n mod blocks != 0:
    raise decodeError("opus: CELT synthesis block count out of range")
  if freq.len != channels * n:
    raise decodeError("opus: CELT synthesis spectrum size mismatch")
  if outp.len != channels * n:
    raise decodeError("opus: CELT synthesis output size mismatch")
  var pfPeriodNew = 0
  var pfGainNew = 0.0
  var pfTapsetNew = 0
  if pf.isSome:
    let p = pf.get
    if p.period < CombMinPeriod or p.period > 1022 or p.tapset < 0 or
        p.tapset > 2 or p.gain != p.gain:
      raise decodeError("opus: CELT post-filter parameters out of range")
    pfPeriodNew = p.period
    pfGainNew = p.gain
    pfTapsetNew = p.tapset
  let overlap = min(CeltOverlap48k, n)
  let window = celtOverlapWindow()
  let n2 = n div blocks
  var planar = newSeq[float64](channels * n)
  var spec = newSeq[float64](n2)
  var time = newSeq[float64](2 * n2)
  for c in 0 ..< channels:
    var acc = newSeq[float64](n + overlap)
    let blockOv = min(overlap, n2)
    let pad = (n2 - blockOv) div 2
    for b in 0 ..< blocks:
      for k in 0 ..< n2:
        spec[k] = freq[c * n + b + k * blocks]
      imdctViaRotation(spec, time)
      let base = b * n2
      for sidx in 0 ..< n2 + blockOv:
        let w =
          if sidx < blockOv: window[sidx]
          elif sidx < n2: 1.0
          else: window[n2 + blockOv - 1 - sidx]
        acc[base + sidx] += w * time[pad + sidx]
    let omOff = c * overlap
    for j in 0 ..< n:
      planar[c * n + j] = acc[j]
    for j in 0 ..< overlap:
      planar[c * n + j] += s.overlapMem[omOff + j]
      s.overlapMem[omOff + j] = acc[n + j]
  # §4.3.7.1 post-filter over [history | frame], in place.
  let period0 = max(s.pfPeriodOld, CombMinPeriod)
  let period1 = max(s.pfPeriod, CombMinPeriod)
  let shortLen = min(CeltOverlap48k, n)
  var ext = newSeq[float64](CombHistLen + n)
  for c in 0 ..< channels:
    for j in 0 ..< CombHistLen:
      ext[j] = s.hist[c * CombHistLen + j]
    for j in 0 ..< n:
      ext[CombHistLen + j] = planar[c * n + j]
    combFilter(ext, CombHistLen, period0, period1, shortLen,
      s.pfGainOld, s.pfGain, s.pfTapsetOld, s.pfTapset, window, overlap)
    if n > shortLen:
      combFilter(ext, CombHistLen + shortLen, period1,
        max(pfPeriodNew, CombMinPeriod), n - shortLen,
        s.pfGain, pfGainNew, s.pfTapset, pfTapsetNew, window, overlap)
    for j in 0 ..< n:
      planar[c * n + j] = ext[CombHistLen + j]
    let keep = min(CombHistLen, n)
    let hOff = c * CombHistLen
    for j in 0 ..< CombHistLen - keep:
      s.hist[hOff + j] = s.hist[hOff + keep + j]
    for j in 0 ..< keep:
      s.hist[hOff + CombHistLen - keep + j] =
        ext[CombHistLen + n - keep + j]
  # Parameter roll (two-deep; long frames collapse both slots).
  s.pfPeriodOld = s.pfPeriod
  s.pfGainOld = s.pfGain
  s.pfTapsetOld = s.pfTapset
  s.pfPeriod = pfPeriodNew
  s.pfGain = pfGainNew
  s.pfTapset = pfTapsetNew
  if n > shortLen:
    s.pfPeriodOld = s.pfPeriod
    s.pfGainOld = s.pfGain
    s.pfTapsetOld = s.pfTapset
  # §4.3.7.2 de-emphasis + interleaved i16.
  for c in 0 ..< channels:
    var mem = s.deemphMem[c]
    for j in 0 ..< n:
      let tmp = planar[c * n + j] + mem
      mem = DeemphCoef * tmp
      outp[j * channels + c] = sigToI16(tmp)
    s.deemphMem[c] = mem
