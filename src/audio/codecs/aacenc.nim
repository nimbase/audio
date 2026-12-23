## AAC-LC encoder (Steps C-D1): long-only content-coding signal path
## with a per-frame rate loop.
##
## Ports the analysis choices of `oxideav-aac` (references/oxideav-aac,
## `encoder.rs`) in reduced form: sine-window forward MDCT over
## `[history | cur]`, the exact inverse §4.6.2 quantizer
## `q = round((|x| / 2^(0.25*(sf-100)))^(3/4))`, the masking-spread
## scalefactor rule (frame-peak anchored, square-root spread, cull
## below audibility), cheapest-covering Table 4.95 books 1-11 with
## greedy same-book section merging, DPCM scalefactors on the Table
## 4.A.1 Huffman book, and §4.6.3.3 escape sequences for book 11.
## Step D1 adds the reference gallop+bisect scalefactor-offset search:
## the least offset in [-32, 192] whose raw block fits the per-frame
## byte budget derived from `bitrateKbps` (hint carried across frames;
## steady signals cost two passes).
##
## Step D2 adds M/S joint coding: a CPE always carries
## `common_window = 1` with one shared `ics_info`; per-band M/S is
## decided by the reference energy rule (`min(e_m, e_s) <= e_lr/8`)
## and signalled via `ms_mask_present` (0 none / 1 per-band mask /
## 2 all). Coding spectra are `(m, s) = ((l+r)/2, (l-r)/2)` on
## flagged bands, the exact inverse of the decoder's de-matrix.
##
## Step D3 adds TNS (§4.6.9): per channel, a time-domain flatness
## gate (16-subblock energy ratio over `[hist | cur]`) opens only
## on transient windows; Levinson-Durbin on the spectral
## autocorrelation decides activation (prediction gain >= 1.4,
## PARCOR trim 0.1, order cap 8). PARCORs are quantised to the
## 4-bit wire grid first, the LPC is re-derived from the wire
## values exactly as the decoder steps it up, and the all-zero
## analysis filter runs before M/S + quantisation, so decoder
## synthesis is the exact inverse.
##
## Deliberately deferred to later steps (see plans/next-steps.md):
## pulse, PNS, intensity, bandwidth cull, block switching
## (long-only always).
## Every frame self-decodes through `decodeRawDataBlock` and is
## `ffmpeg`-clean; digital silence still codes to exact zeros.
##
## Layering: this module assembles raw_data_blocks only; ADTS framing
## lives in `formats/aac.nim` (`encodeAacStream`).

import std/math
import std/options
import std/sequtils

import ./aac
import ./aac_tables
import ./../errors
import ./../io

type
  AacEncoderOptions* = object
    sampleRateHz*: uint32
    channels*: int ## 1 (SCE) or 2 (CPE, independent ICS pair).
    bitrateKbps*: int ## Target CBR bitrate; must be > 0.

  AacEncoder* = ref object
    opts*: AacEncoderOptions
    buf*: seq[int16] ## Buffered interleaved input.
    sfHint*: int ## Previous frame's winning sf offset (rate search).

const
  AacEncFrameLen* = 1024
  AacEncSfBase = 100
  AacEncTargetPeak = 42.0
  AacEncSpread = 0.5
  AacEncMinTarget = 0.7
  AacEncMaxQuant = 8191
  AacEncMaxSf = 255
  AacEncMaxSfDelta = 60
  AacEncMinSfOffset = -32
  AacEncMaxSfOffset = 192
  AacEncAdtsHeaderBytes = 7
  AacEncMinBudgetBytes = 16

proc defaultAacEncoderOptions*(sampleRateHz: uint32; channels: int;
    bitrateKbps = 128): AacEncoderOptions =
  AacEncoderOptions(sampleRateHz: sampleRateHz, channels: channels,
    bitrateKbps: bitrateKbps)

proc newAacEncoder*(opts: AacEncoderOptions): AacEncoder =
  if opts.channels notin [1, 2]:
    raise unsupportedError("aacenc: only mono/stereo supported")
  var rateOk = false
  for r in Mpeg4SampleRates:
    if r == opts.sampleRateHz:
      rateOk = true
      break
  if not rateOk:
    raise unsupportedError("aacenc: sample rate not ADTS-signallable")
  if opts.bitrateKbps <= 0:
    raise unsupportedError("aacenc: bitrate must be positive")
  AacEncoder(opts: opts, buf: @[])

