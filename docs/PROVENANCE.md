# Provenance Register

This file is Notch Sixty's living commercial provenance register. It records the implementation/source basis for nontrivial production code and assets.

## Classification

- **Original commercial implementation** — written in this repository from product requirements and the proprietary architecture.
- **Specification-derived** — independently authored from public mathematical/technical specifications or platform APIs.
- **POC-derived, owner-authored** — deliberately reused/adapted from owner-authored clean POC material after review.
- **Third-party permissive** — external code/component with a compatible license and required notice.
- **Asset with verified rights** — artwork/audio/font/resource whose commercial rights are documented.

Historical GPL Notch Sixty / Equaliser implementation source is **not** a permitted production source category. It may be consulted only to inventory externally observable behavior, data-format facts, reachability and known defects.

## Repository-wide rules

1. No historical GPL source expression, tests, project metadata or implementation structure may be copied/translated into production.
2. Public DSP/acoustic equations and Apple APIs may be used as specifications; implementations must be independently authored.
3. Any owner-authored legacy asset/code reused under independent ownership must be explicitly recorded.
4. Any future third-party dependency must be recorded here and in `THIRD_PARTY_NOTICES.md` before release.
5. GPL/AGPL dependencies are not permitted in production targets.

## Commercial implementation register

| Area | Classification | Source of truth / ownership basis | Notes |
| --- | --- | --- | --- |
| Repository bootstrap, Xcode project, app shell | Original commercial implementation | Commercial rewrite requirements | Fresh project/source/history; no Equaliser/legacy project import. |
| Core Audio device discovery/output selection | Specification-derived / original | Apple Core Audio HAL APIs + product requirements | Stable UID selection and capability inspection independently authored. |
| Process tap / first-party capture / Aggregate Device transport | Specification-derived / original | Apple process-tap, HAL, IOProc and aggregate-device APIs | No historical virtual-driver or Software-PLL code ported. |
| Realtime transport bridge | Original commercial implementation | `docs/REALTIME_RULES.md` | Fixed-capacity C11-atomic stereo bridge; no third-party atomics dependency. |
| Lifecycle/recovery/diagnostics | Original commercial implementation | `docs/ARCHITECTURE.md` | Explicit start/reconfigure/recovery/sleep/wake/termination state. |
| Realtime graph/snapshot publication | Original commercial implementation | `docs/DSP_KERNEL.md`, `docs/REALTIME_RULES.md` | Preallocated immutable snapshots and bounded transitions. |
| Parametric biquads / LP/HP/shelves/notch/band-pass/all-pass | Specification-derived / original | Standard public digital biquad mathematics | Coefficient design independently authored. |
| Constant-Q Peak / Linkwitz Transform / Tilt / compiled high-order filters | Specification-derived / original | Public filter mathematics + proprietary compiled-EQ architecture | PR34 clean-room implementations; legacy source only established observable contracts. |
| Linear Phase / convolution / per-band FIR | Specification-derived / original | Public FIR/convolution mathematics + proprietary graph | Independent control/runtime implementation and latency accounting. |
| Mixed Phase EQ | Specification-derived / original | Public all-pass/group-delay concepts + proprietary EQ graph | Distinct from measured acoustic excess-phase correction. |
| Room-correction runtime convolver | Original commercial implementation | Product requirements + proprietary convolution runtime | Dedicated ownership/program slots/latency/diagnostics. |
| Stereo playback controls, balance, audition | Original commercial implementation | Product requirements + proprietary graph | Includes latency-matched Reference/Delta and raw Global Bypass. |
| Master volume / mute / fixed-output keyboard volume | Specification-derived / original | Core Audio HAL + Core Graphics event APIs | Listen-only volume-key event tap; no legacy driver implementation reused. |
| Compressor / Expander / Pause Gate | Specification-derived / original | Standard dynamics mathematics + product controls | PR26; commercial Pause Gate Attack=fade-out, Release=fade-in. |
| Oversampling / true peak / soft clip / limiter | Specification-derived / original | Standard multirate, peak and dynamics concepts | PR27; deterministic 2x/4x unity-gain guards specifically prevent historical attenuation defect. |
| De-Esser / Multiband Compressor | Specification-derived / original | Standard feed-forward dynamics/filter mathematics | PR28 independent commercial rewrite. |
| Fractional inter-channel delay | Specification-derived / original | Public Thiran/maximally-flat delay mathematics | PR30; proprietary transition/runtime integration. |
| Mains hum detector/tracker/notches | Specification-derived / original | General Fourier/correlation + biquad concepts | PR31; legacy detector/source/tests excluded. |
| Spectral denoiser | Specification-derived / original | Public STFT/WOLA, Wiener-style estimation, minimum-statistics concepts | PR31 independently authored fixed/preallocated processor. |
| Advanced dynamics/dialogue processing | Specification-derived / original | Standard dynamics/envelope/filter concepts | PR32; historical processor source/tests excluded. |
| Dynamic Gain Rider / TP Guard / asymmetry / automatic headroom | Specification-derived / original | Standard bounded gain/peak-protection principles | PR33 independent implementations. |
| Per-band loudness / De-Harsh | Specification-derived / original | Public level mapping + shelf-filter mathematics | PR33 independent implementations. |
| Dynamic EQ | Specification-derived / original | Public biquad/detector/envelope concepts | PR33 independently authored engine integrated into ordinary commercial EQ bands. |
| PR34 stereo parity expansion | Specification-derived / original | `docs/PR34_*_AUDIT.md` behavioral inventory + public DSP math | Band Pass, Constant-Q, Linkwitz, high-order slopes, Tilt, M/S, per-band FIR, Mixed Phase, symmetry/spatial/sub-phase features independently authored. |
| PR35 realtime performance/readiness | Original commercial implementation | Proprietary graph performance requirements | Snapshot ownership, parking, demand gating, bounded resets/transitions and benchmarks. |
| PR36 production UI foundation | Original commercial implementation | Product UX requirements + SwiftUI APIs | New commercial navigation/workspace shell. |
| PR37 production Equalizer | Original commercial implementation | Proprietary EQ model + SwiftUI | No historical view code reused. |
| PR38 production Dynamics | Original commercial implementation | Proprietary dynamics model + SwiftUI | No historical view code reused; PR42 later modernizes presentation with semantic native controls. |
| PR39 metering/RTA/stereo analysis | Specification-derived / original | Standard meter/spectral/stereo-analysis concepts + proprietary telemetry | No external DSP/visualization library bundled. |
| PR39 Content Presets / Playback Systems | Original commercial implementation | Commercial ownership/persistence requirements | New two-layer archive; not a port of historical store. |
| PR39 app identity artwork | Asset with verified rights | User-authored Notch Sixty analog-meter artwork; `docs/archive/PR39_APP_IDENTITY_STATUS.md` | Owner deliberately reuses the asset under independent ownership rights. Light/dark PNG derivatives and retained SVG sources are cleared production assets; no Equaliser branding/external font asset imported. |
| PR40 Room Correction measurement/workflow | Specification-derived / original | Apple capture APIs, public acoustic/DSP literature incl. exponential sine sweep method, proprietary RC runtime | Calibration controller, ESS path, deconvolution/analyzer, project store, spatial aggregation, target/FIR design and UI independently authored. |
| PR41 physical output routing / Active Crossover | Specification-derived / original | Apple Core Audio APIs + standard Linkwitz-Riley mathematics + product requirements | 2–8 route model, same-device/aggregate transport, reference clock/HAL drift, speaker-bus splitter and driver-safe bypass independently authored. Legacy Software PLL not ported. |
| PR42 Dynamics UI modernization | Original commercial implementation | Native SwiftUI semantic controls/materials | `LabeledContent`/native editable values/adaptive surface; DSP/control semantics unchanged. |
| PR42 legacy `.eqpreset` migration | Original commercial implementation | Data-format compatibility facts + proprietary state models | One-way reader; historical serializer/parser code not copied. |
| PR42 REW interoperability | Original commercial implementation | Public/user-visible REW filter-text format | Parser/exporter authored in commercial repository; REW software not embedded. |
| PR42 EasyEffects interoperability | Original commercial implementation | Public/user-visible EasyEffects preset JSON format | Import/export authored against proprietary EQ ownership model; EasyEffects not embedded. |
| PR42 CamillaDSP interoperability | Original commercial implementation | Public CamillaDSP YAML configuration specification | Text exporter only; CamillaDSP is not linked/embedded/redistributed. |
| Third-party production dependencies | None bundled (E21 G66b, 3 Dec 2026) | Formerly libmysofa v1.3.4 (`hoene/libmysofa`, BSD 3-Clause), retired | The vendored reader/HDF subset and the zlib link were removed when the macOS SOFA bridge moved to the in-house core decoder; `THIRD_PARTY_NOTICES.md` and the shipped notice now state that nothing third-party is bundled. |
| PR43–PR45 advanced speaker optimization, factory content and release hardening | Specification-derived / original | Public acoustics/DSP concepts + proprietary product/acceptance requirements | Measurement/optimization logic, curated factory content and commercial release hardening were authored in this repository; no external optimization engine or preset library is bundled. |
| PR52–PR64 semantic N-channel and multichannel platform | Specification-derived / original | Apple Core Audio APIs, public channel-layout/routing conventions and standard crossover/bass-management mathematics | Semantic program layouts, routing, per-lane DSP, multichannel bass management, device profiles and calibration are proprietary integrations over public platform/DSP concepts. |
| E8 A6a multi-sub search | Original / specification-derived | Weighted dB-squared objective of the A4 optimiser (owner-authored); SplitMix64 (Steele, Lea and Flood, 2014, public algorithm) | `core/src/correct/multisub_search.cpp` is an original multi-start local search. `ci/reference/n60_multisub_greedy_reference.h` is the owner-authored A4 greedy loop copied from `main` at 1d45a01, test-only. |
| E8 A6b multi-sub EQ stage search | Original / specification-derived | Weighted dB-squared objective of the A4 optimiser (owner-authored); exact Viterbi dynamic programming for the per-sub chain move (standard method) | EQ stage search in `core/src/correct/multisub_search.cpp` is original. The owner-authored A4/A6a per-bin EQ sweep is copied from `main` at 0896e59 into `ci/reference/n60_multisub_greedy_reference.h` (test-only), with only the feasibility rule changed. |
| PR56–PR66 headphone, binaural, virtual-speaker and head-tracking platform | Specification-derived / original | Public headphone/binaural/HRTF concepts, Apple motion/audio APIs and AES69/SOFA format semantics | Product models, render/runtime integration and UI are original; the SOFA decode was the vendored libmysofa reader subset until E21 G66b replaced it with the in-house core decoder, so no third-party code remains in this family. |
| PR69–PR71 adaptive sample-rate / clock transport | Specification-derived / original | Public resampling, clock-drift and interpolation concepts + proprietary transport architecture | Independently authored stereo/N-channel adaptive transport behavior; no external SRC library is bundled. |
| PR72–PR77 ambient analysis and MIMO active room treatment | Specification-derived / original | Public array/acoustic-control, FIR/convolution and estimation concepts + proprietary safety/arming model | Analysis, design, FIR runtime, verification and live integration are first-party implementations. |
| PR78 production information architecture | Original commercial implementation | Product UX requirements + SwiftUI APIs | Playback/System navigation and production workspace organization are owner-controlled application code. |
| PR79–PR84 Audio Unit hosting | Specification-derived / original | Public Apple Audio Unit APIs + proprietary fault-containment/rack requirements | Discovery, offline preparation, live rack, mutation, UX and quarantine/fault handling are independently authored; user-installed Audio Units are not bundled dependencies. |
| PR85 native SOFA/AES69 integration | Original bridge (libmysofa retired in E21 G66b) | Public SOFA/AES69 format semantics; decode by the in-house core reader (see E21 G66a below) | Import/control-plane bridge is proprietary. It used the BSD-3-Clause libmysofa v1.3.4 subset until E21 G66b; that code and its notice are removed. |
| PR86–PR94 calibration prediction, intelligent targets, ambient compensation and room-treatment planning | Specification-derived / original | Public acoustic measurement, target-design, estimation and room-acoustics concepts | Prediction, target generation, monitoring, advisor, placement and treatment verification are first-party implementations. |
| PR90–PR100 Active Acoustics / Quiet Zone / feed-forward foundations | Specification-derived / original | Public feed-forward control, FIR, timing/causality and acoustic-array concepts + proprietary safety/evidence model | Software foundations, rehearsal, timing calibration, causality/runtime and commissioning UX are original. Speaker-connected feed-forward output remains physically gated; no external ANC engine is bundled. |
| PR101–PR102 reliability / commercial release evidence | Original commercial implementation | Proprietary reliability, acceptance, provenance and release requirements | Test harnesses, evidence classes, App Store preflight, dependency manifest and release-candidate tooling are first-party release engineering. |
| PR103–PR111 Speaker Optimizer and Advanced Measurement Lab | Specification-derived / original | Public acoustic measurement, transfer-function, FIR/PEQ, crossover, timing and optimization concepts + proprietary evidence/commissioning architecture | Measurement, characterization, bounded PEQ/FIR design, coherent Sub alignment, placement and protected per-driver workflows are independently authored. No third-party optimizer/measurement engine is bundled. |
| PR112A hardware-acceptance infrastructure | Original commercial implementation | Proprietary H01–H08 evidence/authority model | Campaign persistence, evidence adapters, preflight, reporting and physical runbook are first-party acceptance infrastructure; remote CI cannot self-promote to physical acceptance. |
| PR113 Production UX / User Guide / DSP Reference | Original commercial implementation + specification-derived documentation | Proprietary product UX and implementation-audited equations | Preferences & Reference, workflow vocabulary, contextual help and implementation-specific DSP reference are authored against the current proprietary engine. |
| PR113B A/B, backup/recovery, measurement export and Headroom Assistant | Original commercial implementation + specification-derived gain/loudness concepts | Proprietary product-state architecture, existing protection telemetry, standard LUFS/true-peak/gain concepts | Safe A/B, transactional backup, full-fidelity exports, Safe Launch and advisory Headroom Assistant are first-party. No new bundled dependency was introduced. |

