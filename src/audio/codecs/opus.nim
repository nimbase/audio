## Opus packet framing and identification header (decode Step A).
##
## Covers RFC 6716 §3.1 (TOC byte, Table 2), §3.2 (frame packing), and
## RFC 7845 §5.1 + §5.1.1 (`OpusHead` identification header). The
## SILK (§4.2) and CELT (§4.3) layer decoders land in later steps; the
## `OpusDecoder` below therefore validates framing and then raises a
## clean `ekUnsupported` so hostile bytes can never escape as a defect.
##
## Design notes (idiomatic, zero-copy):
## - Every parse takes `openArray[uint8]` and returns offsets into the
##   caller's buffer; frame payloads are never sliced or copied.
## - Table 2 lives in three parallel `const` arrays indexed by `config`,
##   so the decoder is a single indexed lookup, not a 32-arm branch.
## - `OpusHead.compose` mirrors `parseOpusHead` byte-for-byte, which the
##   roundtrip tests pin.

import std/math
import std/options
import ./../codecs
import ./../errors
import ./../packet
import ./../audio
import ./../source

const
  OpusSampleRateHz* = 48_000'u32
    ## Opus decodes at 48 kHz always (RFC 7845 §5.1); the input sample
    ## rate in `OpusHead` is metadata only.
  OpusMaxFrameBytes* = 1275
    ## Largest single compressed frame (§3.2.1 two-byte length cap).
  OpusMaxFramesPerPacket* = 48
    ## Largest code-3 frame count (§3.2.5 R5: 120 ms / 2.5 ms frames).

type
  OpusMode* = enum
    ## Operating mode from the TOC `config` field (RFC 6716 Table 2).
    omSilkOnly
    omHybrid
    omCeltOnly

  OpusBandwidth* = enum
    ## Audio bandwidth from the TOC `config` field (RFC 6716 §2).
    obNb  ## Narrowband, 4 kHz.
    obMb  ## Medium-band, 6 kHz.
    obWb  ## Wideband, 8 kHz.
    obSwb ## Super-wideband, 12 kHz.
    obFb  ## Fullband, 20 kHz.

  OpusFrameCode* = enum
    ## Frame-packing code from the TOC `c` field (RFC 6716 §3.1).
    ofcOne        ## Code 0: one frame.
    ofcTwoEqual   ## Code 1: two equal-size frames.
    ofcTwoUnequal ## Code 2: two frames, explicit first length.
    ofcArbitrary  ## Code 3: signalled count, optional VBR + padding.

  OpusToc* = object
    ## Decoded TOC byte (RFC 6716 §3.1).
    config*: uint8
    mode*: OpusMode
    bandwidth*: OpusBandwidth
    frameTenthsMs*: uint16 ## Per-frame duration in 0.1 ms (25..600).
    stereo*: bool
    code*: OpusFrameCode

  OpusFrame* = object
    ## One compressed frame as offsets into the parsed packet buffer.
    start*: int
    len*: int

  OpusPacketInfo* = object
    ## Parsed packet: TOC plus per-frame views plus padding size.
    toc*: OpusToc
    frames*: seq[OpusFrame]
    padding*: int

  OpusMappingTable* = object
    ## RFC 7845 §5.1.1 channel-mapping table.
    streamCount*: uint8  ## N coded streams; always >= 1.
    coupledCount*: uint8 ## M stereo streams; first M of N are stereo.
    mapping*: seq[uint8] ## One index per output channel; 255 = silence.

  OpusHead* = object
    ## RFC 7845 §5.1 identification header.
    version*: uint8
    channelCount*: uint8
    preSkip*: uint16     ## 48 kHz samples to discard at start-up.
    inputSampleRate*: uint32 ## Metadata only; 0 = unspecified.
    outputGainQ78*: int16    ## Q7.8 dB; apply via `outputGainLinear`.
    mappingFamily*: uint8
    mapping*: OpusMappingTable

  PreSkip* = object
    ## Threads the §5.1 pre-skip across packets.
    remaining*: uint32