proc pushSamplesI16*(e: AacEncoder; samples: openArray[int16]) =
  ## Appends interleaved input for the next `finishEncoder` run.
  if samples.len mod e.opts.channels != 0:
    raise decodeError("aacenc: ragged input for channel count")
  for s in samples:
    e.buf.add(s)

# ---------------------------------------------------------- quantizer ---

proc encBookLav(cb: int): int =
  case cb
  of 1, 2: 1
  of 3, 4: 2
  of 5, 6: 4
  of 7, 8: 7
  of 9, 10: 12
  else: 16 # book 11 in-band LAV; escapes reach AacEncMaxQuant

proc encBookDim(cb: int): int =
  if cb <= 4: 4 else: 2

proc encBookUnsigned(cb: int): bool =
  cb in [3, 4, 7, 8, 9, 10, 11]

proc encCodeLen(cb, idx: int): int =
  ## Huffman codeword length for a Table 4.95 book + codeword index.
  case cb
  of 1: AacSpectrumLens1[idx].int
  of 2: AacSpectrumLens2[idx].int
  of 3: AacSpectrumLens3[idx].int
  of 4: AacSpectrumLens4[idx].int
  of 5: AacSpectrumLens5[idx].int
  of 6: AacSpectrumLens6[idx].int
  of 7: AacSpectrumLens7[idx].int
  of 8: AacSpectrumLens8[idx].int
  of 9: AacSpectrumLens9[idx].int
  of 10: AacSpectrumLens10[idx].int
  else: AacSpectrumLens11[idx].int

proc encCode(cb, idx: int): uint32 =
  ## Huffman codeword (MSB-first pattern, as the decoder tables hold).
  case cb
  of 1: AacSpectrumCodes1[idx]
  of 2: AacSpectrumCodes2[idx]
  of 3: AacSpectrumCodes3[idx]
  of 4: AacSpectrumCodes4[idx]
  of 5: AacSpectrumCodes5[idx]
  of 6: AacSpectrumCodes6[idx]
  of 7: AacSpectrumCodes7[idx]
  of 8: AacSpectrumCodes8[idx]
  of 9: AacSpectrumCodes9[idx]
  of 10: AacSpectrumCodes10[idx]
  else: AacSpectrumCodes11[idx]

proc encQuantize(x: float64; sf: int): int =
  ## Exact inverse of the §4.6.2 dequantizer (NINT rounding).
  let gain = pow(2.0, 0.25 * (sf - AacEncSfBase).float64)
  let m = min(pow(abs(x) / gain, 0.75), AacEncMaxQuant.float64)
  let q = floor(m + 0.5).int
  if x < 0.0: -q else: q

proc encBandSf(peak, framePeak: float64; sfOffset: int): Option[int] =
  ## Masking-spread scalefactor for one band; none when the band culls
  ## to silence (mirrors `band_scalefactor` in the reference).
  if peak <= 0.0 or framePeak <= 0.0:
    return none(int)
  let target = AacEncTargetPeak * pow(peak / framePeak, AacEncSpread)
  if target < AacEncMinTarget:
    return none(int)
  let sf = round(AacEncSfBase.float64 + 4.0 * log2(peak) -
    (16.0 / 3.0) * log2(target)).int + sfOffset
  some(clamp(sf, 0, AacEncMaxSf))

proc encEscParts(v: int): tuple[prefix, word: int] =
  ## `encode_esc_value`: `prefix = floor(log2(v)) - 4`,
  ## `word = v - 2^(prefix + 4)`. Caller guarantees 16..=8191.
  var log = 0
  var t = v
  while t > 1:
    t = t shr 1
    inc log
  let prefix = log - 4
  (prefix, v - (1 shl (prefix + 4)))

proc encTupleIndex(cb, dim: int; q: openArray[int]): int =
  ## §4.6.3.3 codeword index for an in-band tuple (ESC magnitudes
  ## pre-clamped to ±16, unsigned tuples pre-absed by the caller).
  let lav = encBookLav(cb)
  let modulus =
    if encBookUnsigned(cb): lav + 1
    else: 2 * lav + 1
  let offset =
    if encBookUnsigned(cb): 0
    else: lav
  var acc = 0
  for i in 0 ..< dim:
    acc = acc * modulus + (q[i] + offset)
  acc

