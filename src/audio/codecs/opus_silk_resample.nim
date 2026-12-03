## Opus SILK resampler to 48 kHz — RFC 6716 §4.2.9 (`UF` path).
##
## The §A reference listing's decoder-side resampler for the three
## SILK internal rates (8/12/16 kHz → 48 kHz): a 1 ms
## delay-compensation buffer (Table: NB 0, MB 4, WB 7 input samples),
## 2× upsampling by a pair of 3-section allpass chains (even/odd
## phases, Q10 state), then fractional-phase 8-tap FIR interpolation
## from the 2× signal in 10 ms batches with 8 carried history
## samples. Fixed point throughout, mirroring the listing exactly —
## the FNV-1a64 digests in the test suite pin bit-exactness against
## the reference implementation's rate matrix.
## Only `AudioError` escapes.

import ./opus_types
import ./opus_silk_fix
import ./../errors

const
  FracFir12*: array[12, array[4, int16]] = [
    [189'i16, -600, 617, 30567],
    [117, -159, -1070, 29704],
    [52, 221, -2392, 28276],
    [-4, 529, -3350, 26341],
    [-48, 758, -3956, 23973],
    [-80, 905, -4235, 21254],
    [-99, 972, -4222, 18278],
    [-107, 967, -3957, 15143],
    [-103, 896, -3487, 11950],
    [-91, 773, -2865, 8798],
    [-71, 611, -2143, 5784],
    [-46, 425, -1375, 2996]]
    ## §A fractional-FIR half-tables (second half mirrors at 11 − i).

  Up2Hq0*: array[3, int32] = [1746'i32, 14986, 39083 - 65536]
  Up2Hq1*: array[3, int32] = [6854'i32, 25769, 55542 - 65536]
    ## 2× allpass coefficient triples (even/odd phase).

  OrderFir12* = 8
  MaxBatchMs* = 10
  Delay48k*: array[3, int] = [0, 4, 7]
    ## §A delay matrix column for 48 kHz, rows NB/MB/WB.

  Table54DelayMs*: array[3, float64] = [0.538, 0.692, 0.706]
    ## §4.2.9 Table 54 delay allocation (NB/MB/WB).

type
  SilkResampler48k* = object
    ## Stateful 8/12/16 kHz → 48 kHz resampler for one channel.
    fsInKhz*: int
    inputDelay*: int
    batchSize*: int
    invRatioQ16*: int32
    sIir*: array[6, int32]
    sFir*: array[8, int16]
    delayBuf*: array[48, int16]

proc silkInternalRateHz*(bw: OpusSilkBandwidth): int =
  ## SILK internal rate (NB 8 / MB 12 / WB 16 kHz).
  case bw
  of osbNb: 8000
  of osbMb: 12000
  of osbWb: 16000

proc newSilkResampler48k*(bw: OpusSilkBandwidth): SilkResampler48k =
  ## Builds the §4.2.9 resampler for the bandwidth's internal rate.
  let fsIn = silkInternalRateHz(bw)
  let row =
    case bw
    of osbNb: 0
    of osbMb: 1
    of osbWb: 2
  var inv = (((fsIn shl 15) div 48000) shl 2).int32
  while smulww(inv, 48000) < (fsIn shl 1):
    inv += 1
  SilkResampler48k(fsInKhz: fsIn div 1000,
    inputDelay: Delay48k[row], batchSize: (fsIn div 1000) * MaxBatchMs,
    invRatioQ16: inv)

proc outputLen*(r: SilkResampler48k; inputLen: int): int {.inline.} =
  inputLen * 48 div r.fsInKhz

proc resetSilkResampler*(r: var SilkResampler48k) {.inline.} =
  r.sIir = default(array[6, int32])
  r.sFir = default(array[8, int16])
  r.delayBuf = default(array[48, int16])

proc up2Hq*(r: var SilkResampler48k; input: openArray[int16];
    output: var openArray[int16]) =
  ## 2× allpass upsampling (even/odd phases, Q10 state).
  for k in 0 ..< input.len:
    let in32 = input[k].int32 shl 10
    var y = in32 -% r.sIir[0]
    var x0 = smulwb(y, Up2Hq0[0])
    var o1 = r.sIir[0] +% x0
    r.sIir[0] = in32 +% x0
    y = o1 -% r.sIir[1]
    var x1 = smulwb(y, Up2Hq0[1])
    var o2 = r.sIir[1] +% x1
    r.sIir[1] = o1 +% x1
    y = o2 -% r.sIir[2]
    var x2 = smlawb(y, y, Up2Hq0[2])
    o1 = r.sIir[2] +% x2
    r.sIir[2] = o2 +% x2
    output[2 * k] = sat16(rshiftRound(o1, 10))
    y = in32 -% r.sIir[3]
    x0 = smulwb(y, Up2Hq1[0])
    o1 = r.sIir[3] +% x0
    r.sIir[3] = in32 +% x0
    y = o1 -% r.sIir[4]
    x1 = smulwb(y, Up2Hq1[1])
    o2 = r.sIir[4] +% x1
    r.sIir[4] = o1 +% x1
    y = o2 -% r.sIir[5]
    x2 = smlawb(y, y, Up2Hq1[2])
    o1 = r.sIir[5] +% x2
    r.sIir[5] = o2 +% x2
    output[2 * k + 1] = sat16(rshiftRound(o1, 10))

proc iirFir*(r: var SilkResampler48k; input: openArray[int16];
    output: var openArray[int16]) =
  ## Allpass 2× into scratch + fractional FIR in 10 ms batches.
  var buf = newSeq[int16](2 * r.batchSize + OrderFir12)
  for k in 0 ..< OrderFir12:
    buf[k] = r.sFir[k]
  var inPos = 0
  var outPos = 0
  while true:
    let n = min(input.len - inPos, r.batchSize)
    var up = newSeq[int16](2 * n)
    up2Hq(r, input.toOpenArray(inPos, inPos + n - 1),
      up.toOpenArray(0, 2 * n - 1))
    for k in 0 ..< 2 * n:
      buf[OrderFir12 + k] = up[k]
    let maxIdx = (n.int32 shl 17)
    var idx = 0'i32
    while idx < maxIdx:
      let ti = smulwb(idx and 0xFFFF, 12).int
      let base = (idx shr 16).int
      var res = 0'i32
      for t in 0 ..< 4:
        res = smlabb(res, buf[base + t].int32,
          FracFir12[ti][t].int32)
      for t in 0 ..< 4:
        res = smlabb(res, buf[base + 4 + t].int32,
          FracFir12[11 - ti][3 - t].int32)
      output[outPos] = sat16(rshiftRound(res, 15))
      inc outPos
      idx += r.invRatioQ16
    inPos += n
    if inPos < input.len:
      for k in 0 ..< OrderFir12:
        buf[k] = buf[2 * n + k]
    else:
      for k in 0 ..< OrderFir12:
        r.sFir[k] = buf[2 * n + k]
      break

proc processSilkFrame48k*(r: var SilkResampler48k;
    input: openArray[int16]; output: var openArray[int16]) =
  ## Resamples one frame (≥ 1 ms) with delay compensation.
  if output.len != r.outputLen(input.len):
    raise decodeError("opus: resampler output length mismatch")
  if input.len < r.fsInKhz:
    raise decodeError("opus: resampler needs at least 1 ms")
  let nFirst = r.fsInKhz - r.inputDelay
  var head: array[48, int16]
  for k in 0 ..< r.fsInKhz:
    head[k] = r.delayBuf[k]
  for k in 0 ..< nFirst:
    head[r.inputDelay + k] = input[k]
  # Head segment covers fsInKhz input samples → exactly 48 out.
  iirFir(r, head.toOpenArray(0, r.fsInKhz - 1),
    output.toOpenArray(0, 47))
  iirFir(r, input.toOpenArray(nFirst, input.len - r.inputDelay - 1),
    output.toOpenArray(48, output.len - 1))
  for k in 0 ..< r.inputDelay:
    r.delayBuf[k] = input[input.len - r.inputDelay + k]

proc resampleSilkTo48k*(bw: OpusSilkBandwidth;
    input: openArray[int16]): seq[int16] =
  ## One-shot convenience (fresh state, single frame).
  var r = newSilkResampler48k(bw)
  result = newSeq[int16](r.outputLen(input.len))
  processSilkFrame48k(r, input, result.toOpenArray(0, result.len - 1))
