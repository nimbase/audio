## Opus CELT anti-collapse + denormalise — RFC 6716 §4.3.5/§4.3.6.
##
## After band decode: §4.3.5 injects renormalized noise into collapsed
## short-block lines of transient frames (depth- and energy-drop
## driven, LCG-seeded, then renormalized to unit norm), and §4.3.6
## scales each unit-norm shape by `2^(log2_energy/2)` to restore the
## coded per-band energy. Only `AudioError` escapes.

import std/math
import ./opus_celt_layout
import ./opus_celt_rate
import ./opus_celt_pvq
import ./../errors

proc denormaliseGain*(log2energy: float64): float64 {.inline.} =
  ## `sqrt(2^L) = 2^(L/2)` band gain.
  pow(2.0, log2energy * 0.5)

proc denormaliseBand*(shape: openArray[float64];
    log2energy: float64): seq[float64] =
  ## Scales a unit-norm shape by the band gain.
  let g = denormaliseGain(log2energy)
  result = newSeq[float64](shape.len)
  for k in 0 ..< shape.len:
    result[k] = shape[k] * g

proc antiCollapse*(x: var openArray[float64]; plane: int;
    masks: openArray[uint8]; lm, channels, start, last: int;
    logE: array[2, array[21, float64]];
    prev1, prev2: array[2, array[21, float64]];
    pulses: array[21, int32]; seed: uint32): uint32 =
  ## §4.3.5 noise injection into collapsed lines; returns the updated
  ## seed. `logE`/`prev1`/`prev2` are per-channel band log energies
  ## (sans means); mono reads the max of both history rows.
  if channels < 1 or channels > 2:
    raise decodeError("opus: CELT channel count out of range")
  if lm < 0 or lm > 3 or start < 0 or last < start or last > CeltNumBands:
    raise decodeError("opus: CELT anti-collapse range out of range")
  let m = 1 shl lm
  # `plane` strides channels in `x`, so it must cover one full plane
  # (`m * bandEdge(21)` = m*100) and `x` must hold every channel plane;
  # the band offsets below are then in range by construction.
  if plane < m * bandEdge(CeltNumBands).int:
    raise decodeError("opus: CELT spectrum plane too short")
  if x.len < channels * plane:
    raise decodeError("opus: CELT spectrum too short")
  if masks.len < last * channels:
    raise decodeError("opus: CELT collapse masks too short")
  var s = seed
  for i in start ..< min(last, CeltNumBands):
    let n0 = bandWidth(i).int
    let depth = ((1 + pulses[i]) div (bandWidth(i) shl lm)).float64
    let thresh = 0.5 * pow(2.0, -0.125 * depth)
    let sqrt1 = 1.0 / sqrt((n0 shl lm).float64)
    for c in 0 ..< channels:
      var p1 = prev1[c][i]
      var p2 = prev2[c][i]
      if channels == 1:
        p1 = max(p1, prev1[1][i])
        p2 = max(p2, prev2[1][i])
      let ediff = max(logE[c][i] - min(p1, p2), 0.0)
      var r = 2.0 * pow(2.0, -ediff)
      if lm == 3:
        r *= sqrt(2.0)
      r = min(r, thresh) * sqrt1
      let bandOff = c * plane + m * bandEdge(i).int
      var renorm = false
      for k in 0 ..< (1 shl lm):
        if (masks[i * channels + c] and (1'u8 shl k)) == 0:
          for j in 0 ..< n0:
            s = celtLcgRand(s)
            x[bandOff + (j shl lm) + k] =
              if (s and 0x8000) != 0: r else: -r
          renorm = true
      if renorm:
        var seg = newSeq[float64](n0 shl lm)
        for k in 0 ..< n0 shl lm:
          seg[k] = x[bandOff + k]
        renormaliseVector(seg, 1.0)
        for k in 0 ..< n0 shl lm:
          x[bandOff + k] = seg[k]
  s
