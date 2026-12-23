import std/math
import std/options
import unittest

import audio/audio
import audio/codecs
import audio/codecs/aac
import audio/codecs/aac_tables
import audio/codecs/aacenc
import audio/dsp
import audio/errors
import audio/formats
import audio/formats/aac as aacfmt
import audio/formats/mp4 as mp4fmt
import audio/io
import audio/packet
import audio/units

const FixDir = "tests/fixtures/"

proc readFileBytes(path: string): seq[uint8] =
  let raw = readFile(path)
  result = newSeq[uint8](raw.len)
  for i, c in raw:
    result[i] = cast[uint8](c)

proc readRefS16(path: string; nch: int): seq[seq[int16]] =
  let data = readFileBytes(path)
  var at = 0
  while not (data[at] == 0x64'u8 and data[at + 1] == 0x61'u8 and
      data[at + 2] == 0x74'u8 and data[at + 3] == 0x61'u8):
    inc at
  var r = newReader(data.toOpenArray(at + 8, data.len - 1))
  let total = (data.len - at - 8) div (2 * nch)
  result = newSeq[seq[int16]](nch)
  for p in 0 ..< nch:
    result[p] = newSeq[int16](total)
  for i in 0 ..< total:
    for p in 0 ..< nch:
      result[p][i] = r.readI16Le()

proc decodeAllAac(path: string): tuple[got: seq[seq[float32]],
    w: Mp4Reader] =
  let w = openMp4(readFileBytes(path))
  let dec = newAacDecoder(w.tracks[0].codec)
  let nch = w.tracks[0].codec.channels.get.channelCount()
  var got = newSeq[seq[float32]](nch)
  for p in 0 ..< nch:
    got[p] = @[]
  while true:
    let pkt = w.nextPacket()
    if pkt.isNone:
      break
    let s = dec.decodePacket(pkt.get)
    for p in 0 ..< nch:
      for i in 0 ..< s.framesOf():
        got[p].add(s.f32.planes[p][i])
  (got, w)

