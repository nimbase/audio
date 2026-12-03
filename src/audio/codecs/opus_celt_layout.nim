## Opus CELT band layout — RFC 6716 §4.3 Table 55.
##
## The standard CELT layer partitions the 48 kHz MDCT spectrum into 21
## bands (band edges in Hz + bins per band per frame size). Hybrid
## frames code only bands 17..=20 (above 8 kHz); CELT-only codes all
## 21. Frame sizes map from the §3.1 TOC duration (2.5/5/10/20 ms);
## 40/60 ms frames are SILK-only and carry no CELT layer. Totals:
## CELT-only columns sum to 100/200/400/800 bins per channel, Hybrid
## to 60/120/240/480 (the MDCT itself is 120/240/480/960 samples;
## bins above 20 kHz are zero-padded by synthesis).
## Only `AudioError` escapes.

import ./opus_types
import ./../errors

const
  CeltNumBands* = 21
    ## Standard CELT band count (§4.3).
  HybridFirstCodedBand* = 17
    ## First coded band in Hybrid mode (bands 0..16 skipped).
  CeltMaxBinsPerBand* = 176'u16
    ## Largest Table 55 cell (20 ms band 20).

  CeltTable55Bins*: array[21, array[4, uint16]] = [
    [1'u16, 2, 4, 8], [1, 2, 4, 8], [1, 2, 4, 8], [1, 2, 4, 8],
    [1, 2, 4, 8], [1, 2, 4, 8], [1, 2, 4, 8], [1, 2, 4, 8],
    [2, 4, 8, 16], [2, 4, 8, 16], [2, 4, 8, 16], [2, 4, 8, 16],
    [4, 8, 16, 32], [4, 8, 16, 32], [4, 8, 16, 32],
    [6, 12, 24, 48], [6, 12, 24, 48],
    [8, 16, 32, 64],
    [12, 24, 48, 96],
    [18, 36, 72, 144],
    [22, 44, 88, 176]]
    ## Table 55 bins per band; columns are 2.5/5/10/20 ms.

  CeltTable55EdgesHz*: array[22, uint16] = [
    0'u16, 200, 400, 600, 800, 1000, 1200, 1400, 1600, 2000,
    2400, 2800, 3200, 4000, 4800, 5600, 6800, 8000, 9600,
    12000, 15600, 20000]
    ## Table 55 band edges; entry `b` starts band `b`.

type
  CeltFrameSize* = enum
    ## CELT frame size = Table 55 column (also `lm = ord`).
    cfs2_5  ## 2.5 ms, column 0 (CELT-only only).
    cfs5    ## 5 ms, column 1 (CELT-only only).
    cfs10   ## 10 ms, column 2.
    cfs20   ## 20 ms, column 3.

proc celtFrameSizeFromTenths*(tenthsMs: uint16): CeltFrameSize =
  ## Maps a §3.1 TOC duration to the CELT size; 40/60 ms have no CELT.
  case tenthsMs
  of 25: cfs2_5
  of 50: cfs5
  of 100: cfs10
  of 200: cfs20
  else: raise decodeError("opus: no CELT layer at this frame size")

proc celtFrameTenthsMs*(s: CeltFrameSize): uint16 {.inline.} =
  case s
  of cfs2_5: 25
  of cfs5: 50
  of cfs10: 100
  of cfs20: 200

proc celtBandBins*(band: int; size: CeltFrameSize): uint16 =
  ## Table 55 bins per channel for (`band`, `size`).
  if band < 0 or band >= CeltNumBands:
    raise decodeError("opus: CELT band out of range")
  CeltTable55Bins[band][size.ord]

proc celtBandStartHz*(band: int): uint16 =
  if band < 0 or band >= CeltNumBands:
    raise decodeError("opus: CELT band out of range")
  CeltTable55EdgesHz[band]

proc celtBandStopHz*(band: int): uint16 =
  if band < 0 or band >= CeltNumBands:
    raise decodeError("opus: CELT band out of range")
  CeltTable55EdgesHz[band + 1]

proc celtFirstCodedBand*(isHybrid: bool): int {.inline.} =
  ## First coded band (§4.3: Hybrid skips 0..16).
  if isHybrid: HybridFirstCodedBand else: 0

proc celtEndCodedBand*(): int {.inline.} = CeltNumBands

proc celtCodedBins*(size: CeltFrameSize; isHybrid: bool): int =
  ## Total coded bins per channel over the coded band range.
  let first = celtFirstCodedBand(isHybrid)
  for b in first ..< CeltNumBands:
    result += CeltTable55Bins[b][size.ord].int

proc celtFrameSamples*(size: CeltFrameSize): int {.inline.} =
  ## Time-domain samples per channel (48 kHz MDCT grid).
  case size
  of cfs2_5: 120
  of cfs5: 240
  of cfs10: 480
  of cfs20: 960