const
  OpusHeadMagic = "OpusHead"
  OpusHeadMinLen = 19

  # RFC 6716 §3.1 Table 2, indexed by `config` (0..31).
  modeForConfig: array[32, OpusMode] = [
    omSilkOnly, omSilkOnly, omSilkOnly, omSilkOnly,
    omSilkOnly, omSilkOnly, omSilkOnly, omSilkOnly,
    omSilkOnly, omSilkOnly, omSilkOnly, omSilkOnly,
    omHybrid, omHybrid, omHybrid, omHybrid,
    omCeltOnly, omCeltOnly, omCeltOnly, omCeltOnly,
    omCeltOnly, omCeltOnly, omCeltOnly, omCeltOnly,
    omCeltOnly, omCeltOnly, omCeltOnly, omCeltOnly,
    omCeltOnly, omCeltOnly, omCeltOnly, omCeltOnly]
  bwForConfig: array[32, OpusBandwidth] = [
    obNb, obNb, obNb, obNb,
    obMb, obMb, obMb, obMb,
    obWb, obWb, obWb, obWb,
    obSwb, obSwb, obFb, obFb,
    obNb, obNb, obNb, obNb,
    obWb, obWb, obWb, obWb,
    obSwb, obSwb, obSwb, obSwb,
    obFb, obFb, obFb, obFb]
  tenthsForConfig: array[32, uint16] = [
    100, 200, 400, 600,
    100, 200, 400, 600,
    100, 200, 400, 600,
    100, 200, 100, 200,
    25, 50, 100, 200,
    25, 50, 100, 200,
    25, 50, 100, 200,
    25, 50, 100, 200]

proc opusTocFromByte*(b: uint8): OpusToc {.inline.} =
  ## Decodes one TOC byte. Total function: every `uint8` is valid.
  let config = b shr 3
  let s = (b shr 2) and 1
  let c = b and 3
  let code =
    case c
    of 0: ofcOne
    of 1: ofcTwoEqual
    of 2: ofcTwoUnequal
    else: ofcArbitrary
  OpusToc(config: config, mode: modeForConfig[config],
    bandwidth: bwForConfig[config], frameTenthsMs: tenthsForConfig[config],
    stereo: s == 1, code: code)

proc parseOpusToc*(data: openArray[uint8]): OpusToc {.inline.} =
  ## Parses the TOC byte at the front of a packet (RFC 6716 §3.1 R1).
  if data.len == 0:
    raise decodeError("opus: empty packet")
  opusTocFromByte(data[0])

proc composeTocByte*(mode: OpusMode; bw: OpusBandwidth;
    tenthsMs: uint16; stereo: bool; code: OpusFrameCode): uint8 =
  ## Inverse of `opusTocFromByte`; raises `ekDecode` when the triple has
  ## no Table-2 row (e.g. SILK-only SWB, CELT-only 40 ms).
  var found = -1
  for c in 0 .. 31:
    if modeForConfig[c] == mode and bwForConfig[c] == bw and
        tenthsForConfig[c] == tenthsMs:
      found = c
      break
  if found < 0:
    raise decodeError("opus: no Table-2 config for (mode, bandwidth, size)")
  let s = if stereo: 1'u8 else: 0'u8
  let cc =
    case code
    of ofcOne: 0'u8
    of ofcTwoEqual: 1'u8
    of ofcTwoUnequal: 2'u8
    of ofcArbitrary: 3'u8
  (found.uint8 shl 3) or (s shl 2) or cc

proc frameCountRange*(toc: OpusToc): tuple[lo, hi: int] {.inline.} =
  ## Frame-count bounds known from the TOC alone; code 3 needs the
  ## §3.2.5 count byte to resolve (1..48).
  case toc.code
  of ofcOne: (1, 1)
  of ofcTwoEqual, ofcTwoUnequal: (2, 2)
  of ofcArbitrary: (1, OpusMaxFramesPerPacket)

