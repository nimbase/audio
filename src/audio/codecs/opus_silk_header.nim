## Opus SILK packet-level header bits (RFC 6716 §4.2.3 + §4.2.4).
##
## Entry point downstream of the range coder for every LP-bearing Opus
## frame: per-channel VAD bits plus the global LBRR flag (§4.2.3, all
## uniform binary symbols), then — on 40/60 ms frames with the global
## flag set — the Table 4 per-frame LBRR set (§4.2.4). Bitstream order
## follows §4.2.2 Figures 15/16 (mid, then side; per-frame sets
## mid-then-side). Corrupt input latches the range decoder's sticky
## flag; malformed counts raise `ekDecode`.

import ./opus_range
import ./../errors

const
  SilkMaxFramesPerChannel* = 3
    ## §4.2.2: at most three 20 ms SILK frames per 60 ms Opus frame.

  Lbrr40msIcdf*: array[3, uint8] = [203'u8, 150, 0]
    ## Table 4 row 1 (`{0, 53, 53, 150}/256`), leading-zero truncated
    ## per §4.1.3.3: caller adds 1 to the decoded symbol.

  Lbrr60msIcdf*: array[7, uint8] = [215'u8, 195, 166, 125, 110, 82, 0]
    ## Table 4 row 2 (`{0, 41, 20, 29, 41, 15, 28, 82}/256`),
    ## leading-zero truncated; caller adds 1.

type
  SilkChannelHeader* = object
    ## One channel's §4.2.3 header: VAD bitmap (bit `i` = SILK frame
    ## `i` coded as active speech) plus the global LBRR flag.
    vadFlags*: uint8
    lbrrFlag*: bool

  SilkHeaderBits* = object
    ## Decoded §4.2.3 + §4.2.4 header for one SILK-bearing Opus frame.
    numSilkFrames*: int
    mid*: SilkChannelHeader
    side*: SilkChannelHeader ## Valid only when `stereo`.
    stereo*: bool
    lbrrMid*: uint8  ## Per-frame LBRR bitmap, mid channel.
    lbrrSide*: uint8 ## Per-frame LBRR bitmap, side channel (mono: 0).

proc decodeChannelHeader(d: var OpusRangeDecoder;
    numSilkFrames: int): SilkChannelHeader =
  var vad = 0'u8
  for i in 0 ..< numSilkFrames:
    vad = vad or (d.decBitLogp(1).uint8 shl i.uint8)
  SilkChannelHeader(vadFlags: vad, lbrrFlag: d.decBitLogp(1) != 0)

proc decodePerFrameLbrr(d: var OpusRangeDecoder;
    numSilkFrames: int): uint8 =
  ## One channel's §4.2.4 set; caller guarantees 2 or 3 frames and a
  ## set global flag, so value 0 is excluded and the +1 offset applies.
  if numSilkFrames == 2:
    (d.decIcdf(Lbrr40msIcdf, 8) + 1).uint8
  else:
    (d.decIcdf(Lbrr60msIcdf, 8) + 1).uint8

proc decodeSilkHeader*(d: var OpusRangeDecoder; numSilkFrames: int;
    stereo: bool): SilkHeaderBits =
  ## Decodes §4.2.3 + §4.2.4 for one SILK-bearing Opus frame.
  if numSilkFrames < 1 or numSilkFrames > SilkMaxFramesPerChannel:
    raise decodeError("opus: invalid SILK frame count")
  let mid = decodeChannelHeader(d, numSilkFrames)
  var side = SilkChannelHeader(vadFlags: 0, lbrrFlag: false)
  if stereo:
    side = decodeChannelHeader(d, numSilkFrames)
  var lbrrMid = 0'u8
  var lbrrSide = 0'u8
  if numSilkFrames == 1:
    # The global flag IS the per-frame flag (no symbol coded).
    lbrrMid = if mid.lbrrFlag: 1'u8 else: 0'u8
    if stereo:
      lbrrSide = if side.lbrrFlag: 1'u8 else: 0'u8
  else:
    if mid.lbrrFlag:
      lbrrMid = decodePerFrameLbrr(d, numSilkFrames)
    if stereo and side.lbrrFlag:
      lbrrSide = decodePerFrameLbrr(d, numSilkFrames)
  SilkHeaderBits(numSilkFrames: numSilkFrames, mid: mid, side: side,
    stereo: stereo, lbrrMid: lbrrMid, lbrrSide: lbrrSide)

proc midVad*(h: SilkHeaderBits; idx: int): bool {.inline.} =
  idx >= 0 and idx < h.numSilkFrames and
    ((h.mid.vadFlags shr idx.uint8) and 1) == 1

proc sideVad*(h: SilkHeaderBits; idx: int): bool {.inline.} =
  h.stereo and idx >= 0 and idx < h.numSilkFrames and
    ((h.side.vadFlags shr idx.uint8) and 1) == 1

proc midHasLbrr*(h: SilkHeaderBits; idx: int): bool {.inline.} =
  idx >= 0 and idx < h.numSilkFrames and
    ((h.lbrrMid shr idx.uint8) and 1) == 1

proc sideHasLbrr*(h: SilkHeaderBits; idx: int): bool {.inline.} =
  h.stereo and idx >= 0 and idx < h.numSilkFrames and
    ((h.lbrrSide shr idx.uint8) and 1) == 1
