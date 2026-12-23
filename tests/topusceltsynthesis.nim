import std/math
import std/options
import std/sequtils
import unittest

import audio/codecs/opus_celt_header
import audio/codecs/opus_celt_synthesis
import audio/codecs/opus_celt_window
import audio/errors

suite "opus celt window (RFC 6716 4.3.7)":
  test "tap matches squared-double-sine formula":
    for len in [2, 16, 120, 240]:
      for n in [0, 1, len div 2 - 1, len div 2, len - 2, len - 1]:
        let t = (n.float64 + 0.5) / len.float64
        let inner = sin(PI / 2.0 * t)
        let want = sin(PI / 2.0 * inner * inner)
        check abs(celtWindowTap(n, len) - want) < 1e-12

  test "monotonic, unit interval, power complementary":
    for len in [2, 16, 120, 240]:
      var prev = -1.0
      for n in 0 ..< len:
        let w = celtWindowTap(n, len)
        check w >= 0.0 and w <= 1.0
        check w >= prev
        check abs(w * w +
          celtWindowTap(len - 1 - n, len) *
          celtWindowTap(len - 1 - n, len) - 1.0) < 1e-12
        prev = w

  test "bad geometry raises AudioError":
    for (n, len) in [(0, 0), (-1, 4), (4, 4), (5, 5)]:
      try:
        discard celtWindowTap(n, len)
        check false
      except AudioError as e:
        check e.kind == ekDecode

suite "opus celt imdct kernel":
  test "rotation recurrence matches direct cosine sum":
    for n in [4, 60, 120]:
      var spec = newSeq[float64](n)
      for k in 0 ..< n:
        spec[k] = ((k * 37 + 11) mod 23).float64 - 11.0
      var got = newSeq[float64](2 * n)
      imdctViaRotation(spec, got)
      let nf = n.float64
      for t in 0 ..< 2 * n:
        var acc = 0.0
        for k in 0 ..< n:
          acc += spec[k] * cos(PI / nf *
            (t.float64 + 0.5 + nf / 2.0) * (k.float64 + 0.5))
        check abs(got[t] - acc) < 1e-7

suite "opus celt synthesis (RFC 6716 4.3.6-4.3.7.2)":
  test "silent frames stay silent":
    var s = newCeltSynthesis(1, 480)
    let freq = newSeq[float64](480)
    var outp = newSeq[int16](480)
    for _ in 0 ..< 3:
      synthesizeCeltFrame(s, freq, 1, none(CeltPostFilter), outp)
      check outp == newSeq[int16](480)

  test "overlap carries energy into the next frame":
    var s = newCeltSynthesis(1, 480)
    var freq = newSeq[float64](480)
    freq[7] = 10000.0
    var outp = newSeq[int16](480)
    synthesizeCeltFrame(s, freq, 1, none(CeltPostFilter), outp)
    check outp.anyIt(it != 0)
    let silent = newSeq[float64](480)
    synthesizeCeltFrame(s, silent, 1, none(CeltPostFilter), outp)
    check outp[0 ..< CeltOverlap48k].anyIt(it != 0)
    check outp[300 ..< 480].allIt(abs(it.int) < 3)

  test "reset clears the tail":
    var s = newCeltSynthesis(1, 480)
    var freq = newSeq[float64](480)
    freq[3] = 20000.0
    var outp = newSeq[int16](480)
    synthesizeCeltFrame(s, freq, 1, none(CeltPostFilter), outp)
    resetCeltSynthesis(s)
    let silent = newSeq[float64](480)
    synthesizeCeltFrame(s, silent, 1, none(CeltPostFilter), outp)
    check outp.allIt(it == 0)

  test "short and long blocks conserve energy order":
    proc energy(blocks: int): float64 =
      var s = newCeltSynthesis(1, 960)
      var freq = newSeq[float64](960)
      for i in 0 ..< 64:
        freq[i] = if i mod 3 == 0: 5000.0 else: -3000.0
      var outp = newSeq[int16](960)
      synthesizeCeltFrame(s, freq, blocks, none(CeltPostFilter), outp)
      result = 0.0
      for v in outp:
        result += v.float64 * v.float64
      let silent = newSeq[float64](960)
      synthesizeCeltFrame(s, silent, blocks, none(CeltPostFilter), outp)
      for v in outp:
        result += v.float64 * v.float64
    let e1 = energy(1)
    let e8 = energy(8)
    check e1 > 0.0 and e8 > 0.0
    let ratio = e1 / e8
    check ratio > 0.2 and ratio < 5.0

  test "post-filter changes output and stays bounded":
    let pf = CeltPostFilter(period: 100, gain: 0.75, tapset: 0)
    var freq = newSeq[float64](480)
    freq[5] = 8000.0
    var base = newCeltSynthesis(1, 480)
    var baseOut = newSeq[int16](480)
    synthesizeCeltFrame(base, freq, 1, none(CeltPostFilter), baseOut)
    var s2 = newCeltSynthesis(1, 480)
    var pfOut = newSeq[int16](480)
    synthesizeCeltFrame(s2, freq, 1, some(pf), pfOut)
    check baseOut != pfOut
    var outp = newSeq[int16](480)
    for _ in 0 ..< 20:
      synthesizeCeltFrame(s2, freq, 1, some(pf), outp)
    check outp.anyIt(it != 0)

  test "geometry change carries overlap without reset":
    var s = newCeltSynthesis(1, 960)
    var freq = newSeq[float64](960)
    freq[7] = 10000.0
    var outp = newSeq[int16](960)
    synthesizeCeltFrame(s, freq, 1, none(CeltPostFilter), outp)
    setCeltGeometry(s, 1, 480)
    let silent = newSeq[float64](480)
    var out2 = newSeq[int16](480)
    synthesizeCeltFrame(s, silent, 1, none(CeltPostFilter), out2)
    check out2[0 ..< CeltOverlap48k].anyIt(it != 0)

  test "bad geometry raises AudioError only":
    var s = newCeltSynthesis(2, 480)
    let freq = newSeq[float64](960)
    var outp = newSeq[int16](960)
    for blocks in [0, 3, 7, -1, 1024]:
      try:
        synthesizeCeltFrame(s, freq, blocks, none(CeltPostFilter), outp)
        check false
      except AudioError:
        discard
    try:
      synthesizeCeltFrame(s, freq[0 ..< 100], 1,
        none(CeltPostFilter), outp)
      check false
    except AudioError:
      discard
    try:
      discard newCeltSynthesis(3, 480)
      check false
    except AudioError:
      discard
    try:
      discard newCeltSynthesis(1, 100)
      check false
    except AudioError:
      discard
    let badPf = CeltPostFilter(period: 3, gain: 0.5, tapset: 0)
    try:
      synthesizeCeltFrame(s, freq, 1, some(badPf), outp)
      check false
    except AudioError:
      discard