proc outputSamplesPerChannel*(tenthsMs: uint16): int {.inline.} =
  ## 48 kHz samples per channel for one Opus frame. All six Table-2
  ## durations divide evenly (2.5 ms -> 120).
  tenthsMs.int * 48 div 10

proc outputSamplesPerPacket*(info: OpusPacketInfo): int {.inline.} =
  info.frames.len * outputSamplesPerChannel(info.toc.frameTenthsMs)

proc decodeOpusLength*(data: openArray[uint8];
    pos: int): tuple[len, consumed: int] =
  ## Decodes one §3.2.1 length at `pos`. Zero is legal (DTX marker).
  if pos < 0 or pos >= data.len:
    raise decodeError("opus: truncated frame length")
  let first = data[pos].int
  if first < 252:
    (first, 1)
  else:
    if pos + 1 >= data.len:
      raise decodeError("opus: truncated two-byte frame length")
    (data[pos + 1].int * 4 + first, 2)

proc parseCode0(bodyLen: int; base: int): tuple[frames: seq[OpusFrame],
    padding: int] =
  ## §3.2.2: the body is one frame (R2: <= 1275 bytes).
  if bodyLen > OpusMaxFrameBytes:
    raise decodeError("opus: code-0 frame exceeds 1275 bytes")
  (@[OpusFrame(start: base, len: bodyLen)], 0)

proc parseCode1(bodyLen: int; base: int): tuple[frames: seq[OpusFrame],
    padding: int] =
  ## §3.2.3: two equal frames (R3: body length must be even).
  if (bodyLen and 1) != 0:
    raise decodeError("opus: code-1 body length must be even")
  let half = bodyLen div 2
  if half > OpusMaxFrameBytes:
    raise decodeError("opus: code-1 frame exceeds 1275 bytes")
  (@[OpusFrame(start: base, len: half),
    OpusFrame(start: base + half, len: half)], 0)

proc parseCode2(data: openArray[uint8]; bodyAt, bodyLen: int): tuple[
    frames: seq[OpusFrame], padding: int] =
  ## §3.2.4: explicit first-frame length, rest is the second frame.
  let (n1, consumed) = decodeOpusLength(data, bodyAt)
  if n1 > OpusMaxFrameBytes:
    raise decodeError("opus: code-2 first frame exceeds 1275 bytes")
  if n1 > bodyLen - consumed:
    raise decodeError("opus: code-2 first length overruns packet")
  let rest = bodyLen - consumed - n1
  if rest > OpusMaxFrameBytes:
    raise decodeError("opus: code-2 second frame exceeds 1275 bytes")
  (@[OpusFrame(start: bodyAt + consumed, len: n1),
    OpusFrame(start: bodyAt + consumed + n1, len: rest)], 0)

