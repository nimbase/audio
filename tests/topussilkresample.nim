import unittest

import audio/codecs/opus_types
import audio/codecs/opus
import audio/codecs/opus_silk_resample
import audio/errors

proc fnv1a64(data: openArray[uint8]): uint64 =
  var h = 0xcbf29ce484222325'u64
  for b in data:
    h = h xor b.uint64
    h = h * 0x100000001b3'u64
  h

proc digestFrame(bw: OpusSilkBandwidth; frameIn: int;
    seed: var uint32): uint64 =
  ## One 20 ms frame through a stateful resampler, FNV over LE bytes.
  var r = newSilkResampler48k(bw)
  var bytes: seq[uint8] = @[]
  for _ in 0 ..< 50:
    var input = newSeq[int16](frameIn)
    for s in input.mitems:
      seed = seed * 1664525'u32 + 1013904223'u32
      s = cast[int16](seed shr 16)
    var output = newSeq[int16](r.outputLen(frameIn))
    processSilkFrame48k(r, input, output.toOpenArray(0, output.len - 1))
    for v in output:
      bytes.add(cast[uint8](v and 0xFF))
      bytes.add(cast[uint8]((v shr 8) and 0xFF))
  fnv1a64(bytes)

suite "opus silk resampler (RFC 6716 section 4.2.9)":
  test "table 54 delays pin":
    check Table54DelayMs == [0.538, 0.692, 0.706]
    check Delay48k == [0, 4, 7]
    check silkInternalRateHz(osbNb) == 8000
    check silkInternalRateHz(osbMb) == 12000
    check silkInternalRateHz(osbWb) == 16000

  test "48 khz rate matrix is bit-exact (FNV pins)":
    var seed = 42'u32
    check digestFrame(osbNb, 160, seed) == 0xac48cb12fd5d0c23'u64
    seed = 42'u32
    check digestFrame(osbMb, 240, seed) == 0x96010d1257cecafa'u64
    seed = 42'u32
    check digestFrame(osbWb, 320, seed) == 0xee1ba45d5ad18ebe'u64

  test "dc passes at unity after the delay":
    var r = newSilkResampler48k(osbWb)
    var output = newSeq[int16](960)
    var input = newSeq[int16](320)
    for i in 0 ..< 320: input[i] = 10000
    processSilkFrame48k(r, input, output.toOpenArray(0, 959))
    # The reference decoder itself emits 10001/10002 here (verified
    # sample-for-sample); unity holds within 2 LSB.
    for v in output[300 .. ^1]:
      check abs(v - 10000) <= 2

  test "length gates reject":
    var r = newSilkResampler48k(osbNb)
    var short = newSeq[int16](79)
    var outs = newSeq[int16](r.outputLen(80))
    try:
      processSilkFrame48k(r, short, outs.toOpenArray(0, outs.len - 1))
      check false
    except AudioError as e:
      check e.kind == ekDecode
    var okIn = newSeq[int16](80)
    var badOuts = newSeq[int16](100)
    try:
      processSilkFrame48k(r, okIn, badOuts.toOpenArray(0, 99))
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "reset restores fresh-state output":
    var r = newSilkResampler48k(osbMb)
    var input = newSeq[int16](240)
    for i in 0 ..< 240: input[i] = (i * 37 mod 2000 - 1000).int16
    var a = newSeq[int16](960)
    processSilkFrame48k(r, input, a.toOpenArray(0, 959))
    resetSilkResampler(r)
    var b = newSeq[int16](960)
    processSilkFrame48k(r, input, b.toOpenArray(0, 959))
    var r2 = newSilkResampler48k(osbMb)
    var c = newSeq[int16](960)
    processSilkFrame48k(r2, input, c.toOpenArray(0, 959))
    check b == c # Reset restores the fresh-state output exactly.
