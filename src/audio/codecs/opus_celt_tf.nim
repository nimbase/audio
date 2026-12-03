## Opus CELT time-frequency resolution — RFC 6716 §4.3.1 + §4.3.4.5.
##
## Per coded band a `tf_change` flag rides the range coder (first
## band absolute, later bands as difference bits with
## transient-dependent logp), then a gated `tf_select` flag (1/2 PDF,
## read only when it can change the result), and each band resolves
## to a Table 60–63 adjustment cell by (`transient`, `tf_select`,
## `tf_change`) and frame size. Only `AudioError` escapes.

import ./opus_celt_layout
import ./opus_range
import ./../errors

type
  TfAdjustment* = int8

const
  TfAdjNontransientSelect0*: array[4, array[2, TfAdjustment]] = [
    [0'i8, -1], [0, -1], [0, -2], [0, -2]]
    ## Table 60.
  TfAdjNontransientSelect1*: array[4, array[2, TfAdjustment]] = [
    [0'i8, -1], [0, -2], [0, -3], [0, -3]]
    ## Table 61.
  TfAdjTransientSelect0*: array[4, array[2, TfAdjustment]] = [
    [0'i8, -1], [1, 0], [2, 0], [3, 0]]
    ## Table 62.
  TfAdjTransientSelect1*: array[4, array[2, TfAdjustment]] = [
    [0'i8, -1], [1, -1], [2, -1], [3, -1]]
    ## Table 63.

  TfLogpFirstTransient* = 2'u32   ## p(1) = 1/4.
  TfLogpFirstSteady* = 4'u32      ## p(1) = 1/16.
  TfLogpDiffTransient* = 4'u32    ## p(1) = 1/16.
  TfLogpDiffSteady* = 5'u32       ## p(1) = 1/32.
  TfLogpSelect* = 1'u32           ## p(1) = 1/2.

type
  TfDecode* = object
    ## Decoded TF resolution for one frame's coded bands.
    change*: seq[bool]
    select*: bool
    adjustments*: seq[TfAdjustment]

proc tfAdjustment*(size: CeltFrameSize; transient, select,
    change: bool): TfAdjustment =
  ## Table 60–63 cell for the flag triple at this frame size.
  let col = size.ord
  let c = if change: 1 else: 0
  if transient:
    if select: TfAdjTransientSelect1[col][c]
    else: TfAdjTransientSelect0[col][c]
  else:
    if select: TfAdjNontransientSelect1[col][c]
    else: TfAdjNontransientSelect0[col][c]

proc tfSelectCanAffect*(size: CeltFrameSize; transient: bool;
    change: openArray[bool]): bool =
  ## True when select-0 vs select-1 disagree on a selected choice.
  let col = size.ord
  let (a, b) =
    if transient: (TfAdjTransientSelect0[col], TfAdjTransientSelect1[col])
    else: (TfAdjNontransientSelect0[col], TfAdjNontransientSelect1[col])
  for c in change:
    let i = if c: 1 else: 0
    if a[i] != b[i]:
      return true
  false

proc decodeTf*(d: var OpusRangeDecoder; size: CeltFrameSize;
    transient: bool; first, last: int): TfDecode =
  ## Decodes `tf_change` + gated `tf_select` + adjustments over
  ## coded bands `first..<last`.
  let s0 = max(first, 0)
  let s1 = min(last, CeltNumBands)
  if s0 > s1:
    raise decodeError("opus: CELT TF band range inverted")
  var change: seq[bool] = @[]
  var prev = false
  for i in s0 ..< s1:
    let choice =
      if i == s0:
        let logp =
          if transient: TfLogpFirstTransient else: TfLogpFirstSteady
        d.decBitLogp(logp) == 1
      else:
        let logp =
          if transient: TfLogpDiffTransient else: TfLogpDiffSteady
        prev xor (d.decBitLogp(logp) == 1)
    change.add(choice)
    prev = choice
  let select =
    if tfSelectCanAffect(size, transient, change):
      d.decBitLogp(TfLogpSelect) == 1
    else: false
  var adj: seq[TfAdjustment] = @[]
  for c in change:
    adj.add(tfAdjustment(size, transient, select, c))
  if d.hasError():
    raise decodeError("opus: corrupt CELT TF flags")
  TfDecode(change: change, select: select, adjustments: adj)
