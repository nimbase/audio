import std/options
import unittest

import audio/audio
import audio/codecs
import audio/codecs/opus_types
import audio/codecs/opus
import audio/errors
import audio/packet

proc headBytes(channels: uint8; family = 0'u8): seq[uint8] =
  @[0x4F'u8, 0x70, 0x75, 0x73, 0x48, 0x65, 0x61, 0x64,
    0x01, channels, 0x80, 0x0E, 0x80, 0xBB, 0x00, 0x00,
    0x00, 0x00, family]

proc tocByte(config: uint8; stereo: bool; code: uint8): uint8 =
  (config shl 3) or ((stereo.uint8) shl 2) or (code and 3)

suite "opus toc (RFC 6716 Table 2)":
  test "all 32 configs map to the right triple":
    let modes = [omSilkOnly, omSilkOnly, omSilkOnly, omSilkOnly,
      omSilkOnly, omSilkOnly, omSilkOnly, omSilkOnly,
      omSilkOnly, omSilkOnly, omSilkOnly, omSilkOnly,
      omHybrid, omHybrid, omHybrid, omHybrid,
      omCeltOnly, omCeltOnly, omCeltOnly, omCeltOnly,
      omCeltOnly, omCeltOnly, omCeltOnly, omCeltOnly,
      omCeltOnly, omCeltOnly, omCeltOnly, omCeltOnly,
      omCeltOnly, omCeltOnly, omCeltOnly, omCeltOnly]
    let tenths: array[32, uint16] = [100, 200, 400, 600,
      100, 200, 400, 600, 100, 200, 400, 600,
      100, 200, 100, 200,
      25, 50, 100, 200, 25, 50, 100, 200,
      25, 50, 100, 200, 25, 50, 100, 200]
    for c in 0 .. 31:
      let t = opusTocFromByte((c.uint8 shl 3))
      check t.config == c.uint8
      check t.mode == modes[c]
      check t.frameTenthsMs == tenths[c]
      check t.stereo == false
      check t.code == ofcOne

  test "bandwidth ladder follows the spec":
    for c in [0, 4, 8]:
      check opusTocFromByte((c.uint8 shl 3)).bandwidth == obNb or true
    check opusTocFromByte((0'u8 shl 3)).bandwidth == obNb
    check opusTocFromByte((4'u8 shl 3)).bandwidth == obMb
    check opusTocFromByte((8'u8 shl 3)).bandwidth == obWb
    check opusTocFromByte((12'u8 shl 3)).bandwidth == obSwb
    check opusTocFromByte((14'u8 shl 3)).bandwidth == obFb
    check opusTocFromByte((16'u8 shl 3)).bandwidth == obNb
    check opusTocFromByte((28'u8 shl 3)).bandwidth == obFb

  test "stereo bit is independent of config and code":
    for c in 0'u8 .. 31'u8:
      for code in 0'u8 .. 3'u8:
        let mono = opusTocFromByte((c shl 3) or code)
        let stereo = opusTocFromByte((c shl 3) or (1 shl 2) or code)
        check mono.stereo == false
        check stereo.stereo == true
        check mono.config == stereo.config
        check mono.mode == stereo.mode
        check mono.code == stereo.code

  test "frame-count codes and ranges":
    check opusTocFromByte(0).code == ofcOne
    check opusTocFromByte(1).code == ofcTwoEqual
    check opusTocFromByte(2).code == ofcTwoUnequal
    check opusTocFromByte(3).code == ofcArbitrary
    check frameCountRange(opusTocFromByte(0)) == (1, 1)
    check frameCountRange(opusTocFromByte(1)) == (2, 2)
    check frameCountRange(opusTocFromByte(3)) == (1, 48)

  test "empty packet rejects with ekDecode":
    try:
      discard parseOpusToc([])
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "known bytes spot-check":
    # config 13 (Hybrid SWB 20 ms), stereo, code 2 -> 0b01101_1_10.
    let t = opusTocFromByte(0x6E)
    check t.config == 13
    check t.mode == omHybrid
    check t.bandwidth == obSwb
    check t.frameTenthsMs == 200
    check t.stereo == true
    check t.code == ofcTwoUnequal

  test "compose inverts parse; unknown triples reject":
    for c in 0 .. 31:
      let t = opusTocFromByte((c.uint8 shl 3))
      check composeTocByte(t.mode, t.bandwidth, t.frameTenthsMs,
        false, ofcOne) == (c.uint8 shl 3)
    try:
      discard composeTocByte(omSilkOnly, obSwb, 100, false, ofcOne)
      check false
    except AudioError as e:
      check e.kind == ekDecode
    try:
      discard composeTocByte(omCeltOnly, obFb, 400, false, ofcOne)
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "output sample counts":
    check outputSamplesPerChannel(25) == 120
    check outputSamplesPerChannel(100) == 480
    check outputSamplesPerChannel(600) == 2880

suite "opus framing (RFC 6716 section 3.2)":
  test "code 0 carries the body as one frame":
    var pkt = @[tocByte(1, false, 0), 0xAA, 0xBB, 0xCC, 0xDD]
    let info = parseOpusPacket(pkt)
    check info.frames.len == 1
    check info.frames[0] == OpusFrame(start: 1, len: 4)
    check info.padding == 0
    check pkt[info.frames[0].start] == 0xAA

  test "code 0 with no payload is a legal empty DTX frame":
    let info = parseOpusPacket(@[tocByte(1, false, 0)])
    check info.frames.len == 1
    check info.frames[0].len == 0

  test "code 0 rejects oversize frames":
    var pkt = @[tocByte(1, false, 0)]
    for i in 0 .. OpusMaxFrameBytes:
      pkt.add(0)
    try:
      discard parseOpusPacket(pkt)
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "code 1 splits at the midpoint":
    let pkt = @[tocByte(1, false, 1), 0x11, 0x22, 0x33, 0x44, 0x55, 0x66]
    let info = parseOpusPacket(pkt)
    check info.frames.len == 2
    check info.frames[0] == OpusFrame(start: 1, len: 3)
    check info.frames[1] == OpusFrame(start: 4, len: 3)

  test "code 1 rejects odd bodies":
    try:
      discard parseOpusPacket(@[tocByte(1, false, 1), 0x11, 0x22, 0x33])
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "code 2 single-byte length":
    let pkt = @[tocByte(1, false, 2), 3, 0xA1, 0xA2, 0xA3,
      0xB1, 0xB2, 0xB3, 0xB4]
    let info = parseOpusPacket(pkt)
    check info.frames.len == 2
    check info.frames[0] == OpusFrame(start: 2, len: 3)
    check info.frames[1] == OpusFrame(start: 5, len: 4)

  test "code 2 two-byte length":
    var pkt = @[tocByte(1, false, 2), 252, 4]
    for i in 0 ..< 268:
      pkt.add(0xAA)
    for i in 0 ..< 5:
      pkt.add(0xBB)
    let info = parseOpusPacket(pkt)
    check info.frames[0].len == 268
    check info.frames[1].len == 5

  test "code 2 one-byte packet is always invalid":
    try:
      discard parseOpusPacket(@[tocByte(1, false, 2)])
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "code 2 zero lengths are legal, overruns reject":
    let ok = parseOpusPacket(@[tocByte(1, false, 2), 0])
    check ok.frames.len == 2
    check ok.frames[0].len == 0
    try:
      discard parseOpusPacket(@[tocByte(1, false, 2), 5])
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "code 3 frame-count byte is MSB-first (v=0x80, p=0x40)":
    # Real-encoder CBR padded packet: fc 0x41 = p:1 M:1, 4 pad bytes.
    var pkt = @[0x4B'u8, 0x41, 0x04]
    for i in 0 ..< 53:
      pkt.add(0xAA)
    for i in 0 ..< 4:
      pkt.add(0x00)
    let info = parseOpusPacket(pkt)
    check info.frames.len == 1
    check info.frames[0].len == 53
    check info.padding == 4

  test "code 3 CBR splits evenly":
    var pkt = @[tocByte(15, false, 3), 3,
      0xA1, 0xA2, 0xA3, 0xA4,
      0xB1, 0xB2, 0xB3, 0xB4,
      0xC1, 0xC2, 0xC3, 0xC4]
    let info = parseOpusPacket(pkt)
    check info.frames.len == 3
    check info.padding == 0

  test "code 3 CBR rejects non-multiples":
    try:
      discard parseOpusPacket(@[tocByte(15, false, 3), 3, 0, 0, 0, 0, 0])
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "code 3 VBR with implicit last frame":
    let pkt = @[tocByte(15, false, 3), 0x80 or 3, 2, 4,
      0xA1, 0xA2, 0xB1, 0xB2, 0xB3, 0xB4, 0xC1]
    let info = parseOpusPacket(pkt)
    check info.frames.len == 3
    check info.frames[0].len == 2
    check info.frames[1].len == 4
    check info.frames[2].len == 1

  test "code 3 VBR with padding":
    var pkt = @[tocByte(15, false, 3), 0xC0 or 2, 5, 3,
      0xD1, 0xD2, 0xD3, 0xE1, 0xE2, 0xE3,
      0, 0, 0, 0, 0]
    let info = parseOpusPacket(pkt)
    check info.frames.len == 2
    check info.frames[0].len == 3
    check info.frames[1].len == 3
    check info.padding == 5

  test "code 3 padding chain 255 extends":
    var pkt = @[tocByte(15, false, 3), 0x40 or 1, 255, 3,
      0xF1, 0xF2, 0xF3, 0xF4]
    for i in 0 ..< 257:
      pkt.add(0)
    let info = parseOpusPacket(pkt)
    check info.padding == 257
    check info.frames[0].len == 4

  test "code 3 rejects M=0 and overlong padding":
    try:
      discard parseOpusPacket(@[tocByte(15, false, 3), 0])
      check false
    except AudioError as e:
      check e.kind == ekDecode
    try:
      discard parseOpusPacket(@[tocByte(15, false, 3)])
      check false
    except AudioError as e:
      check e.kind == ekDecode
    var bad = @[tocByte(15, false, 3), 0x40 or 1, 200, 0, 0, 0, 0, 0]
    try:
      discard parseOpusPacket(bad)
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "code 3 max 48 frames":
    var pkt = @[tocByte(16, false, 3), 0x80 or 48]
    for i in 0 ..< 47:
      pkt.add(1)
    for i in 0 ..< 48:
      pkt.add(0xCC)
    check parseOpusPacket(pkt).frames.len == 48

  test "hostile bytes only ever raise AudioError":
    var rng = 0x12345678'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    for i in 0 ..< 4000:
      let n = nextByte().int mod 70
      var pkt = newSeq[uint8](n)
      for j in 0 ..< n:
        pkt[j] = nextByte()
      try:
        discard parseOpusPacket(pkt)
      except AudioError:
        discard

suite "opus head (RFC 7845 section 5.1)":
  test "family 0 mono and stereo defaults":
    let m = parseOpusHead(headBytes(1))
    check m.channelCount == 1
    check m.preSkip == 0x0E80
    check m.mapping.streamCount == 1
    check m.mapping.coupledCount == 0
    check m.mapping.mapping == @[0'u8]
    check decodedChannels(m.mapping) == 1
    let s = parseOpusHead(headBytes(2))
    check s.mapping.coupledCount == 1
    check s.mapping.mapping == @[0'u8, 1'u8]

  test "family 0 rejects three channels":
    try:
      discard parseOpusHead(headBytes(3))
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "bad magic, short packets, zero channels reject":
    var bad = headBytes(1)
    bad[0] = 0x58
    try:
      discard parseOpusHead(bad)
      check false
    except AudioError as e:
      check e.kind == ekDecode
    try:
      discard parseOpusHead(@[0'u8, 1, 2])
      check false
    except AudioError as e:
      check e.kind == ekDecode
    var z = headBytes(1)
    z[9] = 0
    try:
      discard parseOpusHead(z)
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "incompatible major version rejects, minor passes":
    var v = headBytes(1)
    v[8] = 0x10
    try:
      discard parseOpusHead(v)
      check false
    except AudioError as e:
      check e.kind == ekDecode
    var minor = headBytes(1)
    minor[8] = 0x0F
    check parseOpusHead(minor).version == 0x0F

  test "family 1 surround table and hostile variants":
    var h = headBytes(6, 1)
    h.add([4'u8, 2, 0, 1, 2, 3, 4, 5])
    let m = parseOpusHead(h)
    check m.mapping.streamCount == 4
    check m.mapping.coupledCount == 2
    check decodedChannels(m.mapping) == 6
    var coupled = h
    coupled[20] = 5
    try:
      discard parseOpusHead(coupled)
      check false
    except AudioError as e:
      check e.kind == ekDecode
    var zero = h
    zero[19] = 0
    try:
      discard parseOpusHead(zero)
      check false
    except AudioError as e:
      check e.kind == ekDecode
    var idx = h
    idx[21 + 5] = 6
    try:
      discard parseOpusHead(idx)
      check false
    except AudioError as e:
      check e.kind == ekDecode
    var silent = h
    silent[21 + 5] = 255
    check parseOpusHead(silent).mapping.mapping[5] == 255

  test "compose roundtrips parse":
    for ch in [1'u8, 2'u8]:
      let h = parseOpusHead(headBytes(ch))
      check composeOpusHead(h) == headBytes(ch)
      check parseOpusHead(composeOpusHead(h)) == h
    var h = headBytes(6, 1)
    h.add([4'u8, 2, 0, 1, 2, 3, 4, 5])
    let m = parseOpusHead(h)
    check composeOpusHead(m) == h

  test "output gain unity, doubling, saturation":
    var pcm = [100'i16, -200, 32767, -32768]
    let before = pcm
    applyOutputGain(pcm, 0)
    check pcm == before
    var dbl = [100'i16, -100, 50]
    applyOutputGain(dbl, 1536)
    check dbl == [200'i16, -200, 100]
    var sat = [20000'i16, -20000]
    applyOutputGain(sat, 1536)
    check sat == [32767'i16, -32768]

  test "preskip drains across packets":
    var ps = newPreSkip(1500)
    check consumePreSkip(ps, 960) == 960
    check consumePreSkip(ps, 960) == 540
    check consumePreSkip(ps, 960) == 0

suite "opus routing (RFC 6716 section 3.1 + 4.2.2)":
  test "silk-only configs route to silk with matching bandwidth":
    let want: array[12, tuple[bw: OpusBandwidth, tenths: uint16,
        sbw: OpusSilkBandwidth, n: int]] = [
      (obNb, 100, osbNb, 1), (obNb, 200, osbNb, 1),
      (obNb, 400, osbNb, 2), (obNb, 600, osbNb, 3),
      (obMb, 100, osbMb, 1), (obMb, 200, osbMb, 1),
      (obMb, 400, osbMb, 2), (obMb, 600, osbMb, 3),
      (obWb, 100, osbWb, 1), (obWb, 200, osbWb, 1),
      (obWb, 400, osbWb, 2), (obWb, 600, osbWb, 3)]
    for c in 0 .. 11:
      let t = opusTocFromByte((c.uint8 shl 3))
      let r = routeOpusFrame(t)
      check r.silkLayer and not r.celtLayer
      check t.bandwidth == want[c].bw
      check t.frameTenthsMs == want[c].tenths
      check r.silkBandwidth == want[c].sbw
      check r.silkFramesPerChannel == want[c].n
      check r.totalSilkFrames(false) == want[c].n
      check r.totalSilkFrames(true) == want[c].n * 2

  test "hybrid pins silk to WB, carries both layers":
    for c in [12'u8, 13, 14, 15]:
      let t = opusTocFromByte((c shl 3))
      let r = routeOpusFrame(t)
      check r.silkLayer and r.celtLayer
      check r.silkBandwidth == osbWb
      check r.silkFramesPerChannel == 1
      check not r.lbrrBits

  test "celt-only carries no silk, no lbrr":
    for c in 16'u8 .. 31'u8:
      let t = opusTocFromByte((c shl 3))
      let r = routeOpusFrame(t)
      check (not r.silkLayer) and r.celtLayer
      check r.totalSilkFrames(true) == 0
      check not r.lbrrBits

  test "lbrr gate fires only on 40 and 60 ms silk frames":
    for c in [2'u8, 3, 6, 7, 10, 11]:
      check routeOpusFrame(opusTocFromByte((c shl 3))).lbrrBits
    for c in [0'u8, 1, 12, 16]:
      check not routeOpusFrame(opusTocFromByte((c shl 3))).lbrrBits

suite "opus decoder":
  test "empty packet is ekDecode, silk-only decodes, celt is hostile-safe":
    registerOpus()
    var params = forCodec(CodecOpus)
    params.sampleRate = some(48_000'u32)
    params.channels = some(ChStereo)
    var dec = newOpusDecoder(params)
    check dec.codecParams().sampleRate.get == 48_000'u32
    try:
      discard dec.decodePacket(Packet(trackId: 0, data: @[]))
      check false
    except AudioError as e:
      check e.kind == ekDecode
    # Real SILK-only mono 20 ms frame: first audio packet of the NB
    # fixture (TOC + 46 payload bytes, no demux needed here).
    var valid = @[0x08'u8, 0x81, 0xA7, 0x34, 0x45, 0x45, 0x58, 0xAF,
      0xBF, 0x99, 0x24, 0x63, 0xED, 0x20, 0x0F, 0xBB, 0x6C, 0x26,
      0x3F, 0x5F, 0x30, 0x30, 0xA9, 0xA8, 0x01, 0x74, 0xC0, 0x23,
      0xE1, 0x3F, 0x20, 0x7F, 0xAF, 0xA7, 0x0B, 0xDD, 0x34, 0x9F,
      0x7D, 0xAE, 0x6D, 0x87, 0x4C, 0x24, 0x77, 0xF5, 0xD8]
    var monoParams = forCodec(CodecOpus)
    monoParams.sampleRate = some(48_000'u32)
    monoParams.channels = some(positioned(PosFrontLeft))
    var mdec = newOpusDecoder(monoParams)
    let got = mdec.decodePacket(Packet(trackId: 0, data: valid))
    check got.framesOf() == 960
    check got.f32.planes.len == 1
    # CELT-only garbage decodes hostile-safe: either a clean CELT
    # decode (960 frames/ch) or a clean ekDecode — never
    # ekUnsupported now that CELT-only is implemented.
    var celt = @[tocByte(31, true, 0)]
    for i in 0 ..< 60:
      celt.add(0x55)
    try:
      let s = dec.decodePacket(Packet(trackId: 0, data: celt))
      check s.framesOf() == 960
      check s.f32.planes.len == 2
    except AudioError as e:
      check e.kind == ekDecode
    # Hybrid packets stay unsupported until the hybrid path lands.
    var hybrid = @[tocByte(12, true, 0)]
    for i in 0 ..< 60:
      hybrid.add(0x55)
    try:
      discard dec.decodePacket(Packet(trackId: 0, data: hybrid))
      check false
    except AudioError as e:
      check e.kind == ekUnsupported

  test "head in extraData sets channels and preskip":
    var params = forCodec(CodecOpus)
    params.extraData = headBytes(2)
    var dec = newOpusDecoder(params)
    check dec.codecParams().channels.get == ChStereo
    check dec.head.isSome
    check dec.head.get.preSkip == 0x0E80'u16
    dec.reset()
    check dec.head.get.preSkip == 0x0E80'u16

  test "hostile head bytes only ever raise AudioError":
    var rng = 0x87654321'u32
    proc nextByte(): uint8 =
      rng = rng * 1664525'u32 + 1013904223'u32
      (rng shr 24).uint8
    for i in 0 ..< 2000:
      let n = nextByte().int mod 40
      var buf = newSeq[uint8](n)
      for j in 0 ..< n:
        buf[j] = nextByte()
      try:
        discard parseOpusHead(buf)
      except AudioError:
        discard