proc encTupleBits(cb, dim: int; q: openArray[int]): Option[uint32] =
  ## Exact wire cost of one tuple; none when the book cannot carry it.
  for i in 0 ..< dim:
    let a = abs(q[i])
    if cb == 11:
      if a > AacEncMaxQuant:
        return none(uint32)
    elif a > encBookLav(cb):
      return none(uint32)
  var tv = newSeq[int](dim)
  for i in 0 ..< dim:
    var v = q[i]
    if cb == 11 and abs(v) >= 16:
      v = if v < 0: -16 else: 16
    if encBookUnsigned(cb):
      v = abs(v)
    tv[i] = v
  let idx = encTupleIndex(cb, dim, tv)
  var bits = encCodeLen(cb, idx).uint32
  if encBookUnsigned(cb):
    for i in 0 ..< dim:
      var v = q[i]
      if cb == 11 and abs(v) >= 16:
        v = if v < 0: -16 else: 16
      if v != 0:
        bits += 1
  if cb == 11:
    for i in 0 ..< dim:
      let a = abs(q[i])
      if a >= 16:
        let (prefix, _) = encEscParts(a)
        bits += (2 * prefix + 5).uint32
  some(bits)

proc encBandBits(cb: int; q: openArray[int]): Option[uint32] =
  let dim = encBookDim(cb)
  if q.len mod dim != 0:
    return none(uint32)
  var sum = 0'u32
  var i = 0
  while i < q.len:
    let b = encTupleBits(cb, dim, q.toOpenArray(i, i + dim - 1))
    if b.isNone:
      return none(uint32)
    sum += b.get
    i += dim
  some(sum)

proc emitTuple(w: var BitWriter; cb, dim: int; q: openArray[int]) =
  var tv = newSeq[int](dim)
  for i in 0 ..< dim:
    var v = q[i]
    if cb == 11 and abs(v) >= 16:
      v = if v < 0: -16 else: 16
    if encBookUnsigned(cb):
      v = abs(v)
    tv[i] = v
  let idx = encTupleIndex(cb, dim, tv)
  w.writeBits(encCode(cb, idx), encCodeLen(cb, idx))
  if encBookUnsigned(cb):
    for i in 0 ..< dim:
      var v = q[i]
      if cb == 11 and abs(v) >= 16:
        v = if v < 0: -16 else: 16
      if v != 0:
        w.writeBit(v < 0)
  if cb == 11:
    for i in 0 ..< dim:
      let a = abs(q[i])
      if a >= 16:
        let (prefix, word) = encEscParts(a)
        for _ in 0 ..< prefix:
          w.writeBit(true)
        w.writeBit(false)
        w.writeBits(word.uint32, prefix + 4)

# ------------------------------------------------------------ MDCT ---

proc encForwardMdct*(time: openArray[float64]): seq[float64] =
  ## §4.6.11.3.1 forward (analysis) MDCT: `N` windowed samples in,
  ## `N/2` coefficients out. Direct O(N^2) form (the reference
  ## `forward_mdct_direct` oracle); speed is a later step.
  let n = time.len
  let m = n div 2
  let n0 = (m.float64 + 1.0) / 2.0
  let step = 2.0 * PI / n.float64
  result = newSeq[float64](m)
  for k in 0 ..< m:
    let f = (k.float64 + 0.5) * step
    var acc = 0.0
    for nn in 0 ..< n:
      acc += time[nn] * cos((nn.float64 + n0) * f)
    result[k] = 2.0 * acc

# ------------------------------------------------------ channel body ---

type
  AacTnsWire* = object
    ## One channel's §4.6.9 wire record (long, upward, 4-bit grid).
    present*: bool
    order*: int
    coef*: seq[int] ## Signed wire ints in [-8, 7] (4-bit fields).

# --------------------------------------------------------------- TNS ---

const
  AacTnsMaxOrder = 8
  AacTnsGainMin = 1.4
  AacTnsCoefTrim = 0.1
  AacTnsTemporalRatio = 3.0
  AacTnsTemporalFloor = 128.0 * 90.0 * 90.0

