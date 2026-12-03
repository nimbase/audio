## Opus CELT Laplace symbol decode — RFC 6716 §4.3.2.1.
##
## The coarse per-band energy error rides a Laplace-like distribution
## whose `{prob, decay}` come from `e_prob_model`. The decoder draws a
## 15-bit position, walks the decaying body magnitude by magnitude to
## the `LAPLACE_MINP` floor, covers the flat tail by division, resolves
## the sign, and reports the sub-interval to the range coder. The 2/1/0
## bit budget fallbacks live in the coarse-energy driver, not here.
## Only `AudioError` escapes (via the range decoder's sticky latch).

import ./opus_range

const
  LaplaceLogMinp* = 0'u32
  LaplaceMinp* = 1'u32
  LaplaceNmin* = 16'u32
  LaplaceTotal* = 32768'u32
  LaplaceDecayUnit* = 16384'u32

proc probToFs*(prob: uint8): uint32 {.inline.} =
  ## `prob` byte (Q8) to value-0 mass `fs` (Q15).
  prob.uint32 shl 7

proc decayByteToQ14*(decay: uint8): uint32 {.inline.} =
  ## `decay` byte (Q8) to geometric ratio (Q14).
  decay.uint32 shl 6

proc laplaceGetFreq1*(fs, decay: uint32): uint32 =
  ## First off-centre magnitude mass (before the floor is added).
  let ft = LaplaceTotal - LaplaceMinp * (2 * LaplaceNmin) - fs
  ((ft.uint64 * (LaplaceDecayUnit - decay).uint64) shr 15).uint32

proc ecLaplaceDecode*(d: var OpusRangeDecoder; fs, decay: uint32): int32 =
  ## Decodes one signed coarse-energy symbol.
  let fm = d.decodeBin(15)
  var val = 0'i32
  var fl = 0'u32
  var f = fs
  if fm >= f:
    val = 1
    fl = f
    f = laplaceGetFreq1(f, decay) + LaplaceMinp
    while f > LaplaceMinp and fm >= fl + 2 * f:
      f *= 2
      fl += f
      f = ((f - 2 * LaplaceMinp) * decay) shr 15
      f += LaplaceMinp
      inc val
    if f <= LaplaceMinp:
      let di = (fm - fl) shr (LaplaceLogMinp + 1)
      val += di.int32
      fl += 2 * di * LaplaceMinp
    if fm < fl + f:
      val = -val
    else:
      fl += f
  let fh = min(fl + f, LaplaceTotal)
  d.ecDecUpdate(fl, fh, LaplaceTotal)
  val
