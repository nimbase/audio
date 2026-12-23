## Opus decoder — RFC 6716 §4 SILK-only and CELT-only paths (see
## `opus_types` for framing, `OpusHead`, and routing).
##
## Decodes SILK-only packets end to end: per-frame §4 routing,
## packet header bits (§4.2.3/§4.2.4), Table-5 SILK frames, §4.2.7.9
## synthesis, §4.2.8 stereo unmix (with the mono one-sample delay),
## and §4.2.9 resampling to 48 kHz. CELT-only packets run the full
## §4.3 entropy decode plus §4.3.6–§4.3.7.2 synthesis at 48 kHz.
## Hybrid packets raise clean `ekUnsupported`; only `AudioError`
## escapes hostile input.

import std/math
import std/options
import ./../codecs
import ./../errors
import ./../packet
import ./../units
import ./../audio
import ./../source
import ./opus_types
import ./opus_range
import ./opus_silk_header
import ./opus_silk_frame
import ./opus_silk_gains
import ./opus_silk_lsf
import ./opus_silk_nlsf2
import ./opus_silk_lpc
import ./opus_silk_ltp
import ./opus_silk_exc
import ./opus_silk_synth
import ./opus_silk_fix
import ./opus_silk_walk
import ./opus_silk_stereo
import ./opus_silk_resample
import ./opus_celt_header
import ./opus_celt_frame
import ./opus_celt_layout
import ./opus_celt_rate
import ./opus_celt_synthesis

# ------------------------------------------------------------ Decoder ---

const
  OpusMaxPacketFrames* = 5760 ## 120 ms code-3 packet at 48 kHz.

type
  OpusChannelState* = object
    ## Per-channel SILK state threaded across frames and packets.
    synth*: SilkSynthState
    resampler*: SilkResampler48k
    bw*: OpusSilkBandwidth
    hasBw*: bool
    prevLogGain*: Option[uint8]
    prevLag*: int32
    prevVoiced*: bool
    prevNlsf*: array[DLpcMax, int16]
    prevLen*: int
    hasPrevNlsf*: bool
    sideUncoded*: bool ## Side skipped in the previous interval run.
    monoDelay*: array[2, int16] ## Mono one-sample delay carry.

  OpusDecoder* = ref object of AudioDecoder
    params*: AudioCodecParameters
    opts*: AudioDecoderOptions
    head*: Option[OpusHead]
    gainLin*: float64 ## §5.1 output gain, linear (1.0 when unset).
    nch*: int
    ch*: array[2, OpusChannelState]
    unmix*: StereoUnmixStateI16
    streamStereo*: bool
    hasStreamStereo*: bool
    celtEnergy*: CeltEnergyState
    celtSynth*: CeltSynthesis
    hasCeltSynth*: bool
    lastMode*: OpusMode
    hasLastMode*: bool
    buf*: AudioSamples # sfF32, 48 kHz.