## Detailed historical PR notes retained as provenance facts

### PR28 — De-Esser and Multiband Compressor

Legacy material established visible control names/ranges/stage intent only. Commercial code uses proprietary `N60Dynamics`, `N60Biquad` and crossover primitives plus standard feed-forward dynamics/filter mathematics. Historical DSP source/test vectors were not used as implementation references.

### PR30 — All-Pass / fractional delay

All-Pass EQ is independently implemented from standard second-order digital all-pass mathematics. Signed inter-channel fractional delay is independently implemented from public Thiran-style maximally-flat group-delay mathematics with proprietary preallocated runtime and click-safe transitions.

### PR31 — Noise / Hum suppression

Historical `SpectralDenoiser`, `MainsHumDetector`, `GoertzelEstimator`, notch helpers and tests are explicitly excluded implementation references. Commercial mains tracking uses independently authored correlation/frequency-bank analysis. Spectral denoising uses independently authored fixed/preallocated STFT/WOLA and conservative spectral estimation.

### PR32–PR33 — dynamics parity closure

Historical dynamics/UI/configuration was used only to establish externally observable controls/ranges/defaults and intended behavior. Compressor topology/release/sidechain depth, dialogue-relative leveling, gain riding, true-peak protection semantics, asymmetry, automatic headroom, loudness compensation, De-Harsh and Dynamic EQ are independent proprietary implementations from standard public DSP concepts.

