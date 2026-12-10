# E38 I7b patent search (S16), 9 Dec 2026

Engineering notes, not legal advice. No attorney (as accepted for E35). This is the project's own freedom-to-operate reading for the
I7b Transients & Contrast engine (`docs/epics/E38.md`, I7b design note points 1 to 5), made before any I7b code is built (S17 onward).
It follows the earlier reading in `docs/patents/E38_I7_claim_reading.md`, which covered the gain engine.

## Limits (read first)

- One database: Google Patents, read in a browser on 9 Dec 2026 (results and claim text; priority, status and expiry as Google shows
  them). Espacenet, Lens and USPTO assignment and continuity data were not used. Legal status is Google's, not checked against
  USPTO maintenance records, so every "in force" is an assumption. The search is not exhaustive.
- Verbatim independent claims were read for the seven patents of the earlier reading (the claim text is in section 3). Claims of the
  new close hits (section 2) were read from Google Patents; dependent claims were not charted.
- The all-elements rule is used: a claim reads on only if the design meets every element. A missing element is a reason to proceed,
  not a guarantee. A court may read an element more broadly than an engineer does (see the residual notes).

## 1. The design under test (I7b points 1 to 5)

1. Split by a two-stage harmonic/percussive/residual (HPR) cascade of STFT soft masks: causal median filtering of |X| across time
   and frequency (Fitzgerald 2010; Driedger, Mueller and Disch 2014). Masks sum to the input; the original phase is kept.
2. Output law: input plus (Contrast gain minus 1) times the harmonic part plus the percussive part times a fixed per-frequency gain.
3. Attacks: a static per-bin gain on the percussive part, set only by the user's settings. No transient detection, no envelope.
4. Contrast: upward expansion of the harmonic part only, from a BS.1770-4 K-weighted 400 ms loudness against a gated long-term
   loudness of the same part, as a continuous curve with a 2 dB soft knee, smoothed in dB.
5. One single-gain safety ceiling after the delay, with 5 ms look-ahead and 50 ms release.

## 2. Queries and hits (US, priority 2005 or later unless stated)

Queries run: (1) HPSS with transient, punch or attack and enhance, boost or remix; (2) percussive component, harmonic component, gain
or emphasis, median filter; (3) transient component, stationary, tonal or sustained, separate, remix or recombine, punch; (4) transient
shaping with spectrogram, STFT or time-frequency mask; (5) upward expansion with harmonic or tonal, loudness, dynamic range, separation;
(6) harmonic percussive residual, no date limit; (7) percussive or drum enhancement with source separation; (8) assignee iZotope,
percussive harmonic separation (0 hits); (9) assignee Sony, percussive harmonic separation with gain, level or dynamic; (10) assignee
Native Instruments, transient sustain separation gain; (11) harmonic or tonal component with expander, compressor or DRC and a
percussive or transient component; (12) percussive or harmonic mask with gain and loudspeaker or playback; (13) harmonic percussive
with dynamic range. Most results were outside the field (haptics, medical, imaging, music generation).

| Hit | Assignee, priority, status | Element our design lacks | Verdict |
|---|---|---|---|
| US 10,373,623 B2 | Fraunhofer (Dittmar), 2015-02-26, active | Independent claims 1, 18, 22 compute phase values for STFT values from a target time-domain envelope. Ours keeps the original phase; masks scale magnitudes only. | Does not read on |
| US 11,373,666 B2 | Fraunhofer (Disch), 2017-03-31, active | Claim 1 needs a transient location estimator, a manipulator that amplifies the attack at that location, and a pre-echo threshold estimator with a weighting curve rising to the transient. Ours estimates no transient location (a per-bin soft percussive mask and a fixed gain) and has no pre-echo threshold or weighting curve. Closest hit. | Does not read on; watch |
| US 2019/0012999 A1 | Fraunhofer, 2016-03-18 (HPR by structure tensor) | Classifies each time-frequency bin by a determined change of frequency (structure tensor). Ours classifies by causal medians of the magnitude. | Does not read on |
| US 9,230,557 B2 | Fraunhofer, 2009-01-30, expires about 2032-04-07 | A transient replacer swaps a transient time portion for an energy-adapted replacement, processes the transient-reduced signal and re-inserts the transient. Ours never replaces a time portion; the soft masks sum to the input. | Does not read on; watch (same family idea) |
| US 9,230,558 B2, US 9,236,062 B2 | Fraunhofer, 2008-03-10 | Transient handling inside time stretching (insert a time portion, cross-correlate). Ours does no time stretching. | Does not read on |
| US 12,531,042 B2 | Algoriddim, 2020-03-06, to about 2041 | Neural-network timbre separation into three or more tracks, then recombination. Ours has no neural network. | Does not read on |
| US 11,064,293 B2 | Cirrus Logic, 2017-06-06 | Per-type digital gains, then analogue gain circuitry after the DAC. Ours has no analogue gain stage. | Does not read on |
| US 10,657,973 B2, US 12,170,090 B2 | Sony | NMF with ISTFT clustering; separation that drives spatial audio objects. Neither is in our design. | Does not read on |