suite "aac audio specific config":
  test "stereo 44100 lc parses":
    let asc = readAudioSpecificConfig(@[0x12'u8, 0x10, 0x56, 0xe5, 0x00])
    check asc.objectType == AotLc
    check asc.sampleRate == 44_100
    check asc.channels.get.channelCount() == 2
    check asc.samples == 1024
    check not asc.sbrPresent
    check aacProfileOf(asc) == "aac-lc"

  test "mono 22050 lc parses":
    let asc = readAudioSpecificConfig(@[0x13'u8, 0x88, 0x56, 0xe5, 0x00])
    check asc.objectType == AotLc
    check asc.sampleRate == 22_050
    check asc.channels.get == ChMono
    check asc.samples == 1024

  test "explicit sample rate escape parses":
    # AOT LC, escape rate 44100, stereo.
    let bits: seq[uint8] = @[0x17'u8, 0x80, 0x56, 0x22, 0x10]
    let asc = readAudioSpecificConfig(bits)
    check asc.sampleRate == 44_100
    check asc.channels.get.channelCount() == 2

  test "reserved rate and bad channel config fail":
    try:
      discard readAudioSpecificConfig(@[0x12'u8, 0x68])
      check false
    except AudioError as e:
      check e.kind == ekDecode
    try:
      discard readAudioSpecificConfig(@[0x12'u8, 0x1e])
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "sbr signaling is detected":
    # AOT SBR(5), output rate 44100 stereo, core LC 22050.
    let asc = readAudioSpecificConfig(
      @[0x2a'u8, 0x13, 0x88, 0x00])
    check asc.objectType == AotLc
    check asc.sbrPresent
    check asc.sampleRate == 44_100

  test "decoder rejects non-lc complexity":
    var p = forCodec(CodecAac)
    p.extraData = @[0x12'u8, 0x10, 0x56, 0xe5, 0x00]
    # 4 channels via channel config 4.
    p.extraData = @[0x12'u8, 0x20]
    try:
      discard newAacDecoder(p)
      check false
    except AudioError as e:
      check e.kind == ekUnsupported
    # 960-sample frames (short_frame = 1).
    p.extraData = @[0x12'u8, 0x14]
    try:
      discard newAacDecoder(p)
      check false
    except AudioError as e:
      check e.kind == ekUnsupported
    # Missing extra data.
    p.extraData = @[]
    try:
      discard newAacDecoder(p)
      check false
    except AudioError as e:
      check e.kind == ekUnsupported

suite "aac tables and dsp":
  test "subband rows select sample-rate tables":
    check subbandRow(44_100) == 4
    check subbandRow(22_050) == 7
    check subbandRow(8_000) == 11
    check longBands(4).len == 50
    check shortBands(4).len == 15
    check longBands(4)[^1] == 1024
    check shortBands(4)[^1] == 128

  test "sine window matches sin((n+0.5)pi/2N)":
    var w = newSeq[float32](128)
    sineWindow(128, w)
    for n in 0 ..< 128:
      check abs(w[n].float64 - sin((n.float64 + 0.5) * PI / 256.0)) < 1e-7

  test "kbd window is deterministic and bounded":
    var a = newSeq[float32](1024)
    var b = newSeq[float32](1024)
    aacWindow(4.0, 1024, a)
    aacWindow(4.0, 1024, b)
    for n in 0 ..< 1024:
      check a[n] == b[n]
      check a[n] >= 0.0 and a[n] <= 1.0

  test "imdct matches analytical definition":
    # Port of symphonia-core mdct::verify_imdct.
    const N = 32
    var spec = newSeq[float32](N)
    for i in 0 ..< N:
      spec[i] = (i + 1).float32
    var m = newImdct(N, sqrt(2.0 / 64.0))
    var actual = newSeq[float32](2 * N)
    m.imdct(spec, actual)
    let pi2n = PI / (2 * (2 * N)).float64
    for i in 0 ..< 2 * N:
      var acc = 0.0
      for j in 0 ..< N:
        acc += spec[j].float64 *
          cos(pi2n * ((2 * i + 1 + N) * (2 * j + 1)).float64)
      check abs(actual[i].float64 - sqrt(2.0 / 64.0) * acc) < 1e-4

  test "aac imdct scales match analytical":
    for (n, sc) in [(128, 1.0 / 256.0), (1024, 1.0 / 2048.0)]:
      var spec = newSeq[float32](n)
      for i in 0 ..< n:
        spec[i] = ((i * 37 + 11) mod 101).float32 / 50.0 - 1.0
      var m = newImdct(n, sc)
      var actual = newSeq[float32](2 * n)
      m.imdct(spec, actual)
      let pi2n = PI / (4 * n).float64
      for i in [0, 1, n div 2, n, 2 * n - 1]:
        var acc = 0.0
        for j in 0 ..< n:
          acc += spec[j].float64 *
            cos(pi2n * ((2 * i + 1 + n) * (2 * j + 1)).float64)
        check abs(actual[i].float64 - sc * acc) < 1e-3

suite "aac huffman tables":
  test "all spectrum codebooks roundtrip":
    initAacTables()
    for t in 0 ..< 11:
      var cc = newSeq[uint32]()
      var ll = newSeq[uint32]()
      template grab(c, l: untyped) =
        cc.setLen(c.len)
        ll.setLen(l.len)
        for i in 0 ..< c.len:
          cc[i] = c[i]
          ll[i] = l[i].uint32
      case t
      of 0: grab(AacSpectrumCodes1, AacSpectrumLens1)
      of 1: grab(AacSpectrumCodes2, AacSpectrumLens2)
      of 2: grab(AacSpectrumCodes3, AacSpectrumLens3)
      of 3: grab(AacSpectrumCodes4, AacSpectrumLens4)
      of 4: grab(AacSpectrumCodes5, AacSpectrumLens5)
      of 5: grab(AacSpectrumCodes6, AacSpectrumLens6)
      of 6: grab(AacSpectrumCodes7, AacSpectrumLens7)
      of 7: grab(AacSpectrumCodes8, AacSpectrumLens8)
      of 8: grab(AacSpectrumCodes9, AacSpectrumLens9)
      of 9: grab(AacSpectrumCodes10, AacSpectrumLens10)
      else: grab(AacSpectrumCodes11, AacSpectrumLens11)
      var vv = newSeq[uint32](cc.len)
      for i in 0 ..< cc.len:
        vv[i] = i.uint32
      let tb = buildVlcTable(cc, ll, vv, 8, false)
      check tb.maxCodeLen > 0
      for i in 0 ..< cc.len:
        var bits = newSeq[bool]()
        for k in countdown(ll[i].int - 1, 0):
          bits.add(((cc[i] shr k) and 1) == 1)
        while bits.len mod 8 != 0:
          bits.add(false)
        var bytes = newSeq[uint8](bits.len div 8)
        for k in 0 ..< bits.len:
          if bits[k]:
            bytes[k div 8] = bytes[k div 8] or (0x80'u8 shr (k mod 8))
        var bs = newLtrBitReader(bytes)
        let (v, cl) = bs.readLtrVlc(tb)
        check v == i.uint32
        check cl == ll[i].int
    # Scalefactor codebook.
    var cc = newSeq[uint32](AacScfCodes.len)
    var ll = newSeq[uint32](AacScfLens.len)
    var vv = newSeq[uint32](AacScfCodes.len)
    for i in 0 ..< AacScfCodes.len:
      cc[i] = AacScfCodes[i]
      ll[i] = AacScfLens[i].uint32
      vv[i] = i.uint32
    let tb = buildVlcTable(cc, ll, vv, 8, false)
    for i in [0, 60, 120]:
      var bits = newSeq[bool]()
      for k in countdown(AacScfLens[i].int - 1, 0):
        bits.add(((AacScfCodes[i] shr k) and 1) == 1)
      while bits.len mod 8 != 0:
        bits.add(false)
      var bytes = newSeq[uint8](bits.len div 8)
      for k in 0 ..< bits.len:
        if bits[k]:
          bytes[k div 8] = bytes[k div 8] or (0x80'u8 shr (k mod 8))
      var bs = newLtrBitReader(bytes)
      check bs.readLtrVlc(tb).value == i.uint32

suite "mp4 demuxer":
  test "probe accepts ftyp, rejects garbage":
    check probeMp4(readFileBytes(FixDir & "fix_aacstereo.m4a")) == 255
    check probeMp4(readFileBytes(FixDir & "fix_aacmono.m4a")) == 255
    check probeMp4(@[0x52'u8, 0x49, 0x46, 0x46]) == 0
    check probeMp4(@[0x00'u8, 0x01]) == 0

  test "stereo tracks, params and packet timing":
    let w = openMp4(readFileBytes(FixDir & "fix_aacstereo.m4a"))
    check w.trackCount() == 1
    check w.tracks[0].id == 1
    check w.tracks[0].codec.codec == CodecAac
    check w.tracks[0].codec.sampleRate.get == 44_100
    check w.tracks[0].codec.channels.get.channelCount() == 2
    check w.tracks[0].codec.extraData ==
      @[0x12'u8, 0x10, 0x56, 0xe5, 0x00]
    check w.numFrames().get == 45_124
    check w.packets.len == 45
    var total = 0'u64
    var prevEnd = 0'i64
    for p in w.packets:
      check p.pts == prevEnd
      prevEnd = p.pts + p.dur.int64
      total += p.dur
    check total == 45_124
    check w.packets[^1].dur == 68

  test "mono timing without priming trims":
    let w = openMp4(readFileBytes(FixDir & "fix_aacmono.m4a"))
    check w.tracks[0].codec.sampleRate.get == 22_050
    check w.tracks[0].codec.channels.get.channelCount() == 1
    check w.numFrames().get == 12_049
    check w.packets.len == 12
    var total = 0'u64
    for p in w.packets:
      total += p.dur
    check total == 12_049

  test "seek lands on containing packet":
    let w = openMp4(readFileBytes(FixDir & "fix_aacstereo.m4a"))
    let s = w.seek(seekToTimestamp(newTimestamp(20_000), 1))
    check s.actualTs.get <= 20_000
    check w.nextPacket().get.pts.get == s.actualTs.get
    discard w.seek(seekToTime(fromMillis(500)))
    try:
      discard w.seek(seekToTimestamp(newTimestamp(-5), 1))
      check false
    except AudioError as e:
      check e.kind == ekSeek
    try:
      discard w.seek(seekToTimestamp(newTimestamp(99_999_999), 1))
      check false
    except AudioError as e:
      check e.kind == ekSeek
      check e.seekKind == skOutOfRange
    try:
      discard w.seek(seekToTimestamp(newTimestamp(0), 0xdeadbeef'u32))
      check false
    except AudioError as e:
      check e.kind == ekSeek

  test "missing boxes fail":
    try:
      discard openMp4(@[0x52'u8, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00])
      check false
    except AudioError as e:
      check e.kind == ekUnsupported
    let good = readFileBytes(FixDir & "fix_aacmono.m4a")
    try:
      discard openMp4(good[0 ..< 120])
      check false
    except AudioError:
      check true

suite "aac decode fixtures":
  test "stereo aac matches ffmpeg within 2 LSB":
    let (got, w) = decodeAllAac(FixDir & "fix_aacstereo.m4a")
    check got[0].len == 46_080
    check got[1].len == 46_080
    discard w
    let refs = readRefS16(FixDir & "ref_aacstereo_dec.wav", 2)
    # 1024-sample encoder priming precedes the ffmpeg reference.
    var worst = 0.0
    for i in 0 ..< refs[0].len:
      for p in 0 ..< 2:
        worst = max(worst,
          abs(got[p][i + 1024].float64 * 32768.0 - refs[p][i].float64))
    check worst <= 2.0

  test "mono aac matches ffmpeg within 2 LSB":
    let (got, w) = decodeAllAac(FixDir & "fix_aacmono.m4a")
    check got[0].len == 12_288
    discard w
    let refs = readRefS16(FixDir & "ref_aacmono_dec.wav", 1)
    var worst = 0.0
    for i in 0 ..< refs[0].len:
      worst = max(worst,
        abs(got[0][i + 1024].float64 * 32768.0 - refs[0][i].float64))
    check worst <= 2.0

suite "adts framing":
  test "header writer roundtrips, edges reject cleanly":
    for rate in 0'u8 .. 12'u8:
      for ch in [1'u8, 2]:
        for flen in [7, 8, 100, 8191]:
          let h = AdtsHeader(profile: 1, rateIdx: rate, channels: ch,
            frameLen: flen, hasCrc: false, numBlocks: 1)
          let bytes = writeAdtsHeader(h)
          # Pad to the declared length: parse validates full presence.
          var frame = newSeq[uint8](flen)
          for i in 0 ..< 7:
            frame[i] = bytes[i]
          let p = parseAdtsHeader(frame, 0)
          check p.profile == 1
          check p.rateIdx == rate
          check p.channels == ch
          check p.frameLen == flen
          check not p.hasCrc
          check p.numBlocks == 1
          check adtsRate(rate) == Mpeg4SampleRates[rate]
    for bad in [0, 6, 8192]:
      var raised = false
      try:
        discard writeAdtsHeader(AdtsHeader(profile: 1, rateIdx: 4,
          channels: 2, frameLen: bad, hasCrc: false, numBlocks: 1))
      except AudioError:
        raised = true
      check raised
    var raisedRate = false
    try:
      discard adtsRate(13)
    except AudioError:
      raisedRate = true
    check raisedRate

  test "asc synth matches the canonical 44.1k stereo bytes":
    let h = AdtsHeader(profile: 1, rateIdx: 4, channels: 2,
      frameLen: 100, hasCrc: false, numBlocks: 1)
    check adtsAsc(h) == @[0x12'u8, 0x10'u8]
    var raisedProf = false
    try:
      discard adtsAsc(AdtsHeader(profile: 0, rateIdx: 4, channels: 2,
        frameLen: 100, hasCrc: false, numBlocks: 1))
    except AudioError as e:
      check e.kind == ekUnsupported
      raisedProf = true
    check raisedProf

  test "muxed frames demux to identical payloads with 1024 pts":
    var payloads: seq[seq[uint8]] = @[]
    for f in 0 ..< 5:
      var p = newSeq[uint8](50 + f * 37)
      for i in 0 ..< p.len:
        p[i] = ((f * 131 + i * 17) and 0xFF).uint8
      payloads.add(p)
    var stream: seq[uint8] = @[]
    for p in payloads:
      stream.add(encodeAdtsFrame(p, 4, 2))
    check probeAac(stream) == 255
    let w = openAac(stream)
    check w.tracks.len == 1
    check w.tracks[0].codec.codec == CodecAac
    check w.tracks[0].codec.sampleRate.get == 44_100
    check w.tracks[0].codec.channels.get == ChStereo
    # Decoder accepts the synthesized params (proves the ASC bytes).
    let dec = newAacDecoder(w.tracks[0].codec,
      AudioDecoderOptions(gapless: true, verify: false))
    discard dec
    var n = 0
    while true:
      let pkt = w.nextPacket()
      if pkt.isNone:
        break
      check pkt.get.data == payloads[n]
      check pkt.get.pts == newTimestamp(n.int64 * 1024)
      check pkt.get.dur == newDuration(1024)
      inc n
    check n == 5

  test "crc-form frames slice, hostile bytes raise cleanly":
    var payload = newSeq[uint8](64)
    for i in 0 ..< 64:
      payload[i] = i.uint8
    var frame = encodeAdtsFrame(payload, 4, 2)
    # Flip to CRC form: protection_absent = 0, +2 bytes, length + 2.
    frame[1] = frame[1] and 0xFE'u8
    let crcFrame = frame[0 ..< 7] & @[0x12'u8, 0x34'u8] & frame[7 .. ^1]
    let flen = crcFrame.len
    var hdr = crcFrame
    hdr[3] = (hdr[3] and 0xFC'u8) or ((flen shr 11) and 0x03).uint8
    hdr[4] = ((flen shr 3) and 0xFF).uint8
    hdr[5] = (((flen and 0x07) shl 5) or 0x1F).uint8
    let p = parseAdtsHeader(hdr, 0)
    check p.hasCrc
    check p.frameLen == flen
    let w = openAac(hdr)
    let pkt = w.nextPacket()
    check pkt.isSome
    check pkt.get.data == payload
    check w.nextPacket().isNone
    # Garbage never escapes as a non-AudioError.
    for g in [@[], @[0xFF'u8], @[0xFF'u8, 0xF1'u8],
        @[0xFF'u8, 0xF1'u8, 0x50'u8, 0x80'u8]]:
      var raised = false
      try:
        discard openAac(g)
      except AudioError:
        raised = true
      check raised
    # Truncated frame: sync + short payload.
    var raisedTrunc = false
    try:
      discard openAac(encodeAdtsFrame(payload, 4, 2)[0 ..< 20])
    except AudioError:
      raisedTrunc = true
    check raisedTrunc
    # Multi-block frame rejected at open.
    var mb = encodeAdtsFrame(payload, 4, 2)
    mb[6] = mb[6] or 0x01'u8
    var raisedMb = false
    try:
      discard openAac(mb)
    except AudioError as e:
      check e.kind == ekUnsupported
      raisedMb = true
    check raisedMb
    # Mid-stream config change rejected (probe passes on the first
    # two frames; the scan trips on the third).
    var mixed = encodeAdtsFrame(payload, 4, 2) &
      encodeAdtsFrame(payload, 4, 2) & encodeAdtsFrame(payload, 3, 2)
    var raisedCfg = false
    try:
      discard openAac(mixed)
    except AudioError as e:
      check e.kind == ekDecode
      raisedCfg = true
    check raisedCfg

suite "aac encoder signal path":
  proc toneS16(n: int; stereo: bool): AudioSamples =
    let spec = newAudioSpec(44_100,
      if stereo: ChStereo else: positioned(PosFrontCenter))
    result = newAudioSamples(sfS16, spec, n)
    result.s16.renderWith(n, i):
      result.s16.planes[0][i] = (0.4 * 32767.0 *
        sin(2.0 * PI * 440.0 * i.float / 44100.0)).int16
      if stereo:
        result.s16.planes[1][i] = (0.4 * 32767.0 *
          sin(2.0 * PI * 660.0 * i.float / 44100.0)).int16
    result.s16.numFrames = n

  proc toneFreq(ch, i: int; stereo: bool): float64 =
    let f = if stereo and ch == 1: 660.0 else: 440.0
    (0.4 * 32767.0 * sin(2.0 * PI * f * i.float / 44100.0)) / 32768.0

  proc decodeAllAacF32(bytes: seq[uint8]; nch: int): seq[seq[float32]] =
    let w = openAac(bytes)
    let dec = newAacDecoder(w.tracks[0].codec,
      AudioDecoderOptions(gapless: true, verify: false))
    result = newSeq[seq[float32]](nch)
    while true:
      let pkt = w.nextPacket()
      if pkt.isNone:
        break
      let got = dec.decodePacket(pkt.get)
      check got.framesOf() == 1024
      for c in 0 ..< nch:
        for i in 0 ..< 1024:
          result[c].add(got.f32.planes[c][i])

  proc snrAfterPriming(bytes: seq[uint8]; n, nch: int;
      stereo: bool): tuple[snr, maxErr: float64] =
    ## Skips the first (priming) frame, compares the rest with the
    ## input tone. One flush frame trails the content.
    let got = decodeAllAacF32(bytes, nch)
    check got[0].len == n + 1024
    var se = 0.0
    var sig = 0.0
    var maxErr = 0.0
    for c in 0 ..< nch:
      for i in 0 ..< n:
        let a = toneFreq(c, i, stereo)
        let d = got[c][1024 + i].float64 - a
        se += d * d
        sig += a * a
        # The last 16 samples reconstruct through the budget-limited
        # flush frame (rate loop Step D1); gate maxErr on the
        # interior and let whole-signal SNR cover the tail.
        if i < n - 16:
          maxErr = max(maxErr, abs(d))
    (10.0 * log10(sig / max(se, 1e-18)), maxErr)

  test "silence codes to exact zeros, hops plus flush":
    var sil = newAudioSamples(sfS16, newAudioSpec(44_100, ChStereo),
      3 * 1024)
    sil.s16.numFrames = 3 * 1024
    let bytes = encodeAacStream(sil, defaultAacEncoderOptions(44_100, 2))
    check probeAac(bytes) == 255
    let got = decodeAllAacF32(bytes, 2)
    check got[0].len == 4 * 1024
    for c in 0 ..< 2:
      for v in got[c]:
        check v == 0.0

  test "mono tone roundtrip clears snr gate":
    let bytes = encodeAacStream(toneS16(4 * 1024, false),
      defaultAacEncoderOptions(44_100, 1))
    check probeAac(bytes) == 255
    let (snr, maxErr) = snrAfterPriming(bytes, 4 * 1024, 1, false)
    echo "aac mono tone snr=", snr, " maxErr=", maxErr
    check snr > 30.0
    check maxErr < 0.05

  test "stereo tone roundtrip clears snr gate":
    let bytes = encodeAacStream(toneS16(4 * 1024, true),
      defaultAacEncoderOptions(44_100, 2))
    check probeAac(bytes) == 255
    let (snr, maxErr) = snrAfterPriming(bytes, 4 * 1024, 2, true)
    echo "aac stereo tone snr=", snr, " maxErr=", maxErr
    check snr > 30.0
    check maxErr < 0.05

  test "rate loop holds the 128k budget on noise":
    # Deterministic white noise is the worst case for the old
    # fixed-offset path (it emitted ~5x budget). Every ADTS payload
    # must now fit the per-frame budget, and the stream must spend
    # most of it.
    let n = 16 * 1024
    var buf = newAudioSamples(sfS16, newAudioSpec(44_100, ChStereo), n)
    var rng = 0x9E3779B9'u32
    for i in 0 ..< n:
      for c in 0 ..< 2:
        rng = rng * 1664525'u32 + 1013904223'u32
        buf.s16.planes[c][i] = ((rng shr 17).int16)
    buf.s16.numFrames = n
    let bytes = encodeAacStream(buf, defaultAacEncoderOptions(44_100, 2))
    check probeAac(bytes) == 255
    let e = newAacEncoder(defaultAacEncoderOptions(44_100, 2))
    let budget = e.frameBudgetBytes()
    var off = 0
    var frames = 0
    var payload = 0
    while off < bytes.len:
      let h = aacfmt.parseAdtsHeader(bytes, off)
      check h.frameLen - 7 <= budget
      check h.frameLen - 7 >= budget * 3 div 4
      payload += h.frameLen - 7
      off += h.frameLen
      inc frames
    check frames == n div 1024 + 1
    check payload <= frames * budget

  test "rate loop fills a quiet tone budget without blowing up":
    # A pure tone at 128k mono has budget to spare: the offset
    # search refines until the frame is nearly full, and the
    # roundtrip stays well above the SNR gate.
    let bytes = encodeAacStream(toneS16(4 * 1024, false),
      defaultAacEncoderOptions(44_100, 1))
    let (snr, maxErr) = snrAfterPriming(bytes, 4 * 1024, 1, false)
    echo "aac mono tone rate-loop snr=", snr, " maxErr=", maxErr
    check snr > 40.0
    check maxErr < 0.05

  test "correlated stereo takes the M/S path and stays clean":
    # Identical L/R tone: every band decides M/S, the side channel
    # is silent, and the common_window roundtrip must stay gated.
    let n = 4 * 1024
    var buf = newAudioSamples(sfS16, newAudioSpec(44_100, ChStereo), n)
    buf.s16.renderWith(n, i):
      let v = (0.4 * 32767.0 *
        sin(2.0 * PI * 440.0 * i.float / 44100.0)).int16
      buf.s16.planes[0][i] = v
      buf.s16.planes[1][i] = v
    buf.s16.numFrames = n
    let bytes = encodeAacStream(buf, defaultAacEncoderOptions(44_100, 2))
    check probeAac(bytes) == 255
    let got = decodeAllAacF32(bytes, 2)
    for c in 0 ..< 2:
      var se = 0.0
      var sig = 0.0
      var maxErr = 0.0
      for i in 0 ..< n - 16:
        let a = 0.4 * 32767.0 *
          sin(2.0 * PI * 440.0 * i.float / 44100.0) / 32768.0
        let d = got[c][1024 + i].float64 - a
        se += d * d
        sig += a * a
        maxErr = max(maxErr, abs(d))
      echo "aac correlated ch", c, " snr=",
        10.0 * log10(sig / max(se, 1e-18)), " maxErr=", maxErr
      check 10.0 * log10(sig / max(se, 1e-18)) > 35.0
      check maxErr < 0.05
    # Channels must de-matrix back to the identical signal.
    var chanDiff = 0.0
    for i in 1024 ..< 1024 + n - 16:
      chanDiff = max(chanDiff, abs(got[0][i].float64 - got[1][i].float64))
    check chanDiff < 0.01

  test "transient bursts roundtrip through TNS":
    # Quiet tone + a 48-sample full-scale noise burst per hop: the
    # temporal gate opens, TNS activates, and the analysis/synthesis
    # pair must reconstruct (ffmpeg cross-check measured the same
    # 17.06 dB SNR on this fixture class).
    let n = 8 * 1024
    var buf = newAudioSamples(sfS16, newAudioSpec(44_100, ChStereo), n)
    var rng = 0xBEE5'u32
    for i in 0 ..< n:
      var v = 0.02 * 32767.0 * sin(2.0 * PI * 220.0 * i.float / 44100.0)
      let ph = i mod 1024
      if ph >= 300 and ph < 348:
        rng = rng * 1664525'u32 + 1013904223'u32
        v += ((rng shr 17).int16).float64 * 0.9
      buf.s16.planes[0][i] = clamp(v, -32767.0, 32767.0).int16
      buf.s16.planes[1][i] = buf.s16.planes[0][i]
    buf.s16.numFrames = n
    let bytes = encodeAacStream(buf, defaultAacEncoderOptions(44_100, 2))
    check probeAac(bytes) == 255
    let got = decodeAllAacF32(bytes, 2)
    for c in 0 ..< 2:
      var se = 0.0
      var sig = 0.0
      for i in 0 ..< n:
        let a = buf.s16.planes[c][i].float64 / 32768.0
        let d = got[c][1024 + i].float64 - a
        se += d * d
        sig += a * a
      let snr = 10.0 * log10(sig / max(se, 1e-18))
      echo "aac transient ch", c, " snr=", snr
      check snr > 12.0

  test "tail pads to 1024, self-decodes":
    let t = encodeAacStream(toneS16(1500, false),
      defaultAacEncoderOptions(48_000, 1))
    check probeAac(t) == 255
    # 1500 samples = 2 hops + flush frame.
    check decodeAllAacF32(t, 1)[0].len == 3 * 1024

  test "hostile configs raise cleanly, empty stays empty":
    for (rate, ch) in [(44101'u32, 2), (0'u32, 2), (44_100'u32, 3),
        (44_100'u32, 0)]:
      var raised = false
      try:
        discard encodeAacStream(toneS16(1024, true),
          defaultAacEncoderOptions(rate, ch))
      except AudioError:
        raised = true
      check raised
    var ragged = false
    try:
      let e = newAacEncoder(defaultAacEncoderOptions(44_100, 2))
      e.pushSamplesI16(@[1'i16, 2, 3])
    except AudioError as e:
      check e.kind == ekDecode
      ragged = true
    check ragged
    let empty = encodeAacStream(toneS16(0, true),
      defaultAacEncoderOptions(44_100, 2))
    check empty.len == 0