proc parseCode3(data: openArray[uint8]; bodyAt, bodyLen: int): tuple[
    frames: seq[OpusFrame], padding: int] =
  ## §3.2.5: signalled count M, optional padding, optional VBR lengths.
  ## Wire layout per Figure 5 (MSB-first): v = 0x80, p = 0x40, M = low 6.
  if bodyLen < 1:
    raise decodeError("opus: code-3 packet missing frame-count byte")
  let fc = data[bodyAt]
  let vbr = (fc and 0x80) != 0
  let padded = (fc and 0x40) != 0
  let m = (fc and 0x3F).int
  if m == 0 or m > OpusMaxFramesPerPacket:
    raise decodeError("opus: code-3 frame count out of range")
  var cursor = bodyAt + 1
  let bodyEnd = bodyAt + bodyLen
  var padBytes = 0
  var padHeader = 0
  if padded:
    while true:
      if cursor >= bodyEnd:
        raise decodeError("opus: code-3 truncated padding chain")
      let b = data[cursor].int
      inc cursor
      inc padHeader
      if b == 255:
        padBytes += 254
      else:
        padBytes += b
        break
  # R6/R7: header + padding bytes must leave room for the count byte.
  if padHeader + padBytes + 1 > bodyLen:
    raise decodeError("opus: code-3 padding overruns packet")
  var frames: seq[OpusFrame] = @[]
  if vbr:
    var declared = 0
    for i in 0 ..< m - 1:
      let (n, consumed) = decodeOpusLength(data, cursor)
      if n > OpusMaxFrameBytes:
        raise decodeError("opus: code-3 frame exceeds 1275 bytes")
      cursor += consumed
      if declared + n + padBytes > bodyEnd - cursor:
        raise decodeError("opus: code-3 VBR lengths overrun packet")
      frames.add(OpusFrame(start: 0, len: n)) # start fixed below
      declared += n
    let lastLen = bodyEnd - cursor - padBytes - declared
    if lastLen < 0 or lastLen > OpusMaxFrameBytes:
      raise decodeError("opus: code-3 last frame size invalid")
    var at = cursor
    for i in 0 ..< frames.len:
      frames[i].start = at
      at += frames[i].len
    frames.add(OpusFrame(start: at, len: lastLen))
  else:
    let r = bodyEnd - cursor - padBytes
    if r < 0 or r mod m != 0:
      raise decodeError("opus: code-3 CBR size not a multiple of M")
    let per = r div m
    if per > OpusMaxFrameBytes:
      raise decodeError("opus: code-3 frame exceeds 1275 bytes")
    var at = cursor
    for i in 0 ..< m:
      frames.add(OpusFrame(start: at, len: per))
      at += per
  (frames, padBytes)

proc parseOpusPacket*(data: openArray[uint8]): OpusPacketInfo =
  ## Parses one complete Opus packet (TOC + §3.2 packing). Frame views
  ## borrow `data` via offsets; a zero-length frame is a legal DTX
  ## marker. Raises `ekDecode` on any §3.2 violation.
  let toc = parseOpusToc(data)
  let bodyAt = 1
  let bodyLen = data.len - 1
  let (frames, padding) =
    case toc.code
    of ofcOne: parseCode0(bodyLen, bodyAt)
    of ofcTwoEqual: parseCode1(bodyLen, bodyAt)
    of ofcTwoUnequal: parseCode2(data, bodyAt, bodyLen)
    of ofcArbitrary: parseCode3(data, bodyAt, bodyLen)
  OpusPacketInfo(toc: toc, frames: frames, padding: padding)

proc validateOpusPacket*(data: openArray[uint8]): OpusPacketInfo {.inline.} =
  ## Framing check that converts index defects into `ekDecode` so only
  ## `AudioError` ever escapes hostile input.
  try:
    parseOpusPacket(data)
  except AudioError as e:
    raise e
  except IndexDefect, RangeDefect:
    raise decodeError("opus: invalid packet offsets")

# ---------------------------------------------------------- OpusHead ---

