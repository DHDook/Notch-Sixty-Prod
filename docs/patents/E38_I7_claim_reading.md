# E38 I7 claim reading (G64), 9 Dec 2026

The project's own reading for the Transients & Contrast stage (`core/src/stages_restore.cpp`), not legal advice, no attorney (as accepted
for E35). Owner decision of 9 Dec 2026: a claim reading before graduation of `e38.dynamics-restore`.

## Limits of this reading (read first)

- **Verbatim claim text was not obtained.** The research tools return model summaries of Google Patents pages and refuse long verbatim
  quotes, and a scripted fetch of patents.google.com and freepatentsonline.com is blocked (bot check, HTTP 403; not circumvented).
  The independent claims below are therefore PARAPHRASED from the claims sections as summarised, and the charts rest on that paraphrase.
  A verdict of "does not read on" is only as good as the paraphrase. The exact text is at the USPTO full-text PDFs
  (`https://image-ppubs.uspto.gov/dirsearch-public/print/downloadPdf/8879750`, `.../10484808`, `.../8488811`) and Google Patents.
- Legal status and expiry dates are Google's own assumptions. Maintenance-fee events, terminal disclaimers and USPTO assignment records
  were not retrievable (Justia 403, Espacenet 403, Lens.org and Patentscope not reached).
- Code lines cite `core/src/stages_restore.cpp` at the S15 branch point.

## 1. US 8,879,750 B2 (DTS, "Adaptive dynamic range enhancement of audio recordings")

Family: US 12/901,330 (filed 2010-10-08, priority US 61/250,320 of 2009-10-09 and US 61/381,860), published US20110085677A1, granted
2014-11-04; WO2011044521A1 (marked ceased); EP2486654B1 (granted 2016-09-21, Google lists "not in force" and an expiry of 2030-10-08,
inconsistent, unverified); JP5730881B2, KR101732208B1, CN102668374B, BR112012008257A2, CA2777182C, PL2486654T3, TWI505263B (statuses
not retrieved). No US continuation, divisional or CIP found (not verified against USPTO continuity data). US status "Active" with a
term adjusted to 2032-01-01 per Google. Assignee DTS, Inc. (assignment recorded 2012-07-25).

Independent claims (paraphrased): claim 1 (method) and claim 13 (apparatus; claim 14, labelled a method, appears to depend on 13).

| Element of claim 1 (paraphrase) | Our stage | Code |
|---|---|---|
| Per channel, segment the signal into frames | No frame segmentation. Continuous sample-rate processing in 48 kHz-equivalent control steps (`D = max(1, round(rate/48 kHz))`); not a framed analysis. At best arguable. | `controlStep` L363; `decimationFor` L229 |
| Compute the long-term dynamic behaviour and compare it to a target | The Contrast term compares a 70 ms mean square with a 3 s reference (`dB = 0.5 ratioDb(msS, msR)`). There is a reference level but no target dynamic-range or crest-factor value; the user's Contrast and Range scale a gain, nothing is compared to a target. | L113-L114, `kShortMs` L110, L411 |
| Split into subbands and measure short-term dynamic behaviour per subband | Yes, three LR4 bands (+ an untouched top band); short-term = fast peak envelope vs slow peak envelope per band. | `band_split.hpp`; L400-L411 |
| Detect transients | Yes in effect: `dT = 20 log10(fast/slow)` above a dead zone (an onset detector). | L410 |
| Crest factor (claims 2-3: peak magnitude over average magnitude, or peak gain over time-averaged gain) | **Absent.** Ours is a ratio of two peak envelopes (fast peak over a cascaded slow peak), never peak over average, and no per-frame crest factor exists. | L398-L399 |
| Derive a dynamic gain; **when the transient's crest factor is below the target, raise the gain in the affected subbands** | We raise gain for any onset above the dead zone, with no target crest factor and no "below target" condition. The lift is `min(range, A tP + C tC)`. | L416-L420 |
| (dependent 4, 12) tonality threshold | Absent. | none |
| (dependent 9-11) gain decays exponentially to unity, frequency-dependent | Ours decays by a one-pole fall (20 ms) in dB, the same for all bands (hold lengths differ per band). Generic smoothing; not a crest-factor-driven decay. | L421-L424, `kFallMs` L112 |

Claim 13 (apparatus) mirrors the same compare, determine, increase steps; the same missing element applies.

Reading: **does not read on, provisional on the paraphrase.** The missing element is the crest-factor comparison against a target (and
the "increase only when below the target" condition); our law has no target and no crest factor. Risk that remains: if the verbatim
claim recites "dynamic behaviour" generally (not crest factor) and "target" broadly, our Contrast reference could be argued to be a
long-term comparison. So **unclear until the verbatim claim 1 and 13 are read.**

## 2. US 10,484,808 B2 (Huawei, "Audio signal processing apparatus")

Family: PCT/EP2016/055622 (2016-03-16); US 15/920,006 (filed 2018-03-13), published US20180213342A1, granted 2019-11-19; inventors
Geiger and Grosche; assignment to Huawei recorded 2018-03-25. Google: Active, expiry 2036-03-16 (assumption). EP/CN/JP/KR counterparts
and continuations not identified. Maintenance fees not retrieved.