proc tnsTemporalPermit(hist: openArray[float64];
    pcm: seq[float64]; hopStart: int): bool =
  ## §4.6.9.1 temporal gate: the 2048-sample `[hist | cur]` region's
  ## 16 subblock energies must be strongly non-flat (max > 3*mean)
  ## above the silence floor.
  var mean = 0.0
  var hi = 0.0
  for j in 0 ..< 16:
    var e = 0.0
    for m in 0 ..< 128:
      let i = j * 128 + m
      let v =
        if i < 1024: hist[i]
        elif hopStart >= 0 and hopStart + (i - 1024) < pcm.len:
          pcm[hopStart + (i - 1024)]
        else: 0.0
      e += v * v
    mean += e
    hi = max(hi, e)
  mean /= 16.0
  mean > AacTnsTemporalFloor and hi > AacTnsTemporalRatio * mean

proc tnsAutocorr(region: openArray[float64]; maxLag: int): seq[float64] =
  ## `r[lag] = sum_i x[i] * x[i+lag]` for `lag = 0..=maxLag`.
  let n = region.len
  let lags = min(maxLag, n - 1)
  result = newSeq[float64](lags + 1)
  for lag in 0 .. lags:
    var acc = 0.0
    for i in 0 ..< n - lag:
      acc += region[i] * region[i + lag]
    result[lag] = acc

proc tnsLevinson(r: seq[float64];
    maxOrder: int): tuple[k: seq[float64], err: float64] =
  ## Levinson-Durbin: PARCOR reflection coefficients + final
  ## prediction error. Step-up update mirrors the decoder's
  ## §4.6.9.3 procedure so `k` reproduces this exact predictor.
  var err = r[0]
  if err <= 0.0:
    return (k: @[], err: err)
  let order = min(maxOrder, r.len - 1)
  var a = newSeq[float64](order + 1)
  a[0] = 1.0
  var b = newSeq[float64](order + 1)
  var kOut: seq[float64] = @[]
  for m in 1 .. order:
    var acc = r[m]
    for i in 1 ..< m:
      acc += a[i] * r[m - i]
    let k = -acc / err
    if k != k or abs(k) >= 1.0:
      break
    for i in 1 ..< m:
      b[i] = a[i] + k * a[m - i]
    for i in 1 ..< m:
      a[i] = b[i]
    a[m] = k
    kOut.add(k)
    err *= 1.0 - k * k
    if err <= 0.0:
      break
  (k: kOut, err: err)

proc tnsDecide(region: openArray[float64]; maxOrder: int): seq[float64] =
  ## PARCOR decision for one window region; empty when prediction
  ## gain < 1.4 or trimming leaves no taps.
  if region.len < 2 * max(maxOrder, 1):
    return @[]
  let r = tnsAutocorr(region, maxOrder)
  if r[0] <= 0.0:
    return @[]
  let (parcor0, err) = tnsLevinson(r, maxOrder)
  if parcor0.len == 0 or err <= 0.0:
    return @[]
  if r[0] / err < AacTnsGainMin:
    return @[]
  result = parcor0
  while result.len > 0 and abs(result[^1]) < AacTnsCoefTrim:
    result.setLen(result.len - 1)

proc tnsEncodeCoef4(parcor: openArray[float64]): seq[int] =
  ## PARCOR → signed 4-bit wire ints (coef_res grid, §4.6.9.3
  ## inverse of the decoder's dequantiser; NINT rounding, clamped).
  let iqfac = (8.0 - 0.5) / (PI / 2.0)
  let iqfacM = (8.0 + 0.5) / (PI / 2.0)
  result = newSeq[int](parcor.len)
  for i, v in parcor:
    let scale = if v >= 0.0: iqfac else: iqfacM
    let clamped = clamp(round(arcsin(clamp(v, -1.0, 1.0)) * scale), -8.0, 7.0)
    result[i] = clamped.int