proc parseOpusHead*(data: openArray[uint8]): OpusHead =
  ## Parses an `OpusHead` identification packet (RFC 7845 §5.1 + §5.1.1).
  try:
    if data.len < OpusHeadMinLen:
      raise decodeError("opus: OpusHead too short")
    for i in 0 ..< 8:
      if data[i] != OpusHeadMagic[i].uint8:
        raise decodeError("opus: OpusHead missing magic signature")
    let version = data[8]
    if (version shr 4) > 0:
      raise decodeError("opus: OpusHead incompatible major version")
    let channels = data[9]
    if channels == 0:
      raise decodeError("opus: OpusHead channel count is zero")
    let preSkip =
      data[10].uint16 or (data[11].uint16 shl 8)
    let inputRate = data[12].uint32 or (data[13].uint32 shl 8) or
      (data[14].uint32 shl 16) or (data[15].uint32 shl 24)
    let gain = cast[int16](data[16].uint16 or (data[17].uint16 shl 8))
    let family = data[18]
    var table: OpusMappingTable
    if family == 0:
      if channels > 2:
        raise decodeError("opus: OpusHead family 0 allows 1..2 channels")
      table.streamCount = 1
      table.coupledCount = channels - 1
      table.mapping = newSeq[uint8](channels)
      for c in 0 ..< channels.int:
        table.mapping[c] = c.uint8
    else:
      if family == 1 and channels > 8:
        raise decodeError("opus: OpusHead family 1 allows 1..8 channels")
      let need = OpusHeadMinLen + 2 + channels.int
      if data.len < need:
        raise decodeError("opus: OpusHead truncated mapping table")
      let n = data[19]
      let m = data[20]
      if n == 0:
        raise decodeError("opus: OpusHead stream count is zero")
      if m > n:
        raise decodeError("opus: OpusHead coupled exceeds stream count")
      if m.uint16 + n.uint16 > 255:
        raise decodeError("opus: OpusHead decoded channels exceed 255")
      let decoded = m + n
      table.streamCount = n
      table.coupledCount = m
      table.mapping = newSeq[uint8](channels)
      for c in 0 ..< channels.int:
        let idx = data[21 + c]
        if idx != 255 and idx >= decoded:
          raise decodeError("opus: OpusHead mapping index out of range")
        table.mapping[c] = idx
    OpusHead(version: version, channelCount: channels, preSkip: preSkip,
      inputSampleRate: inputRate, outputGainQ78: gain,
      mappingFamily: family, mapping: table)
  except AudioError as e:
    raise e
  except IndexDefect, RangeDefect:
    raise decodeError("opus: OpusHead offsets invalid")

proc composeOpusHead*(h: OpusHead): seq[uint8] =
  ## Serializes `h`; enforces the same MUSTs as the parser so output
  ## always reparses equal.
  if (h.version shr 4) > 0:
    raise decodeError("opus: OpusHead incompatible major version")
  if h.channelCount == 0:
    raise decodeError("opus: OpusHead channel count is zero")
  result = newSeq[uint8](OpusHeadMinLen)
  for i in 0 ..< 8:
    result[i] = OpusHeadMagic[i].uint8
  result[8] = h.version
  result[9] = h.channelCount
  result[10] = (h.preSkip and 0xFF).uint8
  result[11] = (h.preSkip shr 8).uint8
  result[12] = (h.inputSampleRate and 0xFF).uint8
  result[13] = ((h.inputSampleRate shr 8) and 0xFF).uint8
  result[14] = ((h.inputSampleRate shr 16) and 0xFF).uint8
  result[15] = ((h.inputSampleRate shr 24) and 0xFF).uint8
  let g = cast[uint16](h.outputGainQ78)
  result[16] = (g and 0xFF).uint8
  result[17] = (g shr 8).uint8
  result[18] = h.mappingFamily
  if h.mappingFamily == 0:
    if h.channelCount > 2:
      raise decodeError("opus: OpusHead family 0 allows 1..2 channels")
    if h.mapping.streamCount != 1 or
        h.mapping.coupledCount != h.channelCount - 1 or
        h.mapping.mapping.len != h.channelCount.int:
      raise decodeError("opus: OpusHead family 0 table must be default")
    for c in 0 ..< h.channelCount.int:
      if h.mapping.mapping[c] != c.uint8:
        raise decodeError("opus: OpusHead family 0 table must be default")
  else:
    if h.mappingFamily == 1 and h.channelCount > 8:
      raise decodeError("opus: OpusHead family 1 allows 1..8 channels")
    if h.mapping.mapping.len != h.channelCount.int:
      raise decodeError("opus: OpusHead mapping length mismatch")
    if h.mapping.streamCount == 0:
      raise decodeError("opus: OpusHead stream count is zero")
    if h.mapping.coupledCount > h.mapping.streamCount:
      raise decodeError("opus: OpusHead coupled exceeds stream count")
    if h.mapping.coupledCount.uint16 + h.mapping.streamCount.uint16 > 255:
      raise decodeError("opus: OpusHead decoded channels exceed 255")
    let decoded = h.mapping.coupledCount + h.mapping.streamCount
    result.add(h.mapping.streamCount)
    result.add(h.mapping.coupledCount)
    for c in 0 ..< h.mapping.mapping.len:
      let idx = h.mapping.mapping[c]
      if idx != 255 and idx >= decoded:
        raise decodeError("opus: OpusHead mapping index out of range")
      result.add(idx)