Conclusion of the search: no granted claim found whose every element the I7b design meets.

## 3. Re-chart of the seven earlier hits against the I7b design

Verbatim independent claims were read in the browser on 9 Dec 2026 (the earlier reading had paraphrases only). Dates are Google's
adjusted expiries.

| Patent | Claim elements (short) | Present in I7b? | Verdict |
|---|---|---|---|
| US 12,482,478 B2 Huawei, to 2042-12-12 (claims 1, 13, 20) | Frequency division at a preset frequency into low and high input signals; **transient detection on the low band to decide whether it is a transient signal**; **in response, envelope modulation of the low band** (higher start voltage and louder); output from the modulated low band plus the high band | Absent: there is no per-band transient determination and no response step. The gain engine had both (the <120 Hz band detector and its 3 dB dead zone), which is why it was replaced. Attacks is a fixed per-frequency gain from the settings, applied to the percussive mask part, with no envelope modulation. | Does not read on |
| US 8,750,538 B2 Creative, to 2032-02-13 (claims 1, 13, 14, 18) | Monitor the energy variation in a band; a dynamic time-varying EQ; **boost when a flux value from the energy variation exceeds a predetermined threshold** (claims 1, 14, 18); shelving-filter coefficients mapped from the variation (claim 13) | Absent: Attacks has no flux measure and no threshold; Contrast is a continuous curve, not a boost that starts when a measure crosses a threshold; there is no EQ or shelving filter, only gains on separated parts. | Does not read on (residual note A) |
| US 8,488,811 B2 Dolby, to 2030-04-24 (claims 1, 7, 13) | Rate-limited first gain from excursions, applied before a delay line; peaks found in the delay line drive a second, faster gain | Absent: the ceiling has one gain after the delay (point 5). | Does not read on |
| US 8,879,750 B2 DTS, to about 2032 (fee status unconfirmed, may have expired 2026-11-04) (claims 1, 13) | Frames; long-term behaviour against a target; subbands; short-term behaviour; transient in the frame; **crest factor compared to a target, and gain raised in subbands with transients when it is below target** | Absent: no crest-factor target comparison and no transient-conditioned gain increase. | Does not read on |
| US 10,854,051 B2 Lofelt, to 2039-07-04 (claims 1, 9, 17) | Haptic output; fast and slow envelope followers, a transient score and binary, adjusting haptic processing | Absent: not a haptic path, and no envelope-follower transient score. | Does not read on |
| US 12,143,081 B2 Bang and Olufsen, to 2043-06-01 (claims 1, 18, 19) | Reduce a temporal peak by a perceptual-difference model, then amplify so the peak reaches a set value, for a louder perceived signal | Absent: no peak reduction by a perceptual model followed by make-up gain; the ceiling only removes added gain. | Does not read on |
| WO 2025/171880 A1 Fraunhofer (claims 1, 46) | Transient enhancement **and** stage-width enhancement **and** ambience enhancement, in one processor | Absent in I7b: transient emphasis only, no width or decorrelated ambience. A PCT publication with no US national entry listed (30-month date about 2026-08-15 from the 2024-02-15 priority); KR1020267030363A pending. Not enforceable in the US as a publication. | Does not read on; watch (section 4) |

Residual notes (what a broader reading could argue):

- A. Creative claims 1, 14 and 18. Contrast compares a 400 ms loudness with a gated 10 s loudness, which could be called a variation of
  energy against preceding frames, and the soft knee is centred at 0 dB, which could be called a threshold. The design answer is that
  the claim needs the boost to occur when the flux exceeds a threshold, in a dynamic EQ; ours is a continuous gain law on the harmonic part
  with no trigger. If the owner wants more margin, the knee could be widened or the law could be made a pure power law (no knee at the
  reference); none is needed on this reading.
- B. Huawei. The percussive soft mask is a per-bin soft classification, but nothing decides "this signal is a transient" and nothing
  acts differently in response; the Attacks gain is the same whatever the signal.
- C. The earlier readings stand otherwise; US 10,484,808 (Huawei) does not read on, as recorded in the earlier file.

## 4. Watch items (recheck points)

- WO 2025/171880 (Fraunhofer; G65): transient enhancement with stage width and ambience. Recheck at I7b S20 and before E18, and for the
  E14 upmixer and crossfeed, which share its stage-width and ambience elements.
- US 9,230,557 B2 (Fraunhofer, to about 2032-04-07): transient replacement. Recheck if the Attacks path ever replaces or re-inserts a
  time portion instead of a mask-weighted part.
- US 11,373,666 B2 (Fraunhofer, active): transient location with pre-echo weighting. Recheck if a transient-location estimate or a
  pre-echo weighting curve is added to the percussive path (for example to tune pre-ringing).
- A change to any of points 1 to 5 of the design (a signal-dependent Attacks gain, a threshold-triggered Contrast, a second gain in the
  ceiling) needs this chart redone first.
