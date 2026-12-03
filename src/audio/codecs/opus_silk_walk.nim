## Opus SILK frame walker — RFC 6716 §4.2.6 / §4.2.7 Table-5 order.
##
## Composes the per-stage decoders into one regular SILK frame decode:
## §4.2.7.1 stereo weights (mid channel only) + §4.2.7.2 mid-only flag
## (when signalled) + §4.2.7.3 frame type, §4.2.7.4 gains, §4.2.7.5.1
## stage-1, §4.2.7.5.2 stage-2, non-bitstream recon + stabilization,
## §4.2.7.5.5 interpolation (20 ms), non-bitstream LPC halves,
## §4.2.7.6 LTP (voiced), §4.2.7.7 LCG seed, §4.2.7.8 excitation.
## The caller (packet walker) supplies the per-frame §4.2 conditions
## (VAD, independent-gain and relative-lag bases, scaling presence,
## interpolation history, stereo context); the result carries every
## parameter the §4.2.7.9 synthesis stage consumes.
## Only `AudioError` escapes.

import std/options
import ./opus_types
import ./opus_range
import ./opus_silk_frame
import ./opus_silk_gains
import ./opus_silk_lsf
import ./opus_silk_nlsf
import ./opus_silk_nlsf2
import ./opus_silk_lpc
import ./opus_silk_ltp
import ./opus_silk_exc
import ./../errors

type
  SilkWalkConfig* = object
    ## Per-frame §4.2 conditions from the packet organization.
    bw*: OpusSilkBandwidth
    twentyMs*: bool ## 20 ms (4 subframes) vs 10 ms (2 subframes).
    voiceActive*: bool ## §4.2.3 VAD for this interval.
    firstIndependent*: bool ## §4.2.7.4 new coded run.
    prevLogGain*: Option[uint8] ## Last gain of the previous coded
      ## frame in this channel (`None` skips the clamp).
    prevPrimaryLag*: Option[int32] ## Previous primary lag (`None`
      ## selects absolute lag coding).
    scalingPresent*: bool ## §4.2.7.6.3 symbol present.
    interpAfterReset*: bool ## Discard the Table 26 factor (reset /
      ## uncoded previous frame).
    prevNlsf*: Option[array[DLpcMax, int16]] ## Previous stabilized
      ## NLSF (20 ms interpolation base).
    prevLen*: int ## Populated prefix of `prevNlsf` (its `d_LPC`).
    stereoMid*: bool ## This is the mid channel of a stereo frame.
    hasMidOnly*: bool ## The §4.2.7.2 flag is present.

  SilkWalkDecoded* = object
    ## Everything §4.2.7.9 synthesis consumes, plus stereo side info.
    sig*: SilkSignalType
    qoff*: SilkQoffType
    gainsQ16*: array[4, uint32]
    logGains*: array[4, uint8] ## Integer log gains (carry base).
    numSubframes*: int
    i1*: uint8
    nlsf*: array[DLpcMax, int16]
    dLpc*: int
    interpQ2*: Option[uint8]
    lpcSecond*: array[DLpcMax, int32]
    lpcFirst*: Option[array[DLpcMax, int32]]
    nlsfInterp*: bool
    voiced*: bool
    pitchLags*: array[4, int32]
    tapsQ7*: array[4, array[5, int8]]
    scalingQ14*: int32
    lcgSeed*: uint8
    eQ23*: array[320, int32]
    eLen*: int
    stereoPred*: Option[StereoWeights]
    midOnly*: Option[bool]

proc stableLpcFor*(bw: OpusSilkBandwidth; nlsf: array[DLpcMax, int16];
    dLpc: int): array[DLpcMax, int32] =
  ## Non-bitstream §4.2.7.5.6–5.8 chain to the final Q12 filter.
  let lpc = predictionGainLimited(rangeLimited(
    lpcFromNlsf(bw, nlsf, dLpc)))
  var outVec: array[DLpcMax, int32]
  for k in 0 ..< dLpc:
    outVec[k] = lpc.a[k]
  outVec