proc decodedChannels*(t: OpusMappingTable): int {.inline.} =
  t.coupledCount.int + t.streamCount.int

proc outputGainLinear*(h: OpusHead): float64 {.inline.} =
  ## Linear scale for the §5.1 output gain (`pow(10, g / (20*256))`).
  pow(10.0, h.outputGainQ78.float64 / (20.0 * 256.0))

proc applyOutputGain*(pcm: var openArray[int16]; gainQ78: int16) =
  ## Applies a §5.1 gain in place, saturating to `int16`. Zero is a no-op.
  if gainQ78 == 0:
    return
  let scale = pow(10.0, gainQ78.float64 / (20.0 * 256.0))
  for i in 0 ..< pcm.len:
    let v = (pcm[i].float64 * scale).round
    pcm[i] =
      if v > 32767.0: 32767'i16
      elif v < -32768.0: -32768'i16
      else: v.int16

proc newPreSkip*(preSkip: uint16): PreSkip {.inline.} =
  PreSkip(remaining: preSkip.uint32)

proc preSkipFromHead*(h: OpusHead): PreSkip {.inline.} =
  newPreSkip(h.preSkip)

proc consumePreSkip*(p: var PreSkip; samplesPerChannel: int): int {.inline.} =
  ## Registers newly-decoded samples, returns how many leading
  ## per-channel samples to drop. Saturates at zero.
  if samplesPerChannel <= 0 or p.remaining == 0:
    return 0
  let drop = min(samplesPerChannel, p.remaining.int)
  p.remaining -= drop.uint32
  drop

proc opusChannelsToChannels*(n: int): Channels =
  ## Opus output layouts (Vorbis-order sets, same as `flacChannels`).
  case n
  of 1: positioned(PosFrontLeft)
  of 2: ChStereo
  of 3: Ch3
  of 4: ChQuad
  of 5: Ch5
  of 6: Ch51
  of 7: Ch7
  of 8: Ch71
  else:
    if n in 9 .. 255: discrete(n)
    else: raise decodeError("opus: invalid channel count")

# ---------------------------------------------------------- Routing ---

type
  OpusSilkBandwidth* = enum
    ## Internal SILK-layer bandwidth (§4.2 runs at NB/MB/WB only).
    osbNb
    osbMb
    osbWb

  OpusRouting* = object
    ## Per-frame §4 dispatch decision, derived purely from the TOC.
    silkLayer*: bool ## SILK present (SILK-only or Hybrid).
    celtLayer*: bool ## CELT present (Hybrid or CELT-only).
    silkBandwidth*: OpusSilkBandwidth ## Valid when `silkLayer`.
    silkFramesPerChannel*: int         ## §4.2.2 count, when `silkLayer`.
    lbrrBits*: bool ## Possible §4.2.4 per-frame LBRR bytes (40/60 ms).

proc silkFrameCount*(tenthsMs: uint16): int =
  ## §4.2.2 SILK frames per Opus frame per channel (0 when the duration
  ## only occurs in CELT-only configs).
  case tenthsMs
  of 100, 200: 1
  of 400: 2
  of 600: 3
  else: 0

