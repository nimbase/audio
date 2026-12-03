import std/options
import unittest

import audio/codecs/opus_celt_fine
import audio/errors

proc prios(xs: varargs[int8]): seq[Option[FinalBitPriority]] =
  ## Test helper: -1 → None, 0 → Priority0, 1 → Priority1.
  for x in xs:
    result.add(if x < 0: none(FinalBitPriority)
      elif x == 0: some(fbpPriority0) else: some(fbpPriority1))

suite "opus celt fine energy (RFC 6716 4.3.2.2-3)":
  test "constants and channel costs":
    check FineEnergyMaxBits == 14
    check FineEnergyQ15One == 32768
    check FineEnergyHalfQ15 == 16384
    check FineEnergyHalfQ15 * 2 == FineEnergyQ15One
    check fecMono.costPerBand() == 1
    check fecStereo.costPerBand() == 2
    check fecMono.channelCount() == 1
    check fecStereo.channelCount() == 2

  test "levels and correction goldens":
    check fineEnergyLevels(0) == 1
    check fineEnergyLevels(14) == 16384
    check fineCorrectionQ15(0, 0) == 0
    check fineCorrectionQ15(1, 0) == -8192
    check fineCorrectionQ15(1, 1) == 8192
    check fineCorrectionQ15(2, 0) == -12288
    check fineCorrectionQ15(2, 3) == 12288
    check fineCorrectionRatio(2, 1) == (-1'i32, 8'i32)
    check fineCorrectionQ(2, 3, 15) == 12288
    for (b, f) in [(15'u32, 0'u32), (99, 0), (2, 4), (1, 2)]:
      try:
        discard fineCorrectionQ15(b, f)
        check false
      except AudioError as e:
        check e.kind == ekDecode

  test "offsets pin":
    check fineOffset222(3, 4.0) == (4.5 / 8.0 - 0.5)
    check fineOffset223(3, 1.0) == (0.5 / 16.0)
    check fineOffset223(3, 0.0) == (-0.5 / 16.0)
    check applyFine222(10.0, 1, 0) == 10.0 - 0.25
    check applyFine223(10.0, 1, 1) == 10.0 + 0.125

  test "planner honors priority then band order":
    check planFinalFineBits(prios(0, 1, 0), fecMono, 2) ==
      FinalFineBitPlan(granted: @[true, false, true], bitsUsed: 2,
        bitsUnused: 0)
    check planFinalFineBits(prios(0, 1, 1), fecMono, 3) ==
      FinalFineBitPlan(granted: @[true, true, true], bitsUsed: 3,
        bitsUnused: 0)
    check planFinalFineBits(prios(0, 0, -1, -1, 0), fecMono, 2) ==
      FinalFineBitPlan(granted: @[true, true, false, false, false],
        bitsUsed: 2, bitsUnused: 0)

  test "planner costs, leftovers and exclusions":
    check planFinalFineBits(prios(0, 0), fecStereo, 3) ==
      FinalFineBitPlan(granted: @[true, false], bitsUsed: 2,
        bitsUnused: 1)
    check planFinalFineBits(prios(0, 1), fecMono, 5) ==
      FinalFineBitPlan(granted: @[true, true], bitsUsed: 2,
        bitsUnused: 3)
    check planFinalFineBits(prios(-1, -1, -1), fecMono, 10) ==
      FinalFineBitPlan(granted: @[false, false, false], bitsUsed: 0,
        bitsUnused: 10)
    check planFinalFineBits(prios(0, 0), fecMono, 0).granted ==
      @[false, false]
