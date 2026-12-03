## Opus CELT band boosts — RFC 6716 §4.3.3 dynamic allocation.
##
## Walks the coded band window: per band the quanta is
## `min(8*N, max(48, N))` 1/8 bits over the band's MDCT bins across
## all channels; the inner loop reads boost bits while
## `tell_frac + logp*8 < total_bits` (shrinking budget) and
## `boost < cap`, dropping the loop logp to 1 after the first boost;
## a boosted band discounts the cross-band `dynalloc_logp` (6 → 2
## floor). Reports per-band boosts plus the `total_boost` the trim
## gate consumes. Only `AudioError` escapes.

import ./opus_range
import ./../errors

const
  DynallocLogpInit* = 6'u32
  DynallocLogpMin* = 2'u32
  DynallocLoopLogpAfterFirst* = 1'u32
  BandBoostQuantaFloor* = 48'u32
  BandBoostQuantaCeilMult* = 8'u32

type
  BandBoost* = object
    ## One band's boost result (1/8 bits + bits read).
    boostEighth*: uint32
    bitsRead*: uint32

  BandBoostOutcome* = object
    perBand*: seq[BandBoost]
    totalBoostEighth*: uint32
    totalBitsEighth*: uint32
    dynallocLogpFinal*: uint32

proc bandBoostQuanta*(nBins: uint32): uint32 =
  ## `min(8*N, max(48, N))` in 1/8 bits (0 for zero bins).
  let floored = if nBins > BandBoostQuantaFloor: nBins
    else: BandBoostQuantaFloor
  let ceiling = BandBoostQuantaCeilMult * nBins
  if ceiling < floored: ceiling else: floored

proc decodeBandBoosts*(d: var OpusRangeDecoder; start, last: int;
    caps: openArray[uint32]; nBins: openArray[uint32];
    frameBytes: uint32): BandBoostOutcome =
  ## §4.3.3 boost loop over bands `start..<last`.
  if start > last:
    raise decodeError("opus: CELT boost window inverted")
  let n = last - start
  if n == 0:
    raise decodeError("opus: empty CELT boost window")
  if caps.len != n or nBins.len != n:
    raise decodeError("opus: CELT boost table length mismatch")
  var totalBits = frameBytes * 64'u32
  var totalBoost = 0'u32
  var dynallocLogp = DynallocLogpInit
  var perBand: seq[BandBoost] = @[]
  for i in 0 ..< n:
    let cap = caps[i]
    let quanta = bandBoostQuanta(nBins[i])
    var boost = 0'u32
    var loopLogp = dynallocLogp
    var bitsRead = 0'u32
    while true:
      # Saturating gate: room for this symbol under the shrinking
      # budget, and headroom under the cap.
      let logpEighth = loopLogp * 8'u32
      let projected = d.tellFrac() + logpEighth
      if projected >= totalBits:
        break
      if boost >= cap:
        break
      let bit = d.decBitLogp(loopLogp)
      inc bitsRead
      if bit == 0:
        break
      boost += quanta
      totalBoost += quanta
      totalBits -= min(quanta, totalBits)
      loopLogp = DynallocLoopLogpAfterFirst
    if boost > 0 and dynallocLogp > DynallocLogpMin:
      dec dynallocLogp
    perBand.add(BandBoost(boostEighth: boost, bitsRead: bitsRead))
    if d.hasError():
      raise decodeError("opus: corrupt CELT band boosts")
  BandBoostOutcome(perBand: perBand, totalBoostEighth: totalBoost,
    totalBitsEighth: totalBits, dynallocLogpFinal: dynallocLogp)