proc tnsLpcFromWire(coef: openArray[int]): seq[float64] =
  ## Dequantise wire ints and step up to LPC taps `a[1..order]`
  ## (float64 mirror of the decoder's float32 step-up).
  let iqfac = (8.0 - 0.5) / (PI / 2.0)
  let iqfacM = (8.0 + 0.5) / (PI / 2.0)
  let order = coef.len
  var tmp = newSeq[float64](order)
  for i, cv in coef:
    tmp[i] = if cv >= 0: sin(cv.float64 / iqfac)
             else: sin(cv.float64 / iqfacM)
  result = newSeq[float64](order)
  var b = newSeq[float64](order + 1)
  for m in 1 .. order:
    for i in 1 ..< m:
      b[i] = result[i - 1] + tmp[m - 1] * result[m - i - 1]
    for i in 0 ..< m - 1:
      result[i] = b[i + 1]
    result[m - 1] = tmp[m - 1]

proc tnsAnalyse(spec: var seq[float64]; hist: openArray[float64];
    pcm: seq[float64]; hopStart: int; endBin: int): AacTnsWire =
  ## Decides TNS for one channel spectrum and, on activation,
  ## filters `spec[0..<endBin]` with the all-zero analysis filter
  ## derived from the wire values (exact decoder inverse). Returns
  ## the wire record to emit (absent when the gate stays closed).
  if endBin <= 0 or not tnsTemporalPermit(hist, pcm, hopStart):
    return AacTnsWire()
  let parcor = tnsDecide(spec.toOpenArray(0, endBin - 1), AacTnsMaxOrder)
  if parcor.len == 0:
    return AacTnsWire()
  let wire = tnsEncodeCoef4(parcor)
  if wire.len == 0:
    return AacTnsWire()
  let lpc = tnsLpcFromWire(wire)
  var orig = newSeq[float64](endBin)
  for i in 0 ..< endBin:
    orig[i] = spec[i]
  for i in 0 ..< endBin:
    var acc = orig[i]
    for j in 0 ..< min(lpc.len, i):
      acc += lpc[j] * orig[i - j - 1]
    spec[i] = acc
  AacTnsWire(present: true, order: wire.len, coef: wire)