proc routeOpusFrame*(toc: OpusToc): OpusRouting =
  ## Answers the three §4 dispatch questions before the first
  ## range-coded symbol: which layers run, the SILK internal bandwidth
  ## (pinned to WB for Hybrid per §4.2), and the SILK frame count.
  ## Total over every Table-2 triple.
  let silk = toc.mode != omCeltOnly
  let celt = toc.mode != omSilkOnly
  var bw = osbWb
  var n = 0
  if silk:
    bw =
      if toc.mode == omHybrid: osbWb
      else:
        case toc.bandwidth
        of obNb: osbNb
        of obMb: osbMb
        else: osbWb # SWB/FB never pair with SILK-only; safest pin.
    n = silkFrameCount(toc.frameTenthsMs)
    if n == 0:
      n = 1 # Defensive: Table 2 always gives SILK 10+ ms.
  OpusRouting(silkLayer: silk, celtLayer: celt, silkBandwidth: bw,
    silkFramesPerChannel: n,
    lbrrBits: silk and (toc.frameTenthsMs == 400 or
      toc.frameTenthsMs == 600))

proc channelCount*(r: OpusRouting; stereo: bool): int {.inline.} =
  if stereo: 2 else: 1

proc totalSilkFrames*(r: OpusRouting; stereo: bool): int {.inline.} =
  ## Regular SILK frames across all channels (0 for CELT-only).
  if not r.silkLayer: 0
  else: r.silkFramesPerChannel * (if stereo: 2 else: 1)

# ------------------------------------------------------------ Decoder ---

type
  OpusDecoder* = ref object of AudioDecoder
    params*: AudioCodecParameters
    opts*: AudioDecoderOptions
    head*: Option[OpusHead]
    preSkip*: PreSkip

proc newOpusDecoder*(params: AudioCodecParameters;
    opts = defaultDecoderOptions()): OpusDecoder =
  ## Builds the Step-A decoder: parses `extraData` as `OpusHead` when it
  ## carries the magic, otherwise keeps container-provided parameters.
  var head = none(OpusHead)
  var skip = PreSkip(remaining: 0)
  if params.extraData.len >= 8:
    var isHead = true
    for i in 0 ..< 8:
      if params.extraData[i] != OpusHeadMagic[i].uint8:
        isHead = false
        break
    if isHead:
      let h = parseOpusHead(params.extraData)
      skip = preSkipFromHead(h)
      head = some(h)
  OpusDecoder(params: params, opts: opts, head: head, preSkip: skip)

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
  if d.head.isSome:
    d.preSkip = preSkipFromHead(d.head.get)

proc decodeOpusData(d: OpusDecoder; data: openArray[uint8]): int =
  ## Validates framing, then stops: SILK/CELT payload decode lands in
  ## the next step. Returns the per-channel sample count the packet
  ## *would* produce so pre-skip accounting stays testable.
  let info = validateOpusPacket(data)
  let perCh = outputSamplesPerChannel(info.toc.frameTenthsMs) *
    info.frames.len
  if d.opts.gapless and d.preSkip.remaining > 0:
    discard consumePreSkip(d.preSkip, perCh)
  raise unsupportedError("opus: SILK/CELT layer decode not yet implemented")

method decodePacket*(d: OpusDecoder; pkt: Packet): AudioSamples =
  try:
    discard d.decodeOpusData(pkt.data)
    raise unsupportedError("opus: unreachable")
  except AudioError as e:
    raise e
  except IndexDefect, RangeDefect:
    raise decodeError("opus: invalid bitstream")

proc decodePacketView*(d: OpusDecoder; v: PacketView): AudioSamples =
  ## View-based `decodePacket`: identical gating, no packet copy.
  try:
    let n = v.win.len
    if v.win.base == nil and n > 0:
      raise decodeError("opus: null packet window")
    if n == 0:
      discard validateOpusPacket([])
    else:
      var buf = newSeq[uint8](n)
      copyMem(addr buf[0], v.win.base, n)
      discard validateOpusPacket(buf)
    raise unsupportedError("opus: SILK/CELT layer decode not yet implemented")
  except AudioError as e:
    raise e
  except IndexDefect, RangeDefect:
    raise decodeError("opus: invalid bitstream")

method lastDecoded*(d: OpusDecoder): AudioSamples =
  raise unsupportedError("opus: no frames decoded yet")
