## Opus SILK synthesis core — RFC 6716 §4.2.7.9 in §A fixed point.
##
## Reconstructs time-domain samples at the internal SILK rate from a
## fully decoded frame: §4.2.7.9.1 LTP synthesis (re-whitening of the
## carried output history at subframe 0 — and subframe 2 of an
## interpolation-split 20 ms frame — gain-change rescaling, 5-tap Q7
## long-term prediction with the +2 truncation bias) followed by
## §4.2.7.9.2 LPC synthesis (Q14 short-term filter with per-gain-change
## `gain_adj_Q16` state rescaling, `SAT16(round(sLPC*Gain>>24))`
## output). All arithmetic mirrors the §A listing's wrapping
## integer ops exactly; PLC/CNG concealment arrives in a later step,
## so this path covers cleanly decoded frames only.
## Only `AudioError` escapes.

import std/bitops
import std/options
import ./opus
import ./opus_silk_frame
import ./../errors

const
  SilkLtpOrder* = 5
  SilkMaxLpcOrder* = 16
  SilkMaxFrameLen* = 320
  SilkMaxSubLen* = 80
  SilkOutBufLen* = SilkMaxFrameLen + 2 * SilkMaxSubLen

type
  SilkSynthState* = object
    ## Cross-frame §4.2.7.9 histories for one channel.
    bw*: OpusSilkBandwidth
    fsKhz*: int
    lpcOrder*: int
    outBuf*: array[SilkOutBufLen, int16]
    sLpcQ14*: array[SilkMaxLpcOrder, int32]
    prevGainQ16*: int32

  SilkSynthFrame* = object
    ## One frame's synthesis parameters (bitstream-derived).
    sig*: SilkSignalType
    gainsQ16*: array[4, uint32]
    numSubframes*: int ## 2 (10 ms) or 4 (20 ms).
    pitchLags*: array[4, int32]      ## Voiced only.
    tapsQ7*: array[4, array[5, int8]] ## Voiced only.
    ltpScalingQ14*: int32
    aQ12Second*: array[16, int32]
    aQ12First*: Option[array[16, int32]] ## Split 20 ms first half.
    nlsfInterp*: bool ## w_Q2 < 4 split in force.
    eQ23*: array[320, int32]
    eLen*: int

proc newSilkSynthState*(bw: OpusSilkBandwidth): SilkSynthState =
  ## Fresh zeroed state (decoders start/reset here).
  let (fs, order) =
    case bw
    of osbNb: (8, 10)
    of osbMb: (12, 10)
    of osbWb: (16, 16)
  SilkSynthState(bw: bw, fsKhz: fs, lpcOrder: order,
    prevGainQ16: 65536)

proc resetSilkSynth*(s: var SilkSynthState) {.inline.} =
  ## Clears histories (§4.5.2 decoder reset).
  s.outBuf = default(array[SilkOutBufLen, int16])
  s.sLpcQ14 = default(array[SilkMaxLpcOrder, int32])
  s.prevGainQ16 = 65536

# ------------------------------------------------- Fixed-point ops ---

proc uabs32*(a: int32): uint32 {.inline.} =
  ## Magnitude without the `abs(low(int32))` overflow defect.
  if a == low(int32): 0x80000000'u32 else: abs(a).uint32

proc smulwb*(a, b: int32): int32 {.inline.} =
  ## `(a * low16(b)) >> 16` (truncating, §A `silk_SMLAWB` core).
  ((a.int64 * cast[int16](b and 0xFFFF).int64) shr 16).int32

proc smlawb*(a, b, c: int32): int32 {.inline.} =
  a +% smulwb(b, c)

proc smulbb*(a, b: int32): int32 {.inline.} =
  cast[int16](a and 0xFFFF).int32 *% cast[int16](b and 0xFFFF).int32

proc smlabb*(a, b, c: int32): int32 {.inline.} =
  a +% smulbb(b, c)

proc smmul*(a, b: int32): int32 {.inline.} =
  cast[int32]((a.int64 * b.int64) shr 32)

