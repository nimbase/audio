import unittest

import audio/codecs/opus_celt_rate
import audio/errors

suite "opus celt rate allocation search (RFC 6716 4.3.3)":
  test "band geometry pins":
    check bandWidth(0) == 1
    check bandWidth(8) == 2
    check bandWidth(12) == 4
    check bandWidth(15) == 6
    check bandWidth(20) == 22
    check bandEdge(0) == 0
    check bandEdge(1) == 1
    check bandEdge(21) == 100
    check log2Frac(0) == 0
    check log2Frac(1) == 8
    check log2Frac(21) == 36
    for b in [-1, 21, 99]:
      try:
        discard bandWidth(b)
        check false
      except AudioError as e:
        check e.kind == ekDecode
    try:
      discard log2Frac(24)
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "thresholds and tilt pins":
    let (th, ti) = allocThresholds(0, 21, 1, 3, 5)
    check th[0] == 12
    check th[8] == 24
    check th[20] == 264
    # trim == 5, lm == 3: (trim - 5 - lm) = -3, tilt negative.
    check ti[0] < 0
    let (_, ti5) = allocThresholds(0, 21, 1, 3, 8)
    check ti5[0] == 0 # (8 - 5 - 3) = 0.
    # Single-coefficient bands lose an extra c << 3.
    let (_, ti1) = allocThresholds(0, 1, 1, 0, 5)
    check ti1[0] == 0 - 8 # (5-5-0)=0 tilt, minus 8.

  test "coarse bisection is monotone and bounded":
    var offsets: array[21, int32]
    var cap: array[21, int32]
    for b in 0 ..< 21:
      cap[b] = 100000
    let (loBig, _) = coarseAllocBounds(0, 21, 1, 3, 5, offsets,
      cap, high(int32) div 2)
    check loBig == 10 # unbounded budget takes the top column.
    let (loZero, _) = coarseAllocBounds(0, 21, 1, 3, 5, offsets,
      cap, 0)
    check loZero == 0 # starved budget takes the floor column.
    # Monotone in budget.
    var prev = -1'i32
    for total in [0'i32, 100, 1000, 10000, 100000]:
      let (lo, _) = coarseAllocBounds(0, 21, 1, 3, 5, offsets,
        cap, total)
      check lo >= prev
      prev = lo

  test "endpoints respect caps and skip detection":
    var offsets: array[21, int32]
    offsets[5] = 40
    var cap: array[21, int32]
    for b in 0 ..< 21:
      cap[b] = 100000
    let (bits1, bits2, skipStart) = interpEndpoints(0, 21, 1, 3, 5,
      offsets, cap, 3, 4)
    check skipStart == 5
    check bits1[0] >= 0 and bits2[0] >= 0
    let (_, _, skipClean) = interpEndpoints(0, 21, 1, 3, 5,
      default(array[21, int32]), cap, 3, 4)
    check skipClean == 0
    # hi past the last vector clamps to cap.
    let (c1, _, _) = interpEndpoints(0, 1, 1, 3, 5,
      default(array[21, int32]), cap, 10, 11)

    check c1[0] <= cap[0]

  test "hybrid window stays in range":
    var cap: array[21, int32]
    for b in 0 ..< 21:
      cap[b] = 5000
    let (lo, hi) = coarseAllocBounds(17, 21, 2, 3, 5,
      default(array[21, int32]), cap, 20000)
    check lo >= 0 and lo <= 10
    check hi == lo + 1
    let (b1, b2, _) = interpEndpoints(17, 21, 2, 3, 5,
      default(array[21, int32]), cap, lo, hi)
    for b in 17 ..< 21:
      check b1[b] >= 0 and b2[b] >= 0
