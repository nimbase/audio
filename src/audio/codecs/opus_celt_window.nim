## Opus CELT inverse-MDCT overlap window — RFC 6716 §4.3.7.
##
## The squared-double-sine Vorbis-derived ramp
## `W(n) = sin((pi/2) * sin((pi/2) * (n + 1/2) / L)^2)`, power
## complementary (`W(n)^2 + W(L-1-n)^2 = 1`). CELT fixes the overlap
## at 120 samples (2.5 ms at 48 kHz) for every frame size; the
## zero-padded middle of the basic window is handled by the synthesis
## consumer. Only `AudioError` escapes.

import std/math
import ./../errors

const
  CeltBasicWindowLen* = 240
  CeltOverlap48k* = 120

proc celtWindowTap*(n, len: int): float64 =
  ## One window tap for `0 <= n < len`.
  if len <= 0:
    raise decodeError("opus: CELT window length out of range")
  if n < 0 or n >= len:
    raise decodeError("opus: CELT window position out of range")
  let t = (n.float64 + 0.5) / len.float64
  let inner = sin(PI / 2.0 * t)
  sin(PI / 2.0 * inner * inner)

proc celtOverlapWindow*(): array[CeltOverlap48k, float64] =
  ## The fixed 120-sample CELT overlap ramp.
  for n in 0 ..< CeltOverlap48k:
    result[n] = celtWindowTap(n, CeltOverlap48k)

proc celtBasicWindow*(): array[CeltBasicWindowLen, float64] =
  ## The full-overlap 240-sample basic window (§4.3.7 prose form).
  for n in 0 ..< CeltBasicWindowLen:
    result[n] = celtWindowTap(n, CeltBasicWindowLen)