proc encChannelBody(w: var BitWriter; spec: seq[float64];
    bands: seq[int]; numSwb: int; framePeak: float64; sfOffset: int;
    withIcsInfo: bool; tns: AacTnsWire) =
  ## Quantizes one 1024-line long spectrum and emits an
  ## `individual_channel_stream`: global_gain, inline ics_info when
  ## `withIcsInfo` (SCE / independent CPE; a common_window pair
  ## writes one shared ics_info in the element header instead),
  ## section + scalefactor data, no tools, spectral data.
  let n = spec.len
  var xq = newSeq[int](n)
  var sfbCb = newSeq[int](numSwb) # 0 = ZERO_HCB: silent band
  var sfs = newSeq[int](numSwb)
  var hasSf = newSeq[bool](numSwb)
  var prevSf: Option[int] = none(int)
  for sfb in 0 ..< numSwb:
    let s = bands[sfb]
    let e = min(bands[sfb + 1], n)
    if s >= e:
      continue
    var peak = 0.0
    for k in s ..< e:
      peak = max(peak, abs(spec[k]))
    let sfOpt = encBandSf(peak, framePeak, sfOffset)
    if sfOpt.isNone:
      continue
    var sf = sfOpt.get
    if prevSf.isSome:
      sf = clamp(sf, prevSf.get - AacEncMaxSfDelta,
        prevSf.get + AacEncMaxSfDelta)
      sf = clamp(sf, 0, AacEncMaxSf)
    # Raise sf until the band peak fits the ESC ceiling.
    var qmax = abs(encQuantize(peak, sf))
    while qmax >= AacEncMaxQuant and sf < AacEncMaxSf:
      sf = min(sf + 4, AacEncMaxSf)
      qmax = abs(encQuantize(peak, sf))
    if qmax == 0:
      continue
    var bandMax = 0
    for k in s ..< e:
      let q = encQuantize(spec[k], sf)
      xq[k] = q
      bandMax = max(bandMax, abs(q))
    if bandMax == 0:
      for k in s ..< e:
        xq[k] = 0
      continue
    var bestCb = -1
    var bestBits = high(uint32)
    for cb in 1 .. 11:
      if (e - s) mod encBookDim(cb) != 0:
        continue
      let b = encBandBits(cb, xq.toOpenArray(s, e - 1))
      if b.isSome and b.get < bestBits:
        bestBits = b.get
        bestCb = cb
    if bestCb < 0:
      raise decodeError("aacenc: no codebook covers band")
    sfbCb[sfb] = bestCb
    sfs[sfb] = sf
    hasSf[sfb] = true
    prevSf = some(sf)
  # Greedy sectioning: merge runs of the same book (ZERO runs merge).
  type AacSection = tuple[start, stop, cb: int]
  var sections: seq[AacSection] = @[]
  var b = 0
  while b < numSwb:
    var e = b + 1
    while e < numSwb and sfbCb[e] == sfbCb[b]:
      inc e
    sections.add((b, e, sfbCb[b]))
    b = e
  var globalGain = AacEncSfBase
  for sfb in 0 ..< numSwb:
    if hasSf[sfb]:
      globalGain = sfs[sfb]
      break
  w.writeBits(globalGain.uint32, 8)
  if withIcsInfo:
    w.writeBit(false) # ics reserved
    w.writeBits(0, 2) # ONLY_LONG_SEQUENCE
    w.writeBit(false) # sine window
    w.writeBits(numSwb.uint32, 6) # max_sfb: full long table
    w.writeBit(false) # no predictor data
  for sec in sections: # section_data, long runs (esc 31, 5-bit fields)
    w.writeBits(sec.cb.uint32, 4)
    var len = sec.stop - sec.start
    while len >= 31:
      w.writeBits(31, 5)
      len -= 31
    w.writeBits(len.uint32, 5)
  var prev = globalGain # scale_factor_data: Table 4.A.1 DPCM
  for sfb in 0 ..< numSwb:
    if sfbCb[sfb] == 0:
      continue
    let d = sfs[sfb] - prev
    prev = sfs[sfb]
    let idx = d + 60
    if idx < 0 or idx > 120:
      raise decodeError("aacenc: scalefactor delta out of range")
    w.writeBits(AacScfCodes[idx], AacScfLens[idx].int)
  w.writeBit(false) # no pulse data
  if tns.present:
    # tns_data(): one long window, one upward filter, 4-bit grid.
    w.writeBit(true)
    w.writeBits(1, 2) # n_filt
    w.writeBit(true) # coef_res (4-bit)
    w.writeBits(numSwb.uint32, 6) # length (bands)
    w.writeBits(tns.order.uint32, 5)
    if tns.order > 0:
      w.writeBit(false) # direction: upward
      w.writeBit(false) # coef_compress: off
      for cv in tns.coef:
        w.writeBits((cv and 0xF).uint32, 4)
  else:
    w.writeBit(false) # no TNS data
  w.writeBit(false) # no gain control data
  for sec in sections: # spectral_data
    if sec.cb == 0:
      continue
    let dim = encBookDim(sec.cb)
    let s = bands[sec.start]
    let e = bands[sec.stop]
    var k = s
    while k < e:
      emitTuple(w, sec.cb, dim, xq.toOpenArray(k, k + dim - 1))
      k += dim

# ---------------------------------------------------------- rate loop ---

proc frameBudgetBytes*(e: AacEncoder): int =
  ## Per-frame raw-block payload budget in bytes: `bitrate *
  ## 1024 / sample_rate` bits less the 7-byte ADTS header, floored
  ## at a minimum that always allows a syntactically valid frame.
  let bits = (e.opts.bitrateKbps.int64 * 1000 * AacEncFrameLen) div
    max(e.opts.sampleRateHz.int64, 1)
  let bytes = (bits div 8).int
  max(bytes - AacEncAdtsHeaderBytes, AacEncMinBudgetBytes)

proc msDecide(lSpec, rSpec: seq[float64]; bands: seq[int];
    numSwb: int): seq[bool] =
  ## Per-band M/S decision (reference rule): use M/S when the band
  ## has energy and the smaller of mid/side energy is at most 1/8 of
  ## the L/R energy — the discarded component is then nearly free.
  result = newSeq[bool](numSwb)
  for sfb in 0 ..< numSwb:
    var eLr = 0.0
    var eM = 0.0
    var eS = 0.0
    for k in bands[sfb] ..< min(bands[sfb + 1], lSpec.len):
      let l = lSpec[k]
      let r = rSpec[k]
      eLr += l * l + r * r
      let m = 0.5 * (l + r)
      let s = 0.5 * (l - r)
      eM += m * m
      eS += s * s
    result[sfb] = eLr > 0.0 and min(eM, eS) <= eLr / 8.0