**Correction of the first search note.** The first search described this patent as a full-band transient modifier with a fast-minus-slow
envelope attack gain. The claims section as read in this round is different: the independent claims are a bandwidth extension of the
**direct component of a direct/diffuse decomposition**. The fast and slow envelope text is description of an embodiment (a transient
modifier), not an independent-claim element.

Independent claims (paraphrased): claim 1 (apparatus): a decomposer splits the input into direct and diffuse components; a modifier
with a bandwidth extender extends the upper cutoff of the direct component (bandpass filters, energy estimators, a harmonics
generator, and a scaler computing a scaling factor from target and actual energies and a leakage factor); a combiner recombines with
the diffuse component. Claim 9 (system): processor plus storage doing the same. Claim 13: claim 1 with the target energy of a band set
from the band below, scaled by a factor less than 1.

| Element | Our stage |
|---|---|
| Direct/diffuse decomposer | Absent. The stage works on the whole signal per band. |
| Bandwidth extender (harmonics generator, target and actual energy scaler, leakage factor) | Absent. The stage generates no harmonics and never extends bandwidth; the top band above 10 kHz is never lifted (L5-L8 comment, `kTopHz` L121). |
| Combiner with the diffuse component | Absent. |

Reading: **does not read on** (three independent-claim elements missing, by a wide margin). Confidence is higher than for the others
because the mismatch is structural; still on a paraphrase.

## 3. US 8,488,811 B2 (Dolby, "Audio-peak limiting in slow and fast stages")

Family: WO2008021110A2; US provisional 60/836,748 (2006-08-09); US application 2007-08-08, published US20090271185A1, granted
2013-07-16; EP2070191B1, JP5038417B2, CN101501988B, ES2399295T3, TW I489774B (statuses not checked). No continuations found. Google:
adjusted expiry 2030-04-24 (assumption).

Independent claims (paraphrased): claim 1 (method), claim 7 (apparatus, means-plus-function) and claim 13 (storage medium), all the
same eight steps: receive input; detect excursions over a threshold; calculate a **first gain** from the excursions, its changes
limited to a first rate; apply it to produce an intermediate signal; pass that through a **delay line**; identify peaks above the
threshold within the delay line; calculate a **second gain** from them with changes limited to a second, higher rate; apply it to
the delayed signal so output peaks do not exceed the threshold.

