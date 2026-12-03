## Opus SILK stereo unmixing — RFC 6716 §4.2.8 (`silk_stereo_MS_to_LR`).
##
## Converts the decoded mid/side `out[]` signals to left/right with
## the §4.2.7.1 Q13 weights: the side channel is predicted from a
## low-passed mid term `p0 = (mid[i-2] + 2*mid[i-1] + mid[i]) / 4`
## and the unfiltered one-sample-delayed mid, then
## `left = clamp(-1, (1+w1)*mid[i-1] + side[i-1] + w0*p0, 1)`,
## `right = clamp(-1, (1-w1)*mid[i-1] − side[i-1] − w0*p0, 1)`.
## The first `n1` samples (64 NB / 96 MB / 128 WB) interpolate the
## weights from the previous frame's pair to the current pair; the
## rest use the current weights. An uncoded side channel (§4.2.7.2)
## reads as zero everywhere including history. Trailing samples and
## weights carry across frames; reset zeroes everything. The
## formulation is floating-point per the RFC narrative (the
## implementation notes bit-exactness is not required here).
## Only `AudioError` escapes.

import ./opus
import ./../errors

proc interpPhaseSamples*(bw: OpusSilkBandwidth): int =
  ## §4.2.8 interpolation length `n1` (~8 ms at the internal rate).
  case bw
  of osbNb: 64
  of osbMb: 96
  of osbWb: 128

type
  StereoUnmixState* = object
    ## Cross-frame §4.2.8 history for one SILK channel pair.
    midHist*: array[2, float32] ## `mid[j-2]`, `mid[j-1]`.
    sideHist*: float32          ## `side[j-1]`.
    prevW0Q13*: int32 ## Previous frame's `w0_Q13`.
    prevW1Q13*: int32 ## Previous frame's `w1_Q13`.

proc resetStereoUnmix*(s: var StereoUnmixState) {.inline.} =
  ## Post-reset values: zero history and weights.
  s.midHist = [0'f32, 0]
  s.sideHist = 0
  s.prevW0Q13 = 0
  s.prevW1Q13 = 0

proc stereoMsToLr*(bw: OpusSilkBandwidth; mid: openArray[float32];
    side: openArray[float32]; hasSide: bool; w0Q13, w1Q13: int32;
    s: var StereoUnmixState;
    left, right: var openArray[float32]) =
  ## Unmixes one frame of `mid` (+ optional `side`) into `left`/`right`
  ## (all length `n2`, the frame sample count).
  let n2 = mid.len
  if n2 == 0:
    raise decodeError("opus: empty stereo frame")
  if hasSide and side.len != n2:
    raise decodeError("opus: stereo channel length mismatch")
  if left.len != n2 or right.len != n2:
    raise decodeError("opus: stereo output length mismatch")
  let n1 = interpPhaseSamples(bw)
  # Same op order as the reference: base divides the stored Q13 by
  # 8192 (exact, power of two); the step divides the Q13 difference
  # by (8192 * n1) with a single rounding. All `'f32`-suffixed so
  # every intermediate stays single-precision like the reference.
  let w0Base = s.prevW0Q13.float32 / 8192'f32
  let w1Base = s.prevW1Q13.float32 / 8192'f32
  let w0Step = (w0Q13.float32 - s.prevW0Q13.float32) /
    (8192'f32 * n1.float32)
  let w1Step = (w1Q13.float32 - s.prevW1Q13.float32) /
    (8192'f32 * n1.float32)
  let midM2 = s.midHist[0]
  let midM1 = s.midHist[1]
  let sideM1 = if hasSide: s.sideHist else: 0'f32
  for i in 0 ..< n2:
    let ramp = min(i, n1).float32
    let w0 = w0Base + ramp * w0Step
    let w1 = w1Base + ramp * w1Step
    let mI = mid[i]
    let mI1 = if i >= 1: mid[i - 1] else: midM1
    let mI2 =
      if i == 0: midM2
      elif i == 1: midM1
      else: mid[i - 2]
    let sI1 =
      if not hasSide: 0'f32
      elif i >= 1: side[i - 1]
      else: sideM1
    let p0 = (mI2 + 2 * mI1 + mI) / 4
    left[i] = clamp((1 + w1) * mI1 + sI1 + w0 * p0, -1'f32, 1)
    right[i] = clamp((1 - w1) * mI1 - sI1 - w0 * p0, -1'f32, 1)
  if n2 >= 2:
    s.midHist = [mid[n2 - 2], mid[n2 - 1]]
  else:
    s.midHist = [midM1, mid[n2 - 1]]
  s.sideHist = if hasSide: side[n2 - 1] else: 0
  s.prevW0Q13 = w0Q13
  s.prevW1Q13 = w1Q13