proc applyMs(lSpec, rSpec: seq[float64]; msUsed: seq[bool];
    bands: seq[int]): tuple[mid, side: seq[float64]] =
  ## Forward M/S matrix on flagged bands: `(m, s) = ((l+r)/2,
  ## (l-r)/2)` (exact inverse of the decoder's `l = m+s` /
  ## `r = m-s`); identity elsewhere. Inputs are not mutated (the
  ## rate search re-assembles from the same spectra).
  result.mid = lSpec
  result.side = rSpec
  for sfb, used in msUsed:
    if not used:
      continue
    for k in bands[sfb] ..< min(bands[sfb + 1], lSpec.len):
      let l = lSpec[k]
      let r = rSpec[k]
      result.mid[k] = 0.5 * (l + r)
      result.side[k] = 0.5 * (l - r)

proc assembleRawBlock(e: AacEncoder; specs: seq[seq[float64]];
    peak: float64; offset: int; bands: seq[int];
    numSwb: int; tns: seq[AacTnsWire]): seq[uint8] =
  ## One raw_data_block at the given scalefactor offset (element id,
  ## channel body(ies), ID_END, byte pad).
  var w = newBitWriter()
  if e.opts.channels == 1:
    w.writeBits(0, 3) # ID_SCE
    w.writeBits(0, 4) # instance tag
    encChannelBody(w, specs[0], bands, numSwb, peak, offset, true, tns[0])
  else:
    w.writeBits(1, 3) # ID_CPE
    w.writeBits(0, 4) # instance tag
    let msUsed = msDecide(specs[0], specs[1], bands, numSwb)
    let (codeL, codeR) = applyMs(specs[0], specs[1], msUsed, bands)
    # common_window = 1: one shared ics_info, then ms_mask_present
    # (0 none / 2 all / 1 + one bit per (group, sfb), group-major;
    # long sequences have the single group 0).
    w.writeBit(true)
    w.writeBit(false) # shared ics reserved
    w.writeBits(0, 2) # ONLY_LONG_SEQUENCE
    w.writeBit(false) # sine window
    w.writeBits(numSwb.uint32, 6) # max_sfb: full long table
    w.writeBit(false) # no predictor data
    let anyMs = msUsed.anyIt(it)
    let allMs = numSwb > 0 and msUsed.allIt(it)
    if allMs:
      w.writeBits(2, 2)
    elif anyMs:
      w.writeBits(1, 2)
      for used in msUsed:
        w.writeBit(used)
    else:
      w.writeBits(0, 2)
    encChannelBody(w, codeL, bands, numSwb, peak, offset, false, tns[0])
    encChannelBody(w, codeR, bands, numSwb, peak, offset, false, tns[1])
  w.writeBits(7, 3) # ID_END
  w.flush() # zero-pads to the byte
  w.toBytes()

proc searchOffset(e: AacEncoder; specs: seq[seq[float64]];
    peak: float64; budget: int; bands: seq[int];
    numSwb: int; tns: seq[AacTnsWire]): tuple[offset: int, blk: seq[uint8]] =
  ## Least scalefactor offset whose block fits `budget`, found from
  ## the previous frame's hint by galloping in doubling steps until
  ## bracketed, then bisecting (mirrors the reference `search_offset`;
  ## bits fall monotonically as the offset rises).
  template assemble(off: int): (bool, seq[uint8]) =
    let blk = e.assembleRawBlock(specs, peak, off, bands, numSwb, tns)
    (blk.len <= budget, blk)
  let start = clamp(e.sfHint, AacEncMinSfOffset, AacEncMaxSfOffset)
  var fitOff = 0
  var fitBlk: seq[uint8] = @[]
  var hasFit = false
  var failOff = 0
  var failBlk: seq[uint8] = @[]
  var hasFail = false
  let (fits0, blk0) = assemble(start)
  if fits0:
    fitOff = start; fitBlk = blk0; hasFit = true
  else:
    failOff = start; failBlk = blk0; hasFail = true
  var step = 1
  if fits0:
    while true:
      if fitOff <= AacEncMinSfOffset:
        break
      let probe = max(fitOff - step, AacEncMinSfOffset)
      let (ok, blk) = assemble(probe)
      if ok:
        fitOff = probe; fitBlk = blk
        step *= 2
      else:
        failOff = probe; failBlk = blk; hasFail = true
        break
  else:
    while true:
      if failOff >= AacEncMaxSfOffset:
        break
      let probe = min(failOff + step, AacEncMaxSfOffset)
      let (ok, blk) = assemble(probe)
      if ok:
        fitOff = probe; fitBlk = blk; hasFit = true
        break
      else:
        failOff = probe; failBlk = blk
        step *= 2
  while hasFit and hasFail and fitOff - failOff > 1:
    let mid = failOff + (fitOff - failOff) div 2
    let (ok, blk) = assemble(mid)
    if ok:
      fitOff = mid; fitBlk = blk
    else:
      failOff = mid; failBlk = blk
  if hasFit:
    (offset: fitOff, blk: fitBlk)
  else:
    (offset: failOff, blk: failBlk)