proc rshiftRound*(a: int32; shift: int): int32 {.inline.} =
  ## Rounding right shift (`shift >= 1`).
  if shift == 1: (a shr 1) + (a and 1)
  else: ((a shr (shift - 1)) + 1) shr 1

proc sat16*(a: int32): int16 {.inline.} =
  clamp(a, -32768, 32767).int16

proc smulww*(a, b: int32): int32 {.inline.} =
  smulwb(a, b) +% (a *% rshiftRound(b, 16))

proc lshiftSat32*(a: int32; shift: int): int32 {.inline.} =
  let lo = low(int32) shr shift
  let hi = high(int32) shr shift
  clamp(a, lo, hi) shl shift

proc inverse32VarQ*(b32: int32; qres: int): int32 =
  ## Listing `silk_INVERSE32_varQ`.
  let head = (countLeadingZeroBits(uabs32(b32)).int) - 1
  let nrm = b32 shl head
  let inv = (high(int32) shr 2) div (nrm shr 16)
  var res = inv shl 16
  let err = ((1'i32 shl 29) -% smulwb(nrm, inv)) shl 3
  res = res +% smulwb(err, inv) +% (err *% rshiftRound(inv, 16))
  let lshift = 61 - head - qres
  if lshift <= 0: lshiftSat32(res, -lshift)
  elif lshift < 32: res shr lshift
  else: 0

proc div32VarQ*(a32, b32: int32; qres: int): int32 =
  ## Listing `silk_DIV32_varQ`.
  let aHead = (countLeadingZeroBits(uabs32(a32)).int) - 1
  let aNrm = a32 shl aHead
  let bHead = (countLeadingZeroBits(uabs32(b32)).int) - 1
  let bNrm = b32 shl bHead
  let inv = (high(int32) shr 2) div (bNrm shr 16)
  var res = smulwb(aNrm, inv)
  let aRes = aNrm -% cast[int32]((cast[uint32](smmul(bNrm, res)) shl 3))
  res = smlawb(res, aRes, inv)
  let lshift = 29 + aHead - bHead - qres
  if lshift < 0: lshiftSat32(res, -lshift)
  elif lshift < 32: res shr lshift
  else: 0

proc lpcAnalysisFilter*(output: var openArray[int16];
    input: openArray[int16]; aQ12: openArray[int16]; order: int) =
  ## Listing `silk_LPC_analysis_filter` (re-whitening).
  let n = output.len
  for ix in order ..< n:
    var acc = 0'i32
    for j in 0 ..< order:
      acc = smlabb(acc, input[ix - 1 - j].int32, aQ12[j].int32)
    acc = (input[ix].int32 shl 12) -% acc
    output[ix] = sat16(rshiftRound(acc, 12))
  for k in 0 ..< order:
    output[k] = 0

# ------------------------------------------------------- Synthesis ---

proc synthSilkFrame*(s: var SilkSynthState;
    f: SilkSynthFrame): seq[int16] =
  ## Reconstructs one decoded SILK frame at the internal rate.
  let nb = f.numSubframes
  if nb != 2 and nb != 4:
    raise decodeError("opus: invalid SILK subframe count")
  let subLen = 5 * s.fsKhz
  let frameLen = nb * subLen
  let memLen = 20 * s.fsKhz
  let order = s.lpcOrder
  if f.eLen < frameLen:
    raise decodeError("opus: short SILK excitation")
  let voiced = f.sig == stVoiced
  if voiced:
    for k in 0 ..< nb:
      if f.pitchLags[k] < 1 or f.pitchLags[k] > 360:
        raise decodeError("opus: pitch lag out of range")
  var aQ12: array[2, array[16, int16]]
  for k in 0 ..< order:
    aQ12[1][k] = clamp(f.aQ12Second[k], -32768, 32767).int16
  if f.aQ12First.isSome:
    let first = f.aQ12First.get
    for k in 0 ..< order:
      aQ12[0][k] = clamp(first[k], -32768, 32767).int16
  else:
    aQ12[0] = aQ12[1]
  var xq = newSeq[int16](frameLen)
  var sLtp: array[320, int16]
  var sLtpQ15: array[640, int32]
  var resQ14: array[80, int32]
  var sLpc: array[80 + 16, int32]
  for k in 0 ..< SilkMaxLpcOrder:
    sLpc[k] = s.sLpcQ14[k]
  var bufIdx = memLen
  var lag = 0'i32
  for k in 0 ..< nb:
    let a = aQ12[k shr 1]
    var bQ14: array[5, int32]
    if voiced:
      for t in 0 ..< 5:
        bQ14[t] = f.tapsQ7[k][t].int32 shl 7
    let gainQ16 = cast[int32](f.gainsQ16[k])
    if gainQ16 <= 0:
      raise decodeError("opus: non-positive SILK gain")
    let gainQ10 = gainQ16 shr 6
    var invGain = inverse32VarQ(gainQ16, 47)
    let gainAdj =
      if gainQ16 != s.prevGainQ16:
        let adj = div32VarQ(s.prevGainQ16, gainQ16, 16)
        for t in 0 ..< 16:
          sLpc[t] = smulww(adj, sLpc[t])
        adj
      else: 1'i32 shl 16
    s.prevGainQ16 = gainQ16
    if voiced:
      lag = f.pitchLags[k]
      if k == 0 or (k == 2 and f.nlsfInterp):
        let start = memLen - lag.int - order - 2
        if start <= 0:
          raise decodeError("opus: LTP history underrun")
        if k == 2:
          for i in 0 ..< 2 * subLen:
            s.outBuf[memLen + i] = xq[i]
        let region = memLen - start
        var white: array[320, int16]
        var src: array[320, int16]
        for i in 0 ..< region:
          src[i] = s.outBuf[start + i]
        lpcAnalysisFilter(
          white.toOpenArray(0, region - 1),
          src.toOpenArray(0, region - 1),
          a.toOpenArray(0, order - 1), order)
        for i in 0 ..< region:
          sLtp[start + i] = white[i]
        if k == 0:
          invGain = smulwb(invGain,
            cast[int16](f.ltpScalingQ14 and 0xFFFF)) shl 2
        for i in 0 ..< lag.int + 2:
          sLtpQ15[bufIdx - i - 1] =
            smulwb(invGain, sLtp[memLen - i - 1].int32)
      elif gainAdj != 1'i32 shl 16:
        for i in 0 ..< lag.int + 2:
          sLtpQ15[bufIdx - i - 1] =
            smulww(gainAdj, sLtpQ15[bufIdx - i - 1])
    let excBase = k * subLen
    if voiced:
      let predBase = bufIdx - lag.int + 2
      for i in 0 ..< subLen:
        let pi = predBase + i
        var pred = 2'i32
        for t in 0 ..< 5:
          pred = smlawb(pred, sLtpQ15[pi - t], bQ14[t])
        resQ14[i] = (f.eQ23[excBase + i] shl 6) +% (pred shl 1)
        sLtpQ15[bufIdx] = resQ14[i] shl 1
        inc bufIdx
    else:
      for i in 0 ..< subLen:
        resQ14[i] = f.eQ23[excBase + i] shl 6
    for i in 0 ..< subLen:
      var pred = (order shr 1).int32
      for j in 0 ..< order:
        pred = smlawb(pred, sLpc[16 + i - 1 - j], a[j].int32)
      sLpc[16 + i] = resQ14[i] +% (pred shl 4)
      xq[excBase + i] = sat16(rshiftRound(smulww(sLpc[16 + i],
        gainQ10), 8))
    for t in 0 ..< SilkMaxLpcOrder:
      sLpc[t] = sLpc[subLen + t]
  for k in 0 ..< SilkMaxLpcOrder:
    s.sLpcQ14[k] = sLpc[k]
  let mv = memLen - frameLen
  for k in 0 ..< mv:
    s.outBuf[k] = s.outBuf[frameLen + k]
  for k in 0 ..< frameLen:
    s.outBuf[mv + k] = xq[k]
  xq