proc resetSilkChannel(s: var OpusChannelState) =
  s.prevLogGain = none(uint8)
  s.prevLag = 100
  s.prevVoiced = false
  s.hasPrevNlsf = false
  s.sideUncoded = false
  s.monoDelay = [0'i16, 0]
  s.hasBw = false

proc newOpusDecoder*(params: AudioCodecParameters;
    opts = defaultDecoderOptions()): OpusDecoder =
  ## Builds the decoder: parses `extraData` as `OpusHead` when it
  ## carries the magic, otherwise keeps container-provided parameters.
  var head = none(OpusHead)
  var gain = 1.0
  var nch = 1
  var chans = ChMono
  if params.extraData.len >= 8:
    var isHead = true
    for i in 0 ..< 8:
      if params.extraData[i] != OpusHeadMagic[i].uint8:
        isHead = false
        break
    if isHead:
      let h = parseOpusHead(params.extraData)
      gain = h.outputGainLinear()
      nch = h.channelCount.int
      chans = opusChannelsToChannels(nch)
      head = some(h)
  elif params.channels.isSome:
    nch = params.channels.get.channelCount()
    chans = params.channels.get
  if nch < 1 or nch > 2:
    raise unsupportedError("opus: only mono/stereo streams are supported")
  let spec = newAudioSpec(OpusSampleRateHz, chans)
  result = OpusDecoder(params: params, opts: opts, head: head,
    gainLin: gain, nch: nch, celtEnergy: newCeltEnergyState(),
    buf: newAudioSamples(sfF32, spec,
      OpusMaxPacketFrames))
  resetSilkChannel(result.ch[0])
  resetSilkChannel(result.ch[1])

proc opusDecoderFactory*(params: AudioCodecParameters;
    opts: AudioDecoderOptions): AudioDecoder =
  newOpusDecoder(params, opts)

proc registerOpus*() =
  registerAudioDecoder(CodecOpus, opusDecoderFactory)

method codecParams*(d: OpusDecoder): AudioCodecParameters =
  result = d.params
  result.sampleRate = some(OpusSampleRateHz)
  result.sampleFormat = some(sfF32)
  if d.head.isSome:
    result.channels = some(opusChannelsToChannels(
      d.head.get.channelCount.int))

method reset*(d: OpusDecoder) =
  resetSilkChannel(d.ch[0])
  resetSilkChannel(d.ch[1])
  resetStereoUnmixI16(d.unmix)
  d.hasStreamStereo = false
  resetCeltEnergy(d.celtEnergy)
  if d.hasCeltSynth:
    resetCeltSynthesis(d.celtSynth)
  d.hasLastMode = false

proc resetSilkOnly(d: OpusDecoder) =
  ## Fresh SILK histories after a CELT→SILK mode switch.
  resetSilkChannel(d.ch[0])
  resetSilkChannel(d.ch[1])
  resetStereoUnmixI16(d.unmix)

proc resetCeltOnly(d: OpusDecoder) =
  ## Fresh CELT histories after a SILK→CELT mode switch.
  resetCeltEnergy(d.celtEnergy)
  if d.hasCeltSynth:
    resetCeltSynthesis(d.celtSynth)

proc fsKhzOf(bw: OpusSilkBandwidth): int {.inline.} =
  case bw
  of osbNb: 8
  of osbMb: 12
  of osbWb: 16

proc ensureChannelBw(d: OpusDecoder; ch: int; bw: OpusSilkBandwidth) =
  ## (Re)builds bw-specific state on first use or bandwidth change.
  ## A bandwidth switch drops the gain/NLSF carry (fresh start) but
  ## keeps the mono-delay sample (output buffering, not synthesis).
  if not d.ch[ch].hasBw or d.ch[ch].bw != bw:
    let keepDelay = d.ch[ch].monoDelay
    let hadBw = d.ch[ch].hasBw
    d.ch[ch].synth = newSilkSynthState(bw)
    d.ch[ch].resampler = newSilkResampler48k(bw)
    d.ch[ch].bw = bw
    d.ch[ch].hasBw = true
    if hadBw:
      d.ch[ch].prevLogGain = none(uint8)
      d.ch[ch].prevVoiced = false
      d.ch[ch].prevLag = 100
      d.ch[ch].hasPrevNlsf = false
      d.ch[ch].prevLen = 0
      d.ch[ch].sideUncoded = false
      d.ch[ch].monoDelay = keepDelay

proc synthWalkFrame(d: OpusDecoder; ch: int; dec: SilkWalkDecoded):
    seq[int16] =
  ## Synthesizes one walked SILK frame on a channel's state.
  var s = SilkSynthFrame(sig: dec.sig, numSubframes: dec.numSubframes,
    eLen: dec.eLen, ltpScalingQ14: dec.scalingQ14,
    aQ12Second: dec.lpcSecond, aQ12First: dec.lpcFirst,
    nlsfInterp: dec.nlsfInterp)
  for k in 0 ..< 4:
    s.gainsQ16[k] = dec.gainsQ16[k]
    s.pitchLags[k] = dec.pitchLags[k]
    s.tapsQ7[k] = dec.tapsQ7[k]
  for k in 0 ..< 320:
    s.eQ23[k] = dec.eQ23[k]
  synthSilkFrame(d.ch[ch].synth, s)

proc carryWalkFrame(d: OpusDecoder; ch: int; dec: SilkWalkDecoded;
    uncoded: bool) =
  ## Threads walk results into the channel carry for the next frame.
  if uncoded:
    d.ch[ch].sideUncoded = true
    return
  d.ch[ch].prevLogGain = some(dec.logGains[dec.numSubframes - 1])
  d.ch[ch].prevVoiced = dec.sig == stVoiced
  if dec.sig == stVoiced:
    d.ch[ch].prevLag = dec.pitchLags[dec.numSubframes - 1]
  for k in 0 ..< DLpcMax:
    d.ch[ch].prevNlsf[k] = dec.nlsf[k]
  d.ch[ch].prevLen = dec.dLpc
  d.ch[ch].hasPrevNlsf = true
  d.ch[ch].sideUncoded = false

proc decodeSilkFrame*(d: OpusDecoder; data: openArray[uint8];
    toc: OpusToc; numSilk: int; stereo: bool;
    outL, outR: var seq[int16]) =
  ## Decodes one SILK-only Opus frame, appending internal-rate i16
  ## samples (mono → outL; stereo → outL/outR unmixed per interval).
  let bw = routeOpusFrame(toc).silkBandwidth
  let twentyMs = toc.frameTenthsMs != 100
  for ch in 0 ..< (if stereo: 2 else: 1):
    d.ensureChannelBw(ch, bw)
  var rd = initOpusRangeDecoder(data)
  let hb = decodeSilkHeader(rd, numSilk, stereo)
  if hb.lbrrMid != 0 or hb.lbrrSide != 0:
    raise unsupportedError("opus: LBRR concealment frames are not decoded")
  # Reference ChannelDecodeState.resume clears prev_lag per Opus frame:
  # the first interval's lag is always absolute; relative coding only
  # threads across intervals within this frame.
  var midLag: Option[int32] = none(int32)
  var sideLag: Option[int32] = none(int32)
  for i in 0 ..< numSilk:
    let mCfg = SilkWalkConfig(bw: bw, twentyMs: twentyMs,
      voiceActive: hb.midVad(i), firstIndependent: i == 0,
      prevLogGain: d.ch[0].prevLogGain,
      prevPrimaryLag: midLag,
      scalingPresent: i == 0,
      interpAfterReset: not d.ch[0].hasPrevNlsf,
      prevNlsf: (if d.ch[0].hasPrevNlsf: some(d.ch[0].prevNlsf)
        else: none(array[DLpcMax, int16])),
      prevLen: d.ch[0].prevLen,
      stereoMid: stereo, hasMidOnly: stereo and not hb.sideVad(i))
    let mDec = decodeSilkWalkFrame(rd, mCfg)
    let mPcm = synthWalkFrame(d, 0, mDec)
    d.carryWalkFrame(0, mDec, false)
    midLag = (if mDec.sig == stVoiced:
      some(mDec.pitchLags[mDec.numSubframes - 1]) else: none(int32))
    if not stereo:
      for s in mPcm: outL.add(s)
      continue
    let midOnly = mDec.midOnly.get(false)
    var sPcm: seq[int16] = @[]
    var hasSide = false
    if not midOnly:
      let sCfg = SilkWalkConfig(bw: bw, twentyMs: twentyMs,
        voiceActive: hb.sideVad(i), firstIndependent: i == 0,
        prevLogGain: d.ch[1].prevLogGain,
        prevPrimaryLag: sideLag,
        scalingPresent: i == 0,
        interpAfterReset: d.ch[1].sideUncoded or
          not d.ch[1].hasPrevNlsf,
        prevNlsf: (if d.ch[1].hasPrevNlsf: some(d.ch[1].prevNlsf)
          else: none(array[DLpcMax, int16])),
        prevLen: d.ch[1].prevLen,
        stereoMid: false, hasMidOnly: false)
      let sDec = decodeSilkWalkFrame(rd, sCfg)
      sPcm = synthWalkFrame(d, 1, sDec)
      d.carryWalkFrame(1, sDec, false)
      sideLag = (if sDec.sig == stVoiced:
        some(sDec.pitchLags[sDec.numSubframes - 1]) else: none(int32))
      hasSide = true
    else:
      # Uncoded side: zeros downstream; prediction memory resets
      # but the gain base carries (reference side-channel reset).
      for k in 0 ..< mPcm.len:
        sPcm.add(0)
      d.ch[1].synth.sLpcQ14 = default(array[16, int32])
      d.ch[1].synth.outBuf = default(array[SilkOutBufLen, int16])
      d.carryWalkFrame(1, mDec, true)
      sideLag = none(int32)
    # Per-interval unmix with this interval's weights.
    let w = mDec.stereoPred.get(StereoWeights(w0Q13: 0, w1Q13: 0))
    var lI = newSeq[int16](mPcm.len)
    var rI = newSeq[int16](mPcm.len)
    stereoMsToLrI16(fsKhzOf(bw), mPcm, sPcm, hasSide,
      w.w0Q13, w.w1Q13, d.unmix, lI, rI)
    for s in lI: outL.add(s)
    for s in rI: outR.add(s)
  if rd.hasError():
    raise decodeError("opus: corrupt SILK frame")

proc celtEndBand(bw: OpusBandwidth): int {.inline.} =
  ## §4.4 coded-band end by signalled bandwidth (NB→13, WB→17,
  ## SWB→19, FB→21).
  case bw
  of obNb: 13
  of obMb, obWb: 17
  of obSwb: 19
  of obFb: 21

proc ensureCeltSynth(d: OpusDecoder; channels, n: int) =
  ## (Re)builds/adapts the synthesis state without dropping carried
  ## overlap/post-filter history across CELT frame-size changes.
  if not d.hasCeltSynth:
    d.celtSynth = newCeltSynthesis(channels, n)
    d.hasCeltSynth = true
  else:
    setCeltGeometry(d.celtSynth, channels, n)

proc decodeCeltFrame48k*(d: OpusDecoder; data: openArray[uint8];
    toc: OpusToc; channels: int;
    outL, outR: var seq[int16]) =
  ## Decodes one CELT-only frame to 48 kHz i16 (mono → outL;
  ## stereo → outL/outR), appending to the outputs.
  let size = celtFrameSizeFromTenths(toc.frameTenthsMs)
  let lm = size.ord
  let n = celtFrameSamples(size)
  let endBand = celtEndBand(toc.bandwidth)
  d.ensureCeltSynth(channels, n)
  var rd = initOpusRangeDecoder(data)
  let outp = decodeCeltFrame(rd, data.len, 0, endBand, lm, channels,
    d.celtEnergy)
  if rd.hasError():
    raise decodeError("opus: corrupt CELT frame")
  # §4.3.6 denormalisation into the zero-padded frame spectrum.
  let m = 1 shl lm
  var freq = newSeq[float64](channels * n)
  for c in 0 ..< channels:
    for band in 0 ..< endBand:
      let gain = outp.bandGain[c][band]
      let off = m * bandEdge(band).int
      let bandLen = min(m * bandWidth(band).int, n - off)
      for j in 0 ..< bandLen:
        freq[c * n + off + j] = gain * outp.x[c * outp.plane + off + j]
  let blocks = if outp.transient: m else: 1
  var framePcm = newSeq[int16](channels * n)
  synthesizeCeltFrame(d.celtSynth, freq, blocks, outp.postFilter,
    framePcm)
  for j in 0 ..< n:
    outL.add(framePcm[j * channels])
    if channels == 2:
      outR.add(framePcm[j * channels + 1])

proc synthCeltSilenceFrame(d: OpusDecoder; toc: OpusToc; channels: int;
    outL, outR: var seq[int16]) =
  ## Zero-length (DTX/lost) CELT frame: push a silent spectrum
  ## through synthesis so overlap tail and de-emphasis advance.
  let size = celtFrameSizeFromTenths(toc.frameTenthsMs)
  let n = celtFrameSamples(size)
  d.ensureCeltSynth(channels, n)
  let freq = newSeq[float64](channels * n)
  var framePcm = newSeq[int16](channels * n)
  synthesizeCeltFrame(d.celtSynth, freq, 1, none(CeltPostFilter),
    framePcm)
  for j in 0 ..< n:
    outL.add(framePcm[j * channels])
    if channels == 2:
      outR.add(framePcm[j * channels + 1])

proc render48k(d: OpusDecoder; internal: array[2, seq[int16]]) =
  ## Shared 48 kHz i16 → planar f32 render (CELT path): gain,
  ## truncate and gapless trims applied by the caller afterwards.
  d.buf.f32.renderWith(internal[0].len, i):
    discard i
  for ch in 0 ..< d.nch:
    for k in 0 ..< internal[ch].len:
      var v = internal[ch][k].float32 / 32768.0'f32
      if d.gainLin != 1.0:
        v *= d.gainLin.float32
      d.buf.f32.planes[ch][k] = v
  d.buf.f32.truncate(internal[0].len)

proc applyGaplessTrims(d: OpusDecoder; trimStart, trimEnd: Duration) =
  if d.buf.framesOf() > 0:
    let total = d.buf.framesOf()
    let dropFirst = min(trimStart.get.int, total)
    let keep = total - dropFirst
    let dropLast = min(trimEnd.get.int, keep)
    if dropFirst > 0 or dropLast > 0:
      d.buf.f32.shift(dropFirst)
      d.buf.f32.truncate(d.buf.f32.numFrames - dropLast)
method decodePacket*(d: OpusDecoder; pkt: Packet): AudioSamples =
  try:
    d.buf.f32.clear()
    let info = validateOpusPacket(pkt.data)
    let mode = info.toc.mode
    if mode == omHybrid:
      raise unsupportedError(
        "opus: Hybrid decode is not yet implemented")
    let stereo = info.toc.stereo
    if stereo and d.nch != 2:
      raise decodeError("opus: stereo packet in mono stream")
    if d.hasStreamStereo and d.streamStereo != stereo:
      # Mono/stereo switch inside one stream: reset histories (safe;
      # real encoders hold the mode steady, switching only to save
      # bits on dual-mono passages).
      d.reset()
    d.hasStreamStereo = true
    d.streamStereo = stereo
    let dualMono = not stereo and d.nch == 2
    if d.hasLastMode and d.lastMode != mode:
      # Layer switch: the incoming layer starts with fresh history
      # (§4.5.2-style reset; CELT↔CELT size changes keep state).
      if mode == omCeltOnly and d.lastMode == omSilkOnly:
        d.resetCeltOnly()
      elif mode == omSilkOnly and d.lastMode == omCeltOnly:
        d.resetSilkOnly()
    d.lastMode = mode
    d.hasLastMode = true
    if mode == omCeltOnly:
      let channels = if stereo: 2 else: 1
      var internal48: array[2, seq[int16]] = [@[], @[]]
      for f in info.frames:
        var lo = newSeq[int16]()
        var ro = newSeq[int16]()
        if f.len == 0:
          d.synthCeltSilenceFrame(info.toc, channels, lo, ro)
        else:
          d.decodeCeltFrame48k(
            pkt.data.toOpenArray(f.start, f.start + f.len - 1),
            info.toc, channels, lo, ro)
        for s in lo: internal48[0].add(s)
        if channels == 2:
          for s in ro: internal48[1].add(s)
        elif dualMono:
          for s in lo: internal48[1].add(s)
      d.render48k(internal48)
      d.applyGaplessTrims(pkt.trimStart, pkt.trimEnd)
      return d.buf
    let routing = routeOpusFrame(info.toc)
    var internal: array[2, seq[int16]] = [@[], @[]]
    for f in info.frames:
      if f.len == 0:
        # DTX / lost-frame marker: internal silence of the frame
        # length keeps every downstream history consistent.
        let fsKhz = fsKhzOf(routeOpusFrame(info.toc).silkBandwidth)
        let n = outputSamplesPerChannel(info.toc.frameTenthsMs) *
          fsKhz div 48
        for k in 0 ..< n:
          internal[0].add(0)
          if d.nch == 2: internal[1].add(0)
        continue
      var lo = newSeq[int16]()
      var ro = newSeq[int16]()
      d.decodeSilkFrame(
        pkt.data.toOpenArray(f.start, f.start + f.len - 1),
        info.toc, routing.silkFramesPerChannel, stereo, lo, ro)
      for s in lo: internal[0].add(s)
      if stereo:
        for s in ro: internal[1].add(s)
      elif dualMono:
        for s in lo: internal[1].add(s)
    # Mono one-sample delay (§4.2.8 seamless-switch rule).
    if not stereo and internal[0].len > 0:
      var delayed = newSeq[int16](internal[0].len)
      delayed[0] = d.ch[0].monoDelay[1]
      for k in 1 ..< internal[0].len:
        delayed[k] = internal[0][k - 1]
      if internal[0].len >= 2:
        d.ch[0].monoDelay = [internal[0][^2], internal[0][^1]]
      else:
        d.ch[0].monoDelay = [d.ch[0].monoDelay[1], internal[0][0]]
      internal[0] = delayed
      if dualMono:
        internal[1] = delayed
    # Resample to 48 kHz and render planar f32. Dual-mono packets
    # duplicate the resampled mid channel so both outputs are
    # bit-identical (rather than running two histories).
    var out48: array[2, seq[float32]] = [@[], @[]]
    for ch in 0 ..< d.nch:
      if dualMono and ch == 1:
        out48[1] = out48[0]
        continue
      let r48 = d.ch[ch].resampler.outputLen(internal[ch].len)
      var pcm48 = newSeq[int16](r48)
      processSilkFrame48k(d.ch[ch].resampler, internal[ch],
        pcm48.toOpenArray(0, r48 - 1))
      out48[ch] = newSeq[float32](r48)
      for k in 0 ..< r48:
        out48[ch][k] = pcm48[k].float32 / 32768.0f32
    if d.gainLin != 1.0:
      for ch in 0 ..< d.nch:
        for k in 0 ..< out48[ch].len:
          out48[ch][k] *= d.gainLin.float32
    d.buf.f32.renderWith(out48[0].len, i):
      discard i
    for ch in 0 ..< d.nch:
      for k in 0 ..< out48[ch].len:
        d.buf.f32.planes[ch][k] = out48[ch][k]
    d.buf.f32.truncate(out48[0].len)
    d.applyGaplessTrims(pkt.trimStart, pkt.trimEnd)
    d.buf
  except AudioError as e:
    d.buf.clearSamples()
    raise e
  except IndexDefect, RangeDefect:
    d.buf.clearSamples()
    raise decodeError("opus: invalid bitstream")

proc decodePacketView*(d: OpusDecoder; v: PacketView): AudioSamples =
  ## View-based `decodePacket`: identical output, no packet copy.
  try:
    d.buf.f32.clear()
    if v.win.base == nil and v.win.len > 0:
      raise decodeError("opus: null packet window")
    var data = newSeq[uint8](v.win.len)
    if v.win.len > 0:
      copyMem(addr data[0], v.win.base, v.win.len)
    d.buf.f32.clear()
    let pkt = Packet(trackId: v.trackId, pts: v.pts, dts: v.dts,
      dur: v.dur, trimStart: v.trimStart, trimEnd: v.trimEnd,
      data: data)
    d.decodePacket(pkt)
  except AudioError as e:
    d.buf.clearSamples()
    raise e
  except IndexDefect, RangeDefect:
    d.buf.clearSamples()
    raise decodeError("opus: invalid bitstream")

method lastDecoded*(d: OpusDecoder): AudioSamples = d.buf

