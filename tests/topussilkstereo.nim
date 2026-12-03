import unittest

import audio/codecs/opus_types
import audio/codecs/opus
import audio/codecs/opus_silk_stereo
import audio/errors

suite "opus silk stereo unmix (RFC 6716 section 4.2.8)":
  test "interpolation lengths pin":
    check interpPhaseSamples(osbNb) == 64
    check interpPhaseSamples(osbMb) == 96
    check interpPhaseSamples(osbWb) == 128

  test "bit-exact pins (cross-checked vs reference crate)":
    # tc=0 of the cross-check: NB, 40 samples, stereo, fresh state.
    # First two left samples pin the history path (mid[-2..-1] = 0).
    var s: uint64 = 0x12345678
    proc nx(): int32 =
      s = s * 6364136223846793005'u64 + 1442695040888963407'u64
      cast[int32](s shr 33)
    var mid = newSeq[float32](40)
    var side = newSeq[float32](40)
    for i in 0 ..< 40:
      mid[i] = (nx() mod 20000).float32 / 32768.0
      side[i] = (nx() mod 20000).float32 / 32768.0
    let w0 = nx() mod 20000
    let w1 = nx() mod 20000
    check w0 == 6840 and w1 == 17323
    var st = StereoUnmixState()
    var left = newSeq[float32](40)
    var right = newSeq[float32](40)
    stereoMsToLr(osbNb, mid, side, true, w0, w1, st, left, right)
    check cast[uint32](left[0]) == 0'u32 # Silence in, silence out.
    check cast[uint32](left[1]) == 1057545215'u32
    check cast[uint32](left[2]) == 1053530802'u32
    check cast[uint32](left[3]) == 1058204221'u32
    check cast[uint32](right[0]) == 0'u32
    # State carried: weights latched, histories advanced.
    check st.prevW0Q13 == w0
    check st.prevW1Q13 == w1
    check st.midHist == [mid[38], mid[39]]
    check st.sideHist == side[39]
    # Second frame on threaded state is deterministic.
    var l2 = newSeq[float32](40)
    var r2 = newSeq[float32](40)
    stereoMsToLr(osbNb, mid, side, true, w0, w1, st, l2, r2)
    check cast[uint32](l2[0]) == 1065353216'u32 # +1.0f (clamped).

  test "uncoded side reads as zero everywhere":
    var st = StereoUnmixState()
    let mid = @[0.5'f32, -0.25, 0.125, -0.0625]
    var side = @[9.0'f32, 9, 9, 9] # Must be ignored.
    var l = newSeq[float32](4)
    var r = newSeq[float32](4)
    stereoMsToLr(osbNb, mid, side, false, 0, 0, st, l, r)
    for i in 0 ..< 4:
      check l[i] == r[i] # (1±0)*mid[i-1], side contributes nothing.
    check st.sideHist == 0

  test "outputs stay in [-1, 1] on hostile inputs":
    var rng = 0x0BADCAFE'u32
    proc nextBits(): uint32 =
      rng = rng * 1664525'u32 + 1013904223'u32
      rng
    for bw in [osbNb, osbMb, osbWb]:
      var st = StereoUnmixState()
      for _ in 0 ..< 60:
        let n = 1 + (nextBits() mod 120).int
        var mid = newSeq[float32](n)
        var side = newSeq[float32](n)
        for i in 0 ..< n:
          mid[i] = cast[float32](nextBits())
          side[i] = cast[float32](nextBits())
        var l = newSeq[float32](n)
        var r = newSeq[float32](n)
        let hasSide = (nextBits() and 1) == 1
        try:
          stereoMsToLr(bw, mid, side, hasSide,
            cast[int32](nextBits()), cast[int32](nextBits()),
            st, l, r)
          for i in 0 ..< n:
            # NaN passes clamp through in both implementations
            # (bit-exact garbage-in); everything else is bounded.
            check l[i] != l[i] or (l[i] >= -1 and l[i] <= 1)
            check r[i] != r[i] or (r[i] >= -1 and r[i] <= 1)
        except AudioError:
          discard

  test "length mismatches reject":
    var st = StereoUnmixState()
    var l = newSeq[float32](4)
    var r = newSeq[float32](4)
    try:
      stereoMsToLr(osbNb, @[0.1'f32, 0.2], @[0.1'f32], true, 0, 0,
        st, l, r)
      check false
    except AudioError as e:
      check e.kind == ekDecode
    try:
      stereoMsToLr(osbNb, @[], @[], true, 0, 0, st, l, r)
      check false
    except AudioError as e:
      check e.kind == ekDecode
    var short = newSeq[float32](2)
    try:
      stereoMsToLr(osbNb, @[0.1'f32, 0.2], @[0.1'f32, 0.2], true, 0,
        0, st, short, r)
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "reset restores post-reset values":
    var st = StereoUnmixState(midHist: [1'f32, 2], sideHist: 3,
      prevW0Q13: 4, prevW1Q13: 5)
    resetStereoUnmix(st)
    check st == StereoUnmixState()
