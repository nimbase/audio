## Opus CELT frame header — RFC 6716 Table 56 prefix (§4.3.7.1/§4.3.1).
##
## The first Table-56 symbols of a CELT frame, in order: the silence
## rule (exhausted budget, or the 1-bit flag when exactly one bit is
## consumed), the §4.3.7.1 post-filter parameters (CELT-only only:
## octave/period/gain/tapset with the +2-bit tapset gate), and the
## transient + intra flags (each a 3-bit iCDF, transient only when
## `lm > 0`). Budget gates use whole-bit `tell()` against the frame
## bit total. Only `AudioError` escapes.

import ./opus_range
import ./../errors

const
  CeltFlagIcdf*: array[2, uint8] = [1'u8, 0]
    ## Transient/intra flag iCDF (`{1, 1}/2` PDF).
  CeltTapsetIcdf*: array[3, uint8] = [2'u8, 1, 0]
    ## Post-filter tapset iCDF.

type
  CeltPostFilter* = object
    ## §4.3.7.1 post-filter parameters.
    period*: int   ## Long-term pitch period, 15..=1022.
    gain*: float64 ## `0.09375 * (qg + 1)`.
    tapset*: int   ## 0..=2.

  CeltFrameHeader* = object
    ## Decoded Table-56 prefix.
    silence*: bool
    postFilter*: bool
    post*: CeltPostFilter
    transient*: bool
    intra*: bool

proc decodeCeltSilence*(d: var OpusRangeDecoder;
    totalBits: int): bool =
  ## Silence rule: exhausted budget, else the 1-bit flag at tell == 1.
  let t = d.tell().int
  if t >= totalBits:
    true
  elif t == 1:
    d.decBitLogp(15) == 1
  else:
    false

proc decodeCeltPostFilter*(d: var OpusRangeDecoder; start: int;
    totalBits: int): tuple[present: bool; pf: CeltPostFilter] =
  ## §4.3.7.1 parameters (call only when `start == 0` and at least 16
  ## bits remain; otherwise absent without consuming).
  if start != 0 or d.tell().int + 16 > totalBits:
    return (false, CeltPostFilter())
  if d.decBitLogp(1) != 1:
    return (false, CeltPostFilter())
  let octave = d.decUint(6).int
  let period = ((16 shl octave) + d.decBits(4 + octave.uint32).int) - 1
  let qg = d.decBits(3)
  let tapset =
    if d.tell().int + 2 <= totalBits: d.decIcdf(CeltTapsetIcdf, 2).int
    else: 0
  (true, CeltPostFilter(period: period,
    gain: 0.09375 * (qg.float64 + 1.0), tapset: tapset))

proc decodeCeltTransient*(d: var OpusRangeDecoder; lm: int;
    totalBits: int): bool =
  ## Transient flag (only when `lm > 0` and 3 bits remain).
  if lm > 0 and d.tell().int + 3 <= totalBits:
    d.decIcdf(CeltFlagIcdf, 3) == 1
  else:
    false

proc decodeCeltIntra*(d: var OpusRangeDecoder;
    totalBits: int): bool =
  ## Intra flag (whenever 3 bits remain).
  if d.tell().int + 3 <= totalBits:
    d.decIcdf(CeltFlagIcdf, 3) == 1
  else:
    false

proc decodeCeltFrameHeader*(d: var OpusRangeDecoder; start, lm: int;
    totalBits: int): CeltFrameHeader =
  ## Full Table-56 prefix in order (silence short-circuits the rest).
  if decodeCeltSilence(d, totalBits):
    return CeltFrameHeader(silence: true)
  let (present, pf) = decodeCeltPostFilter(d, start, totalBits)
  let tr = decodeCeltTransient(d, lm, totalBits)
  let intra = decodeCeltIntra(d, totalBits)
  if d.hasError():
    raise decodeError("opus: corrupt CELT frame header")
  CeltFrameHeader(silence: false, postFilter: present, post: pf,
    transient: tr, intra: intra)