### PR34 — source audits

`docs/PR34_*_AUDIT.md` files are clean-room behavioral inventories. They identify observable contracts, reachability and defects; they are not implementation sources. PR34 production work was independently authored against public DSP mathematics and the existing proprietary graph.

### PR40 — acoustic measurement references

The commercial ESS design may use the published exponential-sine-sweep measurement method described in public AES literature (including Angelo Farina's swept-sine work). The mathematics/method is a specification reference. No third-party measurement implementation source is bundled or copied.

### PR41 — Core Audio synchronization

The commercial design intentionally supersedes the legacy custom Software PLL with Core Audio Aggregate Device clocking/reference selection and HAL drift compensation. This is new code against Apple APIs, not a port.

### PR42 — interchange

Legacy JSON field names/enumerated values are compatibility facts necessary to read user-owned preset files. Migration terminates in current proprietary state. REW/EasyEffects/CamillaDSP support uses independently authored format readers/writers and does not add those projects as dependencies.

## POC reuse

No current production row is classified as **POC-derived, owner-authored**. If POC source is intentionally reused later, add the exact production path, POC path/commit, ownership basis, changes and review date here before merge.

## Final PR42 reconciliation

See `docs/archive/PR42_PROVENANCE_CLOSURE.md` for the PR42 release-gate review.

As of that review:

- unexplained production source origin: **none identified**;
- unresolved GPL/AGPL production dependency: **none identified**;
- linked/bundled third-party production component requiring a notice at the PR42 checkpoint: **none identified**; later PR85+ work added the approved BSD-licensed libmysofa v1.3.4 reader subset, reconciled by PR102 and retired by E21 G66b (none bundled now);
- owner-authored reused asset without an ownership basis: **none identified**;
- substantive PR34–PR42 implementation area without a provenance classification: **none identified**.

### PR42 menu-bar artwork reuse

- `NotchSixty/Assets.xcassets/TrayIcon.imageset/notch_sixty_tray_icon_final_tightcrop.svg` is project-owner-controlled artwork carried from the legacy repository by explicit owner request.
- Only the visual asset is reused. The production `MenuBarExtra`, application preferences, processing controls, preset binding, Settings scene, and Dock/Menu Bar/Both behavior are newly authored against the proprietary production model.



### PR102 libmysofa reconciliation (retired by E21 G66b, 3 Dec 2026)

Historical record. `NotchSixty/Audio/SOFA/Vendor/libmysofa` and the app's `-lz` link were deleted in E21 G66b; `release/production-dependencies.json`
now lists no third-party component. Post-PR42 SOFA/AES69 work had added a deliberately vendored subset of
`libmysofa v1.3.4` for native user-selected SOFA/HRTF decoding.

- Upstream: `hoene/libmysofa`, tag `v1.3.4`.
- License: BSD 3-Clause.
- Vendored scope: reader/HDF parsing subset only; no upstream SOFA datasets.
- Production target: the vendored C reader/HDF files are compiled into the app.
- Realtime boundary: SOFA file parsing remains an import/control-plane
  operation and is not performed in the realtime render callback.
- License preservation: the exact upstream `LICENSE` remains in the vendor
  directory.
- Binary redistribution notice: `NotchSixty/ThirdPartyNotices.txt` is a
  production application resource and reproduces the required BSD notice.

This superseded the older PR42 statement; after G66b the PR42 statement holds again: no bundled third-party production component
requires a redistribution notice.

### E14 S1b: stereo upmixer decomposition (correlation mask, clean room)

`core/src/upmix/upmix.cpp` (`Engine::runFrame`) splits primary from ambience with an inter-channel correlation mask and pans
the primary by a level-only index. Owner decisions of 5 and 6 Dec 2026 (`docs/epics/E14.md`, Q7): the S1 principal-component
split, its eigenvector pan angle, the projection onto a primary vector and the phase-weighted centre share were deleted
outright; nothing remains behind a switch or as a test reference. Git history (#719) is the only record.

- Sources of truth: Avendano and Jot, "Ambience extraction and synthesis from stereo signals for multi-channel audio
  up-mix" (ICASSP 2002) and "A frequency-domain approach to multichannel upmix" (JAES 52(7/8), 2004); the expired
  US 7,567,845, US 7,412,380, US 7,257,231 and US 8,280,077; Pulkki, JAES 45(6), 1997 (pairwise constant-power panning);
  Kendall, Computer Music Journal 19(4), 1995 (all-pass decorrelation). Independently written from those public
  descriptions; no third-party source code was read or copied.
- Citation check (E14 S4, gap G1, 7 Dec 2026): verified against public records: ICASSP 2002 pp. II-1957 to II-1960,
  DOI 10.1109/ICASSP.2002.5745013; Kendall, CMJ 19(4):71, DOI 10.2307/3680992; the four patents (all Creative) expired,
  US 7,567,845 on 22 Aug 2025, US 7,412,380 on 28 Nov 2025, US 7,257,231 on 15 Aug 2024, US 8,280,077 on 24 Aug 2024.
  Not verifiable without AES library access: JAES 52(7/8) 2004 and Pulkki JAES 45(6) 1997; the owner accepted both as background, unverified, on 7 Dec 2026 (E14 G1 closed). The method rests on the ICASSP paper and the expired patents.
- The patent reading behind the change (the split likely inside US 9,088,855 B2 and US 8,204,237 B2) is the project's own
  and not legal advice; the owner accepted it (E14 G2).
- No dependency added; no Apple framework in the core path.

### E38 S18: HPR dynamics restore stage (clean room)

`core/src/restore_hpr/stage.cpp` (`N60_STAGE_DYN_RESTORE_HPR`), `core/src/restore_hpr/contrast_law.hpp` and
`core/src/restore_ceiling.hpp` (the S13 ceiling queue, moved out of `stages_restore.cpp` unchanged in behaviour) are new project
code written from the design note in `docs/epics/E38.md` (I7, S17 and S18) on top of the S17 separator.

- Sources of truth: harmonic/percussive separation by median filtering, Fitzgerald, "Harmonic/percussive separation using
  median filtering", DAFx-10, 2010; the two-stage (long then short window) residual split of Driedger, Muller and Disch,
  "Extending harmonic-percussive separation of audio signals", ISMIR 2014; gated loudness for the Contrast reference, ITU-R
  BS.1770-4. The Contrast law g = r tanh(R / r) with R(x) = c k x (1 - exp(-x^2 / 2 s^2)) is the project's own smooth odd
  S-curve (owner decision G68, 9 Dec 2026), chosen without a threshold or knee. No third-party source code was read or copied.
- The reference lab (`ci/acoustic_reference_lab/e38_restore_hpr_probe.cpp`) uses seeded synthetic signals only.

### E38 S13: dynamics restore stage (clean room)

Retired in graph ABI v65 (E38 S20, owner decision Q33): the gain engine (kind 58), its tests and its reference lab
(`e38_dynrestore_probe.cpp`, `e38_dynrestore_reference.py`) were deleted; `core/src/stages_restore.cpp` now only forwards to the
HPR engine, and `core/src/band_split.hpp` stays (the multiband uses it). The record below is kept for history.

`core/src/stages_restore.cpp` (`N60_STAGE_DYN_RESTORE`) and `core/src/band_split.hpp` (the multiband compressor's own
LR4 band-pass tree, moved out of `core/src/stages_multiband.cpp` unchanged so the multiband stays bit-identical) are new
project code written from the design note in `docs/epics/E38.md` (I7) and the public sources below.

- Sources of truth: the differential-envelope transient shaper (a fast and a slow peak envelope, the lift following their
  difference) and upward expansion above a running level as in Zolzer (ed.), *DAFX*, 2nd ed., Wiley 2011, ch. 4;
  log-domain branching one-pole detectors and the quadratic soft knee of Giannoulis, Massberg and Reiss, "Digital
  dynamic range compressor design: a tutorial and analysis", JAES 60(6), 2012; Linkwitz-Riley crossovers (Linkwitz,
  JAES 24(1), 1976) and their all-pass band sum (Lipshitz and Vanderkooy, JAES 34(3), 1986); the bilinear-transform
  high-pass of the RBJ Audio EQ Cookbook; the look-ahead ceiling is a crossfade of the lifted and unlifted signals by
  one gain per group, derived in the design note (point 3). No third-party source code was read or copied.
- The reference lab (`ci/acoustic_reference_lab/e38_dynrestore_probe.cpp`) measures loudness with ITU-R BS.1770-4
  (K-weighting from the recommendation's analogue prototype at each rate, 400 ms gated blocks) and true peak by 4x
  oversampling with the core's own half-band (`core/src/halfband.hpp`), written from the recommendation.
- Patent search (E38 G39, S15, 9 Dec 2026; project reading, not legal advice, no attorney). Databases reached: Google Patents
  page fetches and web search indexing Google Patents and USPTO PDFs; Espacenet returned HTTP 403 and no USPTO query interface was
  used, so the search is not exhaustive. Queries (all generic, shaper): "transient shaper differential envelope fast slow envelope
  follower gain audio dynamics"; "audio transient enhancement attack sustain difference between fast and slow peak detector gain
  control"; "multiband transient modification linkwitz-riley crossover envelope attack gain"; "look-ahead limiter gain reduction only
  applied to added gain ceiling audio transient boost"; "transient shaping audio signal envelope ratio dB attack release time
  constants boost cut"; "level detector difference between fast attack envelope and slow envelope used as transient gain";
  "audio transient detector envelope detection gain attack emphasis sustain de-emphasis". Upward expander and Contrast: "upward
  expansion audio level below threshold raise gain compressed music dynamic range restoration"; "dynamic range expansion of
  compressed audio restore dynamics short-term level relative to running average"; "multiband dynamics expander gain based on ratio
  of short term loudness to long term average loudness"; "audio signal enhancement dynamic range restoration over-compressed
  recording crest factor frequency subband gain"; "expander gain curve below level relative to moving average envelope".
- Findings. Expired or old art: US 5,463,695 (Aphex peak accelerated compressor, term to 2014), US 4,467,287 and US 4,220,929 (dbx
  expanders), US 4,412,100 (Orban multiband). Looked in force per Google's estimates (maintenance not verified) and plausibly
  relevant: US 10,484,808 B2 (Huawei, filed 2018, est. to 2036; full-band transient modifier whose attack gain is the fast minus the
  slow envelope, capped; claims not read); US 8,488,811 B2 (Dolby, est. 2030; two-stage slow and fast peak limiting, relevant to the
  look-ahead ceiling; claims not read); US 8,879,750 B2 (DTS, family WO2011044521 and EP2486654, est. 2032; subband gain from short-
  and long-term dynamics against a crest-factor target to restore compressed recordings; claim 1 read: subbands, frame-based short-
  and long-term measures and a target); US 8,849,433 B2 (Dolby, est. 2028; smoothing reset, low relevance). Not checked: US 7,532,730,
  US 11,641,183, US 11,011,180, CA 2,900,724, US 10,355,657. The brief's number US 5,525,948 resolved to an unrelated safety switch;
  the classic envelope-difference shaper patent was not located.
- Claim reading (9 Dec 2026, owner decision on G64): `docs/patents/E38_I7_claim_reading.md` charts the independent claims of US 8,879,750,
  US 10,484,808 and US 8,488,811 against `core/src/stages_restore.cpp`, checks families and status, lists the widened-search queries'
  new hits and proposes design-arounds (not built). Result: US 10,484,808 does not read on (its claims are a bandwidth extension of a
  direct/diffuse decomposition; the earlier "fast minus slow envelope" note was description, not claim). US 8,879,750 (missing the
  crest-factor target comparison) and US 8,488,811 (missing a rate-limited first gain before the delay) do not read on the paraphrased
  claims. Verbatim claim text could not be obtained with the tools available (summaries only; scripted fetches blocked), so those two
  and several new hits (US 8,750,538, US 10,854,051, US 12,482,478, US 12,143,081, WO2025171880) stay unclear.
  Widened queries (all generic): "transient designer differential envelope attack sustain patent"; "patent transient shaper fast
  envelope minus slow envelope gain attack sustain control"; "differential envelope transient designer detector patent"; "patent
  upward expansion restore dynamic range over-compressed music"; "upward compression patent audio dynamics restoration"; "de-limiting
  patent restore dynamics after limiter crest factor restoration"; "declipping audio patent restore clipped peaks"; "peak-to-loudness
  ratio restoration patent"; "multiband upward expansion long-term average level reference patent"; "patent gain relative to running
  mean short-term loudness expander"; "look-ahead limiter patent crossfade processed and unprocessed signal remove only added gain";
  "limiter dry wet blend true peak ceiling look-ahead patent"; "multiband transient enhancement stereo linked detection patent";
  "transient enhancer per band attack detection linked stereo channels"; and topic-plus-assignee queries for Dolby, DTS/Xperi, Sony,
  Waves, iZotope, Fraunhofer, Samsung, Huawei, Apple, SPL, Sonnox, Bang and Olufsen, Harman and Yamaha (32 queries in all).
- Conclusion: not cleared. Two in-force families overlap the technique's description and their independent claims have not been read
  against the stage, so this is flagged to the owner as an open question (E38 G64) and `e38.dynamics-restore` is not graduated.
- No dependency added; no Apple framework in the core path.

### E38 I7b: harmonic/percussive/residual restore engine (S16 patent search, 9 Dec 2026)

The I7b engine (`core/src/restore_hpr/`, built from S17) is new project code written from the design note in `docs/epics/E38.md` (I7b)
and the public sources below. Nothing is built by S16; this entry records the sources and the patent search that gate S17.

- Sources of truth: D. Fitzgerald, "Harmonic/percussive separation using median filtering", DAFx-10, 2010 (median-filter masks across
  time and frequency); J. Driedger, M. Mueller and S. Disch, "Extending harmonic-percussive separation of audio signals", ISMIR 2014
  (harmonic, percussive and residual parts with a separation factor); ITU-R BS.1770-4 (K-weighting, 400 ms momentary and gated
  integrated loudness) for the Contrast reference. No third-party source code was read or copied.
- Patent search (S16, 9 Dec 2026; project reading, not legal advice, no attorney): `docs/patents/E38_I7b_search.md`. Database: Google
  Patents in a browser; Espacenet, Lens and USPTO status data not used, so not exhaustive. Thirteen query families (HPSS and HPR
  with transient, percussive gain, expansion and loudness terms; assignee queries for iZotope, Sony and Native Instruments). Close
  hits read: US 10,373,623, US 11,373,666, US 2019/0012999, US 9,230,557, US 9,230,558, US 9,236,062, US 12,531,042, US 11,064,293,
  US 10,657,973 and US 12,170,090; none read on (each lacks an element, listed in the file). Re-charted on verbatim claims: Huawei
  US 12,482,478 (no transient determination or envelope modulation), Creative US 8,750,538 (no flux-threshold boost), Dolby
  US 8,488,811, DTS US 8,879,750, Lofelt US 10,854,051, Bang and Olufsen US 12,143,081 and WO 2025/171880 (no stage width or ambience).
  Watch items: WO 2025/171880 (G65), US 9,230,557 (to about 2032) and US 11,373,666.
- Conclusion: no in-force claim found whose every element the design meets. G64 stays open until S20 (the gain engine is still reachable
  until then). A later change to the design points needs the chart redone.
- No dependency added; no Apple framework in the core path.

### E21 G66a: core SOFA decode (in-house, clean room)

`core/src/sofa/inflate.cpp`, `core/src/sofa/hdf5_reader.cpp` and `core/src/sofa/sofa_file.cpp` decode AES69 (SOFA) files for
the portable core. Owner decision of 2 Dec 2026 (option 1 of G66): in-house, no new third-party dependency.

- Sources of truth: RFC 1950 (zlib) and RFC 1951 (DEFLATE), the public HDF5 File Format Specification version 3.0, and AES69-2022
  for the variable and attribute names. Nothing was copied or adapted from libmysofa (`NotchSixty/Audio/SOFA/Vendor`) or from any other
  HDF5 or zlib source; libmysofa is not used as a coding reference. The canonical Huffman decode follows RFC 1951 section 3.2.2.
- Test fixtures in `core/tests/fixtures/sofa` (`simple_hrir_chunked.sofa`, `simple_hrir_contig.sofa`, `simple_hrir_spherical.sofa`, `hdf5_modern.h5`,
  `inflate_vectors.bin`) were generated by this project with `tools/sofa/make_fixture.py` and `tools/sofa/make_inflate_vectors.py`
  from closed-form patterns (h5py and Python's zlib write the containers). They contain no third-party content, no measurement data
  and no third-party SOFA file. The generators are the source; the output is reproducible byte for byte.
- Licences: nothing is added to the app or the core at runtime; h5py, numpy and Python's zlib are used only offline to make the
  fixtures and are not distributed. G66b (the macOS bridge switch) deleted libmysofa and the zlib link and updated `THIRD_PARTY_NOTICES.md`. The spherical-to-Cartesian
  conversion in `core/src/sofa/sofa_file.cpp` follows the AES69 coordinate definition (x = r cos(el) cos(az), y = r cos(el) sin(az), z = r sin(el)).

### E38 I10: upward compression (S32 core law, 16 Dec 2026)

The upward mode of the compressor stage (`core/src/dyn_law.hpp`, `core/src/stages_dsp.cpp`) is new project code written from the
design note in `docs/epics/E38.md` (I10) and the public sources below. No third-party source code was read or copied.

- Sources of truth: D. Giannoulis, M. Massberg and J. D. Reiss, "Digital dynamic range compressor design - a tutorial and
  analysis", J. Audio Eng. Soc. 60(6), 2012 (static curve with a quadratic soft knee, level-detector and smoothing structure;
  the upward law is the same quadratic knee mirrored about the threshold); U. Zoelzer (ed.), DAFX: Digital Audio Effects, 2nd
  ed., Wiley 2011, ch. 4 (dynamic range control, compressors, expanders and limiters); J. D. Reiss and A. McPherson, Audio
  Effects: Theory, Implementation and Application, CRC Press 2014, ch. 6 (dynamics processing, including upward compression).
  The floor (a noise gate on the lift) and the Mix (parallel compression) are the standard techniques in those texts.
- Patent search (16 Dec 2026; project reading, not legal advice, no attorney), short and in-house as owner decision Q43
  asked: upward compression, "upward compressor" and "parallel compression" with a lift ceiling and a noise floor are textbook
  techniques (companders and upward-compression noise reduction date from the 1960s and 1970s, and the mirrored soft knee is in
  the 2012 tutorial), so no claim is expected to read on a threshold-ratio-knee law with a maximum boost and an input floor. No
  specific patent was found that claims this combination; the search was not exhaustive (no database beyond a browser search).
- Licences: nothing is added to the app or the core at runtime; no dependency.

## E38 I16 S37: measuring with music (dual-channel FFT estimator, resampler)

- Sources of truth: P. D. Welch, "The use of fast Fourier transform for the estimation of power spectra", IEEE Trans. Audio
  Electroacoust. 15(2), 1967 (Hann frames, 50 % overlap, averaged periodograms); J. S. Bendat and A. G. Piersol, Random Data,
  4th ed., Wiley 2010, ch. 6 and 9 (H1 = cross-spectrum over input auto-spectrum, ordinary coherence, random error of the
  estimate); J. F. Kaiser, "Nonrecursive digital filter design using the I0-sinh window function", 1974 (the Kaiser window and
  the order rule N = (A - 7.95) / (2.285 dw) used by the resampler); 1/3-octave band edges from IEC 61260 (base-two).
  The delay and drift search reuse `n60_measure_loopback_find_delay` and `n60_measure_lagrange4`.
- Patent search (21 Dec 2026; Q50): run in a browser on Google Patents (priority 2006 onward, classes H04S7/301 and H04R29/00,
  terms music or "program material" with coherence or cross-spectrum). Claim 1 of the three closest live patents was read:
  Google US10523172B2 (several microphones, inter-microphone phase differences as a feature vector, correction looked up in a
  trained database); Dolby EP4256816B1 (calibration signals and frequency gaps inserted into the playing content, then
  extracted); Amazon US10777214B1 (impulse response from an echo canceller's adaptive filter, ERLE threshold, neural-network
  corner detection). None reads on a single-microphone Welch H1 estimate with coherence against the reference signal, with the
  content played unaltered. The method is also decades-old public art (Meyer SIM, SMAART, the textbook estimator). This is an
  in-house reading, not legal advice. Closed as G139.
- Licences: nothing is added; no dependency; the FFT is the core's own offline FFT.

