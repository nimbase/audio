import std/options
import unittest

import audio/audio
import audio/checksum
import audio/codecs
import audio/codecs/opus_types
import audio/codecs/opus
import audio/errors
import audio/formats
import audio/formats/ogg as oggfmt
import audio/io
import audio/packet
import audio/source
import audio/units

const
  FixDir = "tests/fixtures/"

proc readFileBytes(path: string): seq[uint8] =
  let raw = readFile(path)
  result = newSeq[uint8](raw.len)
  for i, c in raw:
    result[i] = cast[uint8](c)

suite "ogg opus demux (RFC 7845 section 5)":
  test "stereo silk stream demuxes with gapless trims":
    let bytes = readFileBytes(FixDir & "fix_opus_silkstereo.ogg")
    let w = openOgg(bytes)
    check w.tracks.len == 1
    check w.tracks[0].codec.codec == CodecOpus
    check w.tracks[0].codec.sampleRate.get == 48_000'u32
    check w.tracks[0].codec.channels.get == ChStereo
    check w.tracks[0].codec.extraData.len == 19
    var n = 0
    var totalDur = 0'u64
    var startTrims = 0'u64
    var firstTrim = 0'u64
    var lastDur = 0'u64
    var lastTrimEnd = 0'u64
    while true:
      let pkt = w.nextPacket()
      if pkt.isNone: break
      if n == 0: firstTrim = pkt.get.trimStart.get
      totalDur += pkt.get.dur.get
      startTrims += pkt.get.trimStart.get
      lastDur = pkt.get.dur.get
      lastTrimEnd = pkt.get.trimEnd.get
      inc n
    check n == 151 # Audio packets only; head + tags skipped.
    check firstTrim == 312 # OpusHead pre-skip.
    # `dur` is the timestamp span (granule-aligned, like Vorbis):
    # durations sum to the granule total; the tail packet carries
    # its end padding in trimEnd.
    check totalDur == w.tracks[0].numFrames.get
    check lastDur == 312 and lastTrimEnd == 648
    check totalDur - startTrims == 144000 # ffmpeg decodes 3.000 s.

  test "nb mono silk stream demuxes":
    let bytes = readFileBytes(FixDir & "fix_opus_silknbmono.ogg")
    let w = openOgg(bytes)
    check w.tracks.len == 1
    check w.tracks[0].codec.codec == CodecOpus
    check w.tracks[0].codec.channels.get == positioned(PosFrontLeft)
    var n = 0
    var totalDur = 0'u64
    var startTrims = 0'u64
    while true:
      let pkt = w.nextPacket()
      if pkt.isNone: break
      # Block spans stay 960 (granule-aligned); the tail packet
      # carries end padding in trimEnd (last dur 312 + 648 trim).
      if n < 150:
        check pkt.get.dur.get == 960
      else:
        check pkt.get.dur.get == 312
        check pkt.get.trimEnd.get == 648
      totalDur += pkt.get.dur.get
      startTrims += pkt.get.trimStart.get
      inc n
    check n == 151
    check totalDur == w.tracks[0].numFrames.get
    check totalDur - startTrims == 144000

  test "mapped demux agrees with the owning demux":
    let m = openOggMapped(FixDir & "fix_opus_silkstereo.ogg")
    var n = 0
    var totalDur = 0'u64
    while true:
      let v = m.nextPacketView()
      if v.isNone: break
      totalDur += v.get.dur.get
      inc n
    m.close()
    let bytes = readFileBytes(FixDir & "fix_opus_silkstereo.ogg")
    let w = openOgg(bytes)
    var m2 = 0
    var totalDur2 = 0'u64
    while true:
      let pkt = w.nextPacket()
      if pkt.isNone: break
      totalDur2 += pkt.get.dur.get
      inc m2
    check n == m2
    check totalDur == totalDur2

  test "bad opus head rejects with ekDecode":
    var bytes = readFileBytes(FixDir & "fix_opus_silkstereo.ogg")
    # Corrupt the OpusHead magic, then repair the page CRC so the
    # demuxer reaches the header parser instead of the CRC gate.
    var at = 0
    while not (bytes[at] == 0x4f'u8 and bytes[at + 1] == 0x70'u8 and
        bytes[at + 2] == 0x75'u8 and bytes[at + 3] == 0x73'u8):
      inc at
    bytes[at] = 0x58
    let nseg = bytes[26].int
    var bodyLen = 0
    for i in 0 ..< nseg:
      bodyLen += bytes[27 + i].int
    let pageEnd = 27 + nseg + bodyLen
    var page = bytes[0 ..< pageEnd]
    page[22] = 0; page[23] = 0; page[24] = 0; page[25] = 0
    let crc = crc32Mpeg2(page)
    bytes[22] = (crc and 0xFF).uint8
    bytes[23] = ((crc shr 8) and 0xFF).uint8
    bytes[24] = ((crc shr 16) and 0xFF).uint8
    bytes[25] = ((crc shr 24) and 0xFF).uint8
    try:
      discard openOgg(bytes)
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "garbage opushead bytes reject":
    try:
      discard opusHeadParams(@[0x4f'u8, 0x70, 0x75, 0x73, 0x58])
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "truncated opus stream fails":
    let good = readFileBytes(FixDir & "fix_opus_silkstereo.ogg")
    try:
      discard openOgg(good[0 ..< 200])
      check false
    except AudioError:
      check true
