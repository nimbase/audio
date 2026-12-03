import unittest

import audio/codecs/opus_celt_alloc
import audio/errors

suite "opus celt static alloc and caps (RFC 6716 4.3.3)":
  test "table 57 invariants pin":
    for b in 0 ..< 21:
      check StaticAlloc[b][0] == 0 # zero floor column.
      for q in 0 ..< 10:
        check StaticAlloc[b][q] <= StaticAlloc[b][q + 1]
    for b in 0 ..< 8:
      check StaticAlloc[b][10] == 200
    check StaticAlloc[20][10] == 104
    check StaticAlloc[0][1] == 90
    check StaticAlloc[7][1] == 40
    check StaticAlloc[13][1] == 0
    check StaticAlloc[19][9] == 45

  test "cell accessor pins and rejects":
    check staticAllocCell(0, 0) == 0
    check staticAllocCell(20, 10) == 104
    for (b, q) in [(-1, 0), (21, 0), (0, -1), (0, 11), (99, 99)]:
      try:
        discard staticAllocCell(b, q)
        check false
      except AudioError as e:
        check e.kind == ekDecode

  test "static bits formula pins":
    # (1 * 8 * 90) << 3 >> 2 = 720 * 8 / 4 = 1440.
    check staticAllocBits(0, 1, 1, 8, 3) == 1440
    check staticAllocBits(0, 0, 1, 8, 3) == 0
    try:
      discard staticAllocBits(0, 1, 0, 8, 3)
      check false
    except AudioError as e:
      check e.kind == ekDecode
    try:
      discard staticAllocBits(0, 1, 1, 8, 4)
      check false
    except AudioError as e:
      check e.kind == ekDecode

  test "caps value pins":
    check CacheCaps50.len == 168
    check cacheCapsValue(0, false, 0) == 224
    check cacheCapsValue(0, true, 8) == 240
    check cacheCapsValue(3, false, 20) == 39
    check cacheCapsValue(3, true, 20) == 40
    # ((193 + 64) * 1 * 8) / 4 = 514.
    check capForBandBits(3, false, 0, 1, 8) == 514
    # ((204 + 64) * 2 * 8) / 4 = 1072.
    check capForBandBits(3, true, 0, 2, 8) == 1072
    for (lm, band) in [(-1, 0), (4, 0), (0, -1), (0, 21)]:
      try:
        discard cacheCapsValue(lm, false, band)
        check false
      except AudioError as e:
        check e.kind == ekDecode
    try:
      discard capForBandBits(3, false, 0, 3, 8)
      check false
    except AudioError as e:
      check e.kind == ekDecode