| Element | Our ceiling | Code |
|---|---|---|
| Receive input; detect excursions over a threshold | Per frame, the largest c with `|r + c d| <= max(C, |r|)` is found (threshold C = -1 dBFS, or the input's own peak). Similar in effect. | L36-L38 comment; `qa[j]` into `ceilingPush` L782 |
| **First gain from the excursions, rate-limited, applied to produce an intermediate signal before the delay** | **No first stage before the delay.** There is one gain, c, applied once after the Lc-frame delay to the difference signal `d`. The "c rises toward A over 5 ms" smoothing (L783-L785) acts on that same gain after the delay, not on a pre-delay intermediate signal. | L783-L785 |
| Delay line | Yes: r and d are delayed by Lc frames. | `dr` rings L795 |
| Identify peaks above threshold within the delay line; **second gain, higher rate limit** | Sliding minimum over Lc+1 frames plus a boxcar mean gives A, with c falling at once and rising over 5 ms. Comparable to the claim's second stage. | `ceilingPush` L512-L531 |
| Output peaks do not exceed the threshold | Yes (max(C, |r|)). | L36-L43 |

Further difference: our gain scales only the added difference `d = y - r`, not the program, so the stage is a lift with a ceiling that
removes its own lift, not a two-stage peak limiter of the program.

Reading: **does not read on, provisional on the paraphrase.** The missing element is the first rate-limited gain applied to the
signal before the delay line. **Unclear** only if the verbatim claim lets the post-delay c smoothing count as the "first stage".

## 4. New hits from the widened search

Queries are in `docs/PROVENANCE.md`. The tool's page reader truncated several claim sections, so most readings below are from
descriptions and abstracts; "claims not read" means unclear until read.

| Number (assignee) | In force per Google | Relevance and reading |
|---|---|---|
| US 8,750,538 B2 (Creative Technology), 2006/2007 filings, 12th-year fee paid 2025-12-10 | yes, 2032 | Per-band energy flux detection boosts a band by a time-varying dynamic EQ when flux exceeds a threshold (claim 1 paraphrased; independent claims 1, 13, 14, 18). Ours has no energy-flux threshold trigger and no dynamic EQ boost; our gain is a continuous envelope-ratio law. **Unclear**: "boost a band when a detected onset exceeds a threshold" is the closest in-force description of per-band transient enhancement; verbatim claims needed. |
| US 10,854,051 B2 (Lofelt, haptics) | yes, 2039 | Fast-minus-slow envelope transient score for haptics; claims not read. Application field is haptic output. **Unclear** until claims read. |
| US 11,011,180 B2 (Guoguang) | yes, 2038 | Transient detection shortens compressor attack and lengthens release (claim 1 paraphrased). Ours is not a compressor and uses no time-constant switching. Does not read on. |
| US 11,252,507 B2 (Yamaha) | yes, 2039 | Threshold-exceedance timer then gain-change speed (claims 1, 7 paraphrased). Ours has no exceedance timer. Does not read on. |
| US 10,636,448 B2 (Apple) | yes, 2038 | Crossfade between two processed look-ahead paths by buffer depth (claims 1, 11, 17 paraphrased). Ours crossfades lifted and unlifted signal by a gain, with a fixed delay. Does not read on. |
| US 8,849,433 B2 (Dolby) | yes, 2028 | Smoothing reset on a sudden drop or silence (claims 1, 7). Ours rests the detectors in silence, as a state reset to a floor, not a time-constant reset in a dynamics processor. Does not read on; low relevance. |
| US 11,373,666 B2 (Fraunhofer) | yes, 2038 | Codec post-processing with transient location. Not our application; claims not read. Does not appear to read on. |
| US 12,482,478 B2 (Huawei) | yes, 2042 | Low-band transient detection then ADSR-style envelope modulation for speaker sound quality; claims not read. **Unclear.** |
| US 12,143,081 B2 (Bang and Olufsen) | yes, 2043 | Reduces temporal peaks using a perceptual model, then amplifies back to a set peak (abstract only). Ours has no peak reduction before amplification. Claims not read; **unclear**. |
| US 11,916,525 B2 (Sennheiser) | yes, 2041 | Loudness control by speed-dependent gain; not upward expansion. Does not appear to read on. |
| WO2025171880 (Fraunhofer, pending) | pending | Transient enhancement with stage width; claims not retrieved. **Unclear** (pending, no grant). |

Lapsed or expired and so not a concern: US 9,673,770 (lapsed 2025-08-05), US 8,275,150 (Google "Expired", dates inconsistent, verify),
US 9,661,438, US 7,532,730, US 7,248,702, US 8,126,578, and the 1970s to 1990s dbx, Bench, Sony and Dolby limiter and expander
patents (US 3,978,423, 4,177,356, 4,377,788, 4,398,158, 4,847,897, 5,579,404, 5,923,767 and others). The classic transient designer
"differential envelope" patent (SPL) was not found: public sources describe "Differential Envelope Technology" as a trademark; no
patent number surfaced. Not found is not the same as none.

## 5. Design-around options (proposals only; nothing built)

Only needed if a verbatim reading shows overlap. Each would change the gain law in `controlStep` (L398-L424) and the S13 lab tests.

- **A (DTS 8,879,750): decouple the lift from any target comparison.** Already true of the code. If the claim reads on a generic
  "long-term vs short-term" comparison, replace the Contrast reference (L_ref, a 3 s mean) with a fixed per-band level reference
  chosen at design time (e.g. the band's own slow envelope at a long constant), so no long-term measurement of the programme's
  dynamics is compared. Audible effect: Contrast would lift sustained passages relative to a longer-than-3 s floor and respond less
  to loudness changes between sections. Tests changing: the contrast step test (S13 Contrast), the rate-invariance test, the
  reference-lab Contrast cases.
- **B (DTS): remove any "increase when below target" behaviour by applying the lift unconditionally scaled by Range.** Not needed:
  there is no such condition now.
- **C (Dolby 8,488,811): leave the ceiling a single post-delay gain.** Already true. If the post-delay 5 ms rise is read as a
  first stage, set the release to 0 (c = A, a boxcar-only gain). Audible effect: possible faint ripple on gain recovery after a
  ceiling event; the boxcar over Lc + 1 frames already smooths. Tests changing: the ceiling and 1 ms RMS tests.
- **D (Creative 8,750,538, if its claims read on per-band onset boosts): replace the energy-onset trigger with a continuous
  envelope-ratio law** (already the case), or add the stereo-linked max detector as a claim-distinguishing element (already
  present, L371-L379). No code change expected.
- **E (broad fallback): ship with the module off by default** (the plan already has it so), which does not avoid infringement but
  limits exposure; an owner or counsel call.

## 6. Conclusion

- 10,484,808 (Huawei): does not read on.
- 8,879,750 (DTS) and 8,488,811 (Dolby): do not read on the paraphrased independent claims (missing crest-factor target comparison,
  and missing pre-delay first gain), but the verbatim text was not read, so both stay **unclear** in the strict sense.
- Several new in-force hits have claims that were not read (Creative 8,750,538, Lofelt 10,854,051, Huawei 12,482,478, B&O 12,143,081,
  Fraunhofer WO2025171880).
- G64 therefore stays an `open-question`: the owner or counsel reads the verbatim independent claims of the patents marked unclear above (US 8,879,750, US 8,488,811, US 8,750,538, US 10,854,051, US 12,482,478, US 12,143,081, WO2025171880)
  (about an hour from the USPTO PDFs) against this chart before `e38.dynamics-restore` graduates.