# -------------------------------------------------------------- driver ---

proc finishEncoder*(e: AacEncoder): seq[seq[uint8]] =
  ## Runs the buffered input through the analysis overlap (zero-primed
  ## history plus a zero-flush tail hop) and emits one raw_data_block
  ## per hop plus the flush frame. Empty input yields no blocks.
  let ch = e.opts.channels
  let frameSamples = AacEncFrameLen * ch
  if e.buf.len == 0:
    return @[]
  var nHops = e.buf.len div frameSamples
  if e.buf.len mod frameSamples != 0:
    inc nHops
  var pcm = newSeq[seq[float64]](ch)
  for c in 0 ..< ch:
    pcm[c] = newSeq[float64](nHops * AacEncFrameLen)
  for i in 0 ..< nHops * AacEncFrameLen:
    for c in 0 ..< ch:
      let si = i * ch + c
      pcm[c][i] =
        if si < e.buf.len: e.buf[si].float64
        else: 0.0
  let bands = longBands(subbandRow(e.opts.sampleRateHz))
  let numSwb = bands.len - 1
  if numSwb <= 0 or numSwb > 64:
    raise unsupportedError("aacenc: no scalefactor band table for rate")
  var rateIdx = -1
  for i, r in Mpeg4SampleRates:
    if r == e.opts.sampleRateHz:
      rateIdx = i
      break
  if rateIdx < 0 or rateIdx >= TnsMaxLongBands.len:
    raise unsupportedError("aacenc: sample rate not ADTS-signallable")
  let tnsEndBin = bands[min(numSwb, TnsMaxLongBands[rateIdx])]
  var win: array[2048, float64]
  for i in 0 ..< 2048:
    win[i] = sin(PI * (i.float64 + 0.5) / 2048.0)
  var hist = newSeq[seq[float64]](ch)
  for c in 0 ..< ch:
    hist[c] = newSeq[float64](AacEncFrameLen)
  result = @[]
  for h in 0 .. nHops:
    var specs = newSeq[seq[float64]](ch)
    for c in 0 ..< ch:
      var t = newSeq[float64](2048)
      for i in 0 ..< 1024:
        t[i] = hist[c][i] * win[i]
      for i in 0 ..< 1024:
        let v =
          if h < nHops: pcm[c][h * 1024 + i]
          else: 0.0
        t[1024 + i] = v * win[1024 + i]
      specs[c] = encForwardMdct(t)
    # TNS analysis per channel (before M/S + quantisation inside
    # the rate search), gated on the temporal envelope.
    var tnsRecords = newSeq[AacTnsWire](ch)
    for c in 0 ..< ch:
      tnsRecords[c] = tnsAnalyse(specs[c], hist[c], pcm[c], h * 1024,
        tnsEndBin)
    var peak = 0.0 # pair peak anchors both channels' spread
    for c in 0 ..< ch:
      for v in specs[c]:
        peak = max(peak, abs(v))
    let (offset, blk) = e.searchOffset(specs, peak,
      e.frameBudgetBytes(), bands, numSwb, tnsRecords)
    e.sfHint = offset
    result.add(blk)
    if h < nHops:
      for c in 0 ..< ch:
        for i in 0 ..< 1024:
          hist[c][i] = pcm[c][h * 1024 + i]