proc decodeSilkWalkFrame*(d: var OpusRangeDecoder;
    cfg: SilkWalkConfig): SilkWalkDecoded =
  ## Decodes one regular SILK frame in Table-5 order.
  let nsub = if cfg.twentyMs: 4 else: 2
  let bw = cfg.bw
  # --- Steps 1-3: stereo weights + mid-only + frame type ---
  let kind =
    if cfg.voiceActive: fkRegularActive else: fkRegularInactive
  let pre = decodePreGains(d, SilkFrameConfig(
    stereo: cfg.stereoMid, stereoMidChannel: cfg.stereoMid,
    hasMidOnlyFlag: cfg.hasMidOnly, kind: kind))
  if d.hasError():
    raise decodeError("opus: corrupt SILK frame header")
  # --- Step 4: gains ---
  let gains = decodeSilkGains(d, SilkGainsConfig(
    signalType: pre.sig, numSubframes: nsub,
    firstIndependent: cfg.firstIndependent,
    prevLogGain: cfg.prevLogGain))
  # --- Step 5: stage-1 ---
  let i1 = decodeLsfStage1(d, bw, pre.sig)
  # --- Step 6: stage-2 ---
  let s2 = decodeLsfStage2(d, bw, i1)
  # --- recon + stabilize (non-bitstream) ---
  let recon = reconstructNlsf(bw, i1, s2.resQ10)
  let stab = stabilizeReconstructed(bw, recon)
  var nlsf: array[DLpcMax, int16]
  for k in 0 ..< stab.len:
    nlsf[k] = stab.nlsfQ15[k]
  # --- Step 7: interpolation (20 ms) ---
  let ctx =
    if not cfg.twentyMs: licTenMs
    elif cfg.interpAfterReset or cfg.prevNlsf.isNone:
      licTwentyMsAfterReset
    else: licTwentyMs
  var n0: Option[array[DLpcMax, int16]]
  if cfg.twentyMs and cfg.prevNlsf.isSome and
      cfg.prevLen == stab.len:
    n0 = cfg.prevNlsf
  let interp = decodeLsfInterp(d, stab, n0, ctx)
  # --- LPC halves (non-bitstream) ---
  let second = stableLpcFor(bw, nlsf, stab.len)
  var first: Option[array[DLpcMax, int32]]
  if interp.hasFirstHalf:
    var n1: array[DLpcMax, int16]
    for k in 0 ..< interp.len:
      n1[k] = interp.n1Q15[k]
    first = some(stableLpcFor(bw, n1, interp.len))
  # --- Step 8: LTP (voiced only) ---
  let voiced = pre.sig == stVoiced
  var lags: array[4, int32]
  var taps: array[4, array[5, int8]]
  var scaling = LtpScalingDefaultQ14.int32
  if voiced:
    let lagCoding =
      if cfg.prevPrimaryLag.isSome: lcRelative else: lcAbsolute
    let prevLag = cfg.prevPrimaryLag.get(0)
    let ltp = decodeLtp(d, LtpConfig(bw: bw, voiced: true,
      numSubframes: nsub, lagCoding: lagCoding, prevLag: prevLag,
      scalingPresent: cfg.scalingPresent))
    for k in 0 ..< nsub:
      lags[k] = ltp.pitchLags[k]
      taps[k] = ltp.taps[k]
    scaling = ltp.scalingQ14.int32
  # --- Step 9: LCG seed ---
  let seed = decodeLcgSeed(d)
  if seed > 3:
    raise decodeError("opus: LCG seed out of range")
  # --- Step 10: excitation ---
  let exc = decodeExcitation(d, SilkExcConfig(
    bw: bw, size: (if cfg.twentyMs: sesTwentyMs else: sesTenMs),
    sig: pre.sig, qoff: pre.qoff, lcgSeed: seed))
  if d.hasError():
    raise decodeError("opus: corrupt SILK frame")
  let dq = gains.dequantQ16()
  var g16: array[4, uint32]
  var lg: array[4, uint8]
  for k in 0 ..< nsub:
    g16[k] = dq[k]
    lg[k] = gains.gains[k]
  var e: array[320, int32]
  for k in 0 ..< exc.len:
    e[k] = exc.eQ23[k]
  SilkWalkDecoded(sig: pre.sig, qoff: pre.qoff, gainsQ16: g16,
    logGains: lg, numSubframes: nsub, i1: i1, nlsf: nlsf, dLpc: stab.len,
    interpQ2: interp.wQ2, lpcSecond: second, lpcFirst: first,
    nlsfInterp: interp.wQ2.isSome and interp.wQ2.get < 4 and
      cfg.twentyMs,
    voiced: voiced, pitchLags: lags, tapsQ7: taps,
    scalingQ14: scaling, lcgSeed: seed, eQ23: e, eLen: exc.len,
    stereoPred: pre.pred, midOnly: pre.midOnly)
