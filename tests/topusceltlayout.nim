import unittest

import audio/codecs/opus_celt_layout
import audio/errors

suite "opus celt band layout (RFC 6716 Table 55)":
  test "table shape and edges":
    check CeltNumBands == 21
    check HybridFirstCodedBand == 17
    check CeltMaxBinsPerBand == 176
    check CeltTable55EdgesHz[0] == 0
    check CeltTable55EdgesHz[17] == 8000
    check CeltTable55EdgesHz[21] == 20000
    for b in 0 ..< 21:
      check celtBandStartHz(b) < celtBandStopHz(b)
      check celtBandStartHz(b) == CeltTable55EdgesHz[b]
      check celtBandStopHz(b) == CeltTable55EdgesHz[b + 1]
    check celtBandStopHz(20) == 20000

  test "columns double and spot cells pin":
    check celtBandBins(0, cfs2_5) == 1
    check celtBandBins(8, cfs2_5) == 2
    check celtBandBins(12, cfs10) == 16
    check celtBandBins(15, cfs20) == 48
    check celtBandBins(17, cfs20) == 64
    check celtBandBins(18, cfs20) == 96
    check celtBandBins(19, cfs20) == 144
    check celtBandBins(20, cfs20) == 176
    for b in 0 ..< 21:
      for c in [cfs2_5, cfs5, cfs10]:
        check celtBandBins(b, succ(c)) ==
          2 * celtBandBins(b, c)

  test "coded-bin column sums pin":
    check celtCodedBins(cfs2_5, false) == 100
    check celtCodedBins(cfs5, false) == 200
    check celtCodedBins(cfs10, false) == 400
    check celtCodedBins(cfs20, false) == 800
    check celtCodedBins(cfs2_5, true) == 60
    check celtCodedBins(cfs5, true) == 120
    check celtCodedBins(cfs10, true) == 240
    check celtCodedBins(cfs20, true) == 480

  test "frame-size mapping and sample counts":
    check celtFrameSizeFromTenths(25) == cfs2_5
    check celtFrameSizeFromTenths(50) == cfs5
    check celtFrameSizeFromTenths(100) == cfs10
    check celtFrameSizeFromTenths(200) == cfs20
    check celtFrameTenthsMs(cfs2_5) == 25
    check celtFrameSamples(cfs2_5) == 120
    check celtFrameSamples(cfs5) == 240
    check celtFrameSamples(cfs10) == 480
    check celtFrameSamples(cfs20) == 960
    check celtFirstCodedBand(false) == 0
    check celtFirstCodedBand(true) == 17
    check celtEndCodedBand() == 21
    for t in [400'u16, 600, 0, 300]:
      try:
        discard celtFrameSizeFromTenths(t)
        check false
      except AudioError as e:
        check e.kind == ekDecode

  test "out-of-range bands reject":
    for b in [-1, 21, 99]:
      try:
        discard celtBandBins(b, cfs20)
        check false
      except AudioError as e:
        check e.kind == ekDecode
      try:
        discard celtBandStartHz(b)
        check false
      except AudioError as e:
        check e.kind == ekDecode
      try:
        discard celtBandStopHz(b)
        check false
      except AudioError as e:
        check e.kind == ekDecode
