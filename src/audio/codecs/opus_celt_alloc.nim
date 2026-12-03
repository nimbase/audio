## Opus CELT static allocation + caps — RFC 6716 §4.3.3 Table 57.
##
## The Table 57 `alloc[band][q]` grid (Q5 1/32-bit per MDCT bin)
## converts to per-band bits via
## `(channels * N * alloc) << LM >> 2`; the `cache_caps50` table
## converts to per-band caps via `((caps + 64) * channels * N) / 4`.
## Only `AudioError` escapes.

import ./opus_celt_layout
import ./../errors

const
  StaticAllocQCount* = 11

  StaticAlloc*: array[21, array[11, uint8]] = [
    [0'u8, 90, 110, 118, 126, 134, 144, 152, 162, 172, 200],
    [0, 80, 100, 110, 119, 127, 137, 145, 155, 165, 200],
    [0, 75, 90, 103, 112, 120, 130, 138, 148, 158, 200],
    [0, 69, 84, 93, 104, 114, 124, 132, 142, 152, 200],
    [0, 63, 78, 86, 95, 103, 113, 123, 133, 143, 200],
    [0, 56, 71, 80, 89, 97, 107, 117, 127, 137, 200],
    [0, 49, 65, 75, 83, 91, 101, 111, 121, 131, 200],
    [0, 40, 58, 70, 78, 85, 95, 105, 115, 125, 200],
    [0, 34, 51, 65, 72, 78, 88, 98, 108, 118, 198],
    [0, 29, 45, 59, 66, 72, 82, 92, 102, 112, 193],
    [0, 20, 39, 53, 60, 66, 76, 86, 96, 106, 188],
    [0, 18, 32, 47, 54, 60, 70, 80, 90, 100, 183],
    [0, 10, 26, 40, 47, 54, 64, 74, 84, 94, 178],
    [0, 0, 20, 31, 39, 47, 57, 67, 77, 87, 173],
    [0, 0, 12, 23, 32, 41, 51, 61, 71, 81, 168],
    [0, 0, 0, 15, 25, 35, 45, 55, 65, 75, 163],
    [0, 0, 0, 4, 17, 29, 39, 49, 59, 69, 158],
    [0, 0, 0, 0, 12, 23, 33, 43, 53, 63, 153],
    [0, 0, 0, 0, 1, 16, 26, 36, 46, 56, 148],
    [0, 0, 0, 0, 0, 10, 15, 20, 30, 45, 129],
    [0, 0, 0, 0, 0, 1, 1, 1, 1, 20, 104]]
    ## Table 57 rows (band) × columns (`q` 0..10).

  CacheCaps50*: array[168, uint8] = [
    224'u8, 224, 224, 224, 224, 224, 224, 224, 160, 160, 160, 160, 185, 185, 185, 178, 178, 168, 134, 61, 37,
    224, 224, 224, 224, 224, 224, 224, 224, 240, 240, 240, 240, 207, 207, 207, 198, 198, 183, 144, 66, 40,
    160, 160, 160, 160, 160, 160, 160, 160, 185, 185, 185, 185, 193, 193, 193, 183, 183, 172, 138, 64, 38,
    240, 240, 240, 240, 240, 240, 240, 240, 207, 207, 207, 207, 204, 204, 204, 193, 193, 180, 143, 66, 40,
    185, 185, 185, 185, 185, 185, 185, 185, 193, 193, 193, 193, 193, 193, 193, 183, 183, 172, 138, 65, 39,
    207, 207, 207, 207, 207, 207, 207, 207, 204, 204, 204, 204, 201, 201, 201, 188, 188, 176, 141, 66, 40,
    193, 193, 193, 193, 193, 193, 193, 193, 193, 193, 193, 193, 194, 194, 194, 184, 184, 173, 139, 65, 39,
    204, 204, 204, 204, 204, 204, 204, 204, 201, 201, 201, 201, 198, 198, 198, 187, 187, 175, 140, 66, 40]
    ## `cache_caps50`, row `2*LM + stereo`.

  InitCapsBias* = 64'u32
  InitCapsDivisor* = 4'u32

proc staticAllocCell*(band, q: int): uint8 =
  ## Table 57 cell (`band` 0..20, `q` 0..10).
  if band < 0 or band >= CeltNumBands:
    raise decodeError("opus: CELT band out of range")
  if q < 0 or q >= StaticAllocQCount:
    raise decodeError("opus: CELT quality column out of range")
  StaticAlloc[band][q]

proc staticAllocBits*(band, q: int; channels: uint32; nBins: uint32;
    lm: int): uint32 =
  ## Per-band bit allocation in 1/8 bits:
  ## `(channels * N * alloc) << LM >> 2`.
  if lm < 0 or lm > 3:
    raise decodeError("opus: CELT LM out of range")
  if channels == 0 or channels > 2:
    raise decodeError("opus: CELT channel count out of range")
  let cell = staticAllocCell(band, q).uint32
  ((channels * nBins * cell) shl lm) shr 2

proc cacheCapsValue*(lm: int; stereo: bool; band: int): uint8 =
  ## Raw `cache_caps50` byte for (`LM`, stereo, `band`).
  if lm < 0 or lm > 3:
    raise decodeError("opus: CELT LM out of range")
  if band < 0 or band >= CeltNumBands:
    raise decodeError("opus: CELT band out of range")
  let row = 2 * lm + (if stereo: 1 else: 0)
  CacheCaps50[row * CeltNumBands + band]

proc capForBandBits*(lm: int; stereo: bool; band: int;
    channels: uint32; nBins: uint32): uint32 =
  ## Per-band cap in 1/8 bits: `((caps + 64) * channels * N) / 4`.
  if channels == 0 or channels > 2:
    raise decodeError("opus: CELT channel count out of range")
  let caps = cacheCapsValue(lm, stereo, band).uint32
  ((caps + InitCapsBias) * channels * nBins) div InitCapsDivisor
