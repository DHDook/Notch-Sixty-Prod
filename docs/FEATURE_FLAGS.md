# Feature flags

Unfinished epics merge to `main` dark, behind a feature flag that is off by default. This keeps
`main` releasable while an epic lands over several PRs.

## Lifecycle (owner decision, 11 Nov 2026: flag graduation)

1. **Dark.** The flag defaults off. The epic's slices merge behind it.
2. **Graduated.** The epic's software is done, wired through the production UI and passing its tests, every
   gap in the epic closed. The flag gets `graduated: true` in `FeatureFlag.all`: it defaults **on**, in release
   builds too (and in debug builds, where a stored override can still turn it off). The feature is available and
   functional. Bench-dependent "is it good" acceptance is not part of the epic; it belongs to E22.
3. **Removed.** The flag-cleanup phase (FC, after E22 and before E18) deletes the flag and its dead branch in small
   per-epic PRs.

Hard rules:

- **Graduated means available, never armed.** Live ANC and live MIMO room treatment keep their arm switch
  (`LiveTreatmentArm`, never persisted) and the written authorisation path. A flag graduating never arms anything.
- **Definition of done is unchanged in strictness** (AGENTS.md section 12): a graduation slice needs an end-to-end
  test through production wiring and every gap in its epic closed. A slice with an open ledger entry is not ticked.
- **No new code may depend on a graduated flag.** It is an escape hatch until cleanup, nothing more.
- **The flags-off path stays tested while flags exist:** nightly `macos-full` runs the suite with graduated flags
  off as well as on (plan item FC1, `docs/epics/FC.md` G1).
- **A release user can turn a graduated feature off** with the launch argument (below). Release builds still ignore
  stored overrides.

## Launch argument

`-NotchSixtyFeatures <list>`: comma-separated entries, spaces around entries ignored.

| Entry | Meaning |
| --- | --- |
| `id` or `id=on` | Switch the flag on |
| `-id` or `id=off` | Switch the flag off (use this to disable a graduated feature) |

Off wins if the same id appears both ways. The launch argument beats a stored override (debug builds) and the
compiled default. Unknown ids and malformed entries are ignored. Example: `-NotchSixtyFeatures e4.zones,-e28.dynamics-extras`.

Debug builds also read `NOTCHSIXTY_GRADUATED_FLAGS_OFF=1`, which switches every graduated flag off. Nightly `macos-full` sets it
(as `TEST_RUNNER_NOTCHSIXTY_GRADUATED_FLAGS_OFF`) for a second XCTest run. Release builds ignore it.

## Adding a flag

1. Add an entry to `FeatureFlag.all` in `NotchSixty/State/FeatureFlags.swift`, with a stable `id`,
   a title, and the owning epic (for example `epic: "E6"`).
2. Gate the new behaviour in the app shell with `featureFlags.isEnabled(.yourFlag)`. Views get
   the store from the environment (`@EnvironmentObject var featureFlags: FeatureFlags`).
   Controllers take it as an initialiser argument so tests can inject one.
3. Keep the shipping behaviour unchanged while the flag is off, and test both states.

When the epic's software is done, graduate the flag (`graduated: true`, keep it in `FeatureFlag.all`). Do not
delete it; the flag-cleanup phase removes it, with every check that reads it, after E22. Do not add new code that
depends on a graduated flag.

## Rules

- **The engine never reads flags.** Swift decides, then publishes the resulting configuration
  through the normal graph/snapshot path. The realtime core stays flag-free and portable (E21).
- **Debug builds** show a Developer section in Settings to switch flags on. The choice is stored
  as `feature.<id>` in `UserDefaults`.
- **Release builds** ignore stored overrides, so a shipped build never shows unfinished work by
  accident. Dark flags are off; graduated flags are on. For TestFlight testing, launch with
  `-NotchSixtyFeatures id1,-id2` (see Launch argument).
- Flags that aren't in `FeatureFlag.all` are always off. A stale override left by a removed
  flag, or a mistyped launch argument, can't switch anything on.
- **Tests that need a graduated flag on (E1).** The nightly flags-off pass and the PR flags-off
  check run XCTest with `NOTCHSIXTY_GRADUATED_FLAGS_OFF=1`, which forces every graduated flag off
  (off wins over a test override). A test that cannot run in that mode calls
  `try requireGraduated(.flag)` (`NotchSixtyTests/GraduatedFlagSupport.swift`) first; it skips
  only in that pass and names the flag. Do not hand-write an `XCTSkipIf` on
  `FeatureFlags.graduatedOffEnvironmentKey`. `pr.yml` reruns the test classes a PR adds or
  changes in that mode, so a missing `requireGraduated` fails the PR instead of the nightly.
- All persisted keys live in `NotchSixty/State/PreferenceKeys.swift`. Never rename a stored key.

## Flag registry (11 Nov 2026)

Status: dark (default off), graduated (default on, stays until cleanup), removed (gone from `FeatureFlag.all`),
planned (in an epic plan, not yet in code). The seven E4 flags with a production reader graduated on 11 Nov 2026; `e26.sub-aware-anc` is already on by default
through `defaultEnabled` (owner decision, E26 S7) and converts to `graduated: true` in E26 S7. Cleanup owner is the
FC phase's per-epic PR (`docs/epics/FC.md`) unless stated.

| flag | epic | status | graduated-since | cleanup owner |
| --- | --- | --- | --- | --- |
| `e4.engine-lease` | E4 | graduated | 11 Nov 2026 (S32) | FC (E4) |
| `e4.adaptive-tonal-live` | E4 | graduated | 11 Nov 2026 (S32) | FC (E4) |
| `e4.earned-cap` | E4 | graduated | 11 Nov 2026 (S32) | FC (E4) |
| `e4.feedforward-live` | E4 | graduated | 11 Nov 2026 (S32) | FC (E4) |
| `e4.noise-survey` | E4 | graduated | 11 Nov 2026 (S32) | FC (E4) |
| `e4.conversation-unmasking` | E4 | graduated | 11 Nov 2026 (S32) | FC (E4) |
| `e4.virtual-microphone` | E4 | graduated | 11 Nov 2026 (G16) | FC (E4) |
| `e4.head-position-camera` | E4 | graduated | 11 Nov 2026 (G16) | FC (E4) |
| `e4.zones` | E4 | graduated | 11 Nov 2026 (G16) | FC (E4) |
| `e4.overnight` | E4 | graduated | 11 Nov 2026 (S32) | FC (E4) |
| `e26.sub-aware-anc` | E26 | on by default (pre-policy `defaultEnabled`) | 6 Nov 2026 (as default) | FC (E26) |
| `e9.long-fir` | E9 | graduated | 13 Nov 2026 (S8) | FC (E9) |
| `e9.output-protection` | E9 | graduated | 13 Nov 2026 (S8) | FC (E9) |
| `e13.headphones` | E13 | graduated | 14 Nov 2026 (S8) | FC (E13) |
| `e19.mimo-treatment` | E19 | graduated | 14 Nov 2026 (S11) | FC (E19) |
| `e28.dynamics-extras` | E28 | graduated | 11 Nov 2026 (S8) | FC (E28) |
| `e29.room-model` | E29 | graduated (on, S9) | none | FC (E29) |
| `e7.rate-adapt` | E7 | graduated (E7 S5, 15 Nov 2026): speaker IR and SOFA resampling and the per-rate plug-in bypass read it | none | FC (E7) |
| `e15.follow-output` | E15 | graduated (S4, 25 Nov 2026): Follow macOS output, binding UI, connection and wireless defaults, source-rate probe | 25 Nov 2026 (S4) | FC (E15) |
| `e17.export`, `e17.dither` | E17 | planned | none | FC (E17) |
| `e20.parallel-render` | E20 | graduated | 13 Nov 2026 (ship) | FC (E20) |
| `e20.multirate` | E20 | graduated, no reader (S7 and S8 skipped) | 13 Nov 2026 (ship) | FC (E20) |
| `e21.core-designers` | E21 | graduated (S14 part 5, 9 Dec 2026): measurement, room-correction, multi-sub, speaker-optimiser, Quiet Zone and ambient design maths run in libn60core | 9 Dec 2026 (S14 part 5) | FC (E21) |
| `e22.bench-kit` | E22 | dark; S0a: bench check catalogue, result recording and campaign export in the Hardware Acceptance workspace | S13 | FC (E22) |
| `e36.virtual-driver` | E36 | dark; S1: input-source seam and two lifecycle states, no reader of the flag yet | S7 | FC (E36) |
| `e33.page-enhancements` | E33 | graduated (S11d, 21 Nov 2026): every E33 page, engine-publish and Swift reader | S11d | FC (E33) |
| `e32.dynamics-sound` | E32 | graduated | 21 Nov 2026 (S6) | FC (E32) |
| `e12.dashboard-remote` | E12 | dark; S12: status-page Dashboard (cards, health strip, attention, now playing) | S14 | FC (E12) |
| `e16.automation` | E16 | graduated (S6, 29 Nov 2026): `ControlService`, App Intents and Spotlight/Siri phrases, hotkeys, media keys, widget, remote panel additions | S6 | FC (E16) |
| `e16.local-api` | E16 | graduated (S6, 29 Nov 2026): API listener, LAN mode and Settings card read it; the API switch stays off by default | S6 | FC (E16) |
| `e17.export` | E17 | dark; S2: filter export sheet and menu entry (WAV convolution set, Equalizer APO) | S5 | FC (E17) |
| `e17.dither` | E17 | dark; S4: DITHER stage published for a selected device whose physical format is a signed integer of 16 bits or fewer; Outputs row and Diagnostics text | S5 | FC (E17) |
| `e12.blind-listening` | E12 | on by default, graduated (S28b2, owner, 26 Nov 2026); available, never armed: the comparison service and the Blind Listening page with system-profile sides and "Everything off" | 26 Nov 2026 (S28b2) | FC (E12) |
| `e19.self-qualification` | E19 | graduated | 29 Nov 2026 (S12c-ui-c): guided self-qualification steps, probe arm and self-qualified permit basis; available, never armed | FC (E19) |
| `e12.simple-expert-modes` | E12 | graduated (S31b, 30 Nov 2026); simple mode withdrawn by the owner 11 Dec 2026 (E38 I11): no code reads the flag, everyone gets the full app | 30 Nov 2026 (S31b) | FC (E12) |
| `e12.setup-flow` | E12 | graduated (S31b, 30 Nov 2026); available, never armed: quick setup path, verdicts, guided setup shell, graphs and level runs | 30 Nov 2026 (S31b) | FC (E12) |
| `e12.settings-page` | E12 | dark; S23: five Settings tabs, About, hidden developer switch in release, page-display reset; S24: resume on open and permission status (built, PR pending) | S25 | FC (E12) |
| `e12.system-pages` | E12 | graduated (S18 part 5, 30 Nov 2026); available, never armed: Overview checklist, Speakers owner page, calibration summary, one Measure tab, plain wording | 30 Nov 2026 (S18 part 5) | FC (E12) |
| `e12.active-acoustics-page` | E12 | graduated (S22, 1 Dec 2026); available, never armed: the Active Acoustics page with one Quiet Zone card, microphone states, Dashboard lines and Quiet Zone compare | 1 Dec 2026 (S22) | FC (E12) |
| `e13.headphones-page` | E13 | graduated (S13, 28 Nov 2026); available, never armed: the cleaned-up Headphones page, headphone list, generated generic HRTF and bypass/compare | 28 Nov 2026 (S13) | FC (E13) |
| `e8.active-commissioning` | E8 | graduated (S16 part 6, 29 Nov 2026); available, never armed: driver roles, per-way protection, Mute/Solo/Identify and the safe first start, measured alignment with protected verify, Linkwitz and FIR per way, clock check | 29 Nov 2026 (S16) | FC (E8) |
| `e8.drift-meter` | E8 | dark; measure-only clock drift meter per output device against the reference, in ppm, on the Routing editor and Hardware Acceptance workspace | E8 drift meter | FC (E8) |
| `e35.speaker-3d` | E35 | graduated (S3, 7 Dec 2026); available, never armed: the 3D sound Playback page, the CROSSTALK stage, measured mode, surround from two speakers, Compare blind | S3 (graduation; head following moved to v2) | FC (E35) |
| `e38.moving-mic-average` | E38 | graduated (S3, 5 Dec 2026); available: moving-mic capture sheet, magnitude-only records, moving-mic pair as a room-correction magnitude source | S3 (graduation) | FC (E38) |
| `e38.silence-when-off` | E38 | graduated (S9 part 2, 14 Dec 2026); available: Settings switch (on by default) keeping the session running silent while processing is off, processing-off status, volume lock, tray icon and the active-crossover warning (G123) | S9 part 2 (graduation) | FC (E38) |
| `e38.timing-only-correction` | E38 | graduated (S5, 6 Dec 2026); available: the "Correct" choice (Timing only, keep my EQ) on the guided "Correct the room" step, all-pass lanes in Music 50 ms after the EQ, timing only against off in the blind ABX | S5 (graduation) | FC (E38) |
| `e38.page-timing-correction` | E38 | graduated (S7, 7 Dec 2026); available: the "Correct" picker (level only, level and timing, timing only) on the Room Correction design card, installed as `lanes` | S7 (graduation) | FC (E38) |
| `e38.crossover-suggest` | E38 | graduated (S12, 7 Dec 2026); available: suggested crossover lines with Use on the Bass step, the Speakers page and the routing editor | S12 (graduation) | FC (E38) |
| `e38.dynamics-restore` | E38 | graduated (S20, 10 Dec 2026; on by default, the module itself off until switched on): Transients & Contrast module on the Dynamics page (Attacks Soften/Punch, Contrast; Advanced settings); core `DYN_RESTORE_HPR` stage | S20 (graduation) | FC (E38) |
| `e38.restore-separation` | E38 | graduated (S20, 10 Dec 2026): selects the harmonic/percussive/residual separation engine (`DYN_RESTORE_HPR`, about 120 ms of latency, music only), now the only engine (the gain engine, kind 58, is retired in graph ABI v65); Advanced shows Range, Stereo link, band amounts, crossovers and the Contrast reference | S20 (graduation) | FC (E38) |
| `e38.vu-faceplate` | E38 | graduated (S26, 12 Dec 2026): the Dashboard VU housing widens with a master volume fader and mute on the left and loudness displays and status lamps on the right | FC (E38) |
| `e38.dynamics-modes` | E38 | graduated (S33, 17 Dec 2026): Compressor Downward/Upward mode (Max Boost, Floor, lift readout, upward curve), Mix in the main Compressor view as parallel compression, and the Expander preset menu (Noise Gate, Gentle Expansion, Hiss Reduction) | S33 (added and graduated) | FC (E38) |
| `e38.measure-with-music` | E38 | graduated (S39, 21 Dec 2026): Measure with music (I16): a take sheet in the Measurement Library plays periodic pink noise or a chosen file through the calibration transport (graph bypassed) and saves a `.music` measurement | S38 (added off) | graduated S39; FC (E38) |
| `e38.imd` | E38 | graduated (S36, 21 Dec 2026): IMD and DFD (I15): SMPTE and DFD two-tone periods in the Distortion vs level series (whole speaker and per driver), plotted on its card | S35 (added off) | graduated S36; FC (E38) |
| `e38.crossover-phase-modes` | E38 | graduated (S10 part 2, 8 Dec 2026); available: phase picker (minimum, linear, phase-compensated) with latency, budget and Video mode on the Speakers page and guided Speakers step; `BASS_MGMT` phase trailer; routed speakers' Phase compensated in the routing editor | S10 (graduation) | FC (E38) |
| `e30.everyday` | E30 | graduated (built from S1, 11 Dec 2026): Playback Adaptation page in the Playback group after Dynamics with the guided quiet baseline; S5: maximum level, volume per Playback System and the software-volume crash gate; S6 and S7 part 1: the Dashboard's faded rate change, with a warning and switch buttons above 384 kHz | 24 Dec 2026 (S7 part 4) | FC (E30) |
| `e39.multi-dac` | E39 | graduated (built from S1): output groups of up to eight devices with one clock leader, the Output Routing page and Full setup, per-device sample format, health lights, group measurement and offsets | S8 (graduation) | FC (E39) |
| `e10.seat-presets` | E10 | graduated (S11 part 2, 23 Dec 2026): seat presets in the project file, card, Dashboard line, undo and snapshot lookup | S11 part 2 (graduation) | FC (E10) |
| `e11.distortion-vs-level` | E11 | dark (S12, 8 Dec 2026): "Distortion vs level" series in the Speaker Lab protocol composer, its results card and the user-accepted protection ceiling offer | E11 graduation slice (S12 follow-up) | FC (E11) |
| `e14.upmixer` | E14 | graduated (S4, #917); S2: the UPMIX stage (`N60_STAGE_UPMIX`, graph ABI v60) and the builder rule in `UnifiedGraphProgramDSP`, read with the `upmixEnabled` setting ; S3: the Playback > Upmixer page (switch, strength, status, speaker plan) | S4 (graduation) | FC (E14) |
| `e23.idle-render` | E23 | graduated (S9 part 7, 9 Dec 2026); available; S5b: Swift posts the core idle switch for the live stereo, N-channel and binaural transports (`IdleRenderPolicy`, `UnifiedGraphHost.enableIdleRender`) | S9 part 7 (graduation, G71) | FC (E23) |
| `e37.clock-sync` | E37 | graduated (S6, 8 Dec 2026); available: S1: clock core (`n60/clock.h`); S2: Swift reads it in `CoreAudioNChannelTransportSession` and runs satellite outputs for a multi-device route whose selected output is the reference | S6 | FC (E37) |
| `e31.signal-path` | E31 | graduated (S7 part 4, 22 Dec 2026); available: S1: core `n60_graph_describe_latency`, `SignalPathModel` and `BitExactEvaluator` (no reader yet); S2: adds the Playback > Signal path page (the first reader); S4: undo and redo on Headphones, Plug-ins, Room Correction and Speakers & Room (`EditHistory`, Edit menu); S7 part 3: peak margins at five points and the undo refusal message | S7 | FC (E31) |
| `e34.design-language` | E34 | graduated (S7, 28 Nov 2026); available, never armed: the shared design language on every page | 28 Nov 2026 (S7) | FC (E34) |
| `e23.overload-step-down` | E23 | graduated (S9 part 7, 9 Dec 2026); available, disarm only never arm; S7b: `OverloadStepDownController` and `OverloadStepDownCoordinator` shed stages on the live `UnifiedGraphHost` and disarm with `.processingOverload`; S7c adds the attention item, Transport card and History event | S9 part 7 (graduation, with `e23.idle-render`) | FC (E23) |
| `e8.routing-matrix`, `e8.lab-routed-ways`, `e10.mixed-phase-correction`, `e11.measurement-suite`, `e12.guided-setup`, `e13.byo-import`, `e25.outputs-and-speakers`, `e27.eq-safety` | E8, E10, E11, E12, E13, E25, E27 | removed (before this policy, at epic ship) | n/a | done |

Owner decisions, 11 Nov 2026: (1) the four live-output E4 flags may graduate (Turn On available in release builds,
still behind `LiveTreatmentArm` and the written authorisation path; the user must enable it). (2) A bench-only gap may
be closed as "moved to E22" only against a matching unchecked E22 item; software gaps never move.

## Audit of completed and partly completed epics (11 Nov 2026)

Read against AGENTS.md section 12. "Reachable" means a production reader of the flag and a UI path. No open-question
gap blocks any epic except where stated. Bench or owner acceptance moves to E22 (`docs/PROGRAM_PLAN.md`); a bench-only
gap may then be closed as "moved to E22" once E22 holds a matching unchecked item.

| Epic | Flag | State | Blockers to graduation |
| --- | --- | --- | --- |
| E4 | `e4.engine-lease`, `e4.adaptive-tonal-live`, `e4.earned-cap`, `e4.feedforward-live` | Graduated 11 Nov 2026 (S32): Turn On available, never armed | none |
| E4 | `e4.noise-survey`, `e4.conversation-unmasking`, `e4.overnight` | Graduated 11 Nov 2026 (S32) | none |
| E4 | `e4.virtual-microphone`, `e4.head-position-camera`, `e4.zones` | Graduated 11 Nov 2026 (G16): ear survey, camera follow and zone chooser wired, adaptive worker uses the ear error (G18); available, never armed | none |
| E7 | `e7.rate-adapt` | Graduated in S5 (15 Nov 2026): S1 and S4 ship without a flag; S2 asset resampling and S3 per-rate plug-in bypass read it; bench lines move to E22 | none; flag removal is FC (E7) |
| E9 | `e9.long-fir`, `e9.output-protection` | Graduated in S8 (13 Nov 2026); Outputs UI, headroom assistant, active-speaker failsafe and the 262,144-tap program FIR reachable | Bench gaps G18, G25, G26, G27 and the S1 to S10b bench lines move to E22; flag removal is FC (E9) |
| E13 | `e13.headphones` | S3, S4, S7 reachable behind the flag; S5 not built | S5; software gaps G7, G9, G10, G12; bench gaps G2 to G6, G8, G11 move to E22; S8 reworded |
| E15 | `e15.follow-output` | Graduated in S4 (25 Nov 2026): Follow macOS output (mode still defaults to fixed), bindings, notifications, wireless defaults; available, never arms anything | Bench gaps G1, G5, G11, G12, G19, G20 move to E22; G13 is E30; flag removal is FC (E15) |
| E17, E21 | planned flags | Nothing built | Whole epics; ship slices reworded |
| E19 | `e19.mimo-treatment` | Graduated in S11 (14 Nov 2026): designer, unrouted and routed stages, safety layer, verifier, permit path and Room Treatment screen reachable; available, never armed | Bench gaps G3, G6, G10, G15, G16, G43, G45 and the G32 treated repeat move to E22; no permit exists before E22 |
| E20 | `e20.parallel-render`, `e20.multirate` (graduated, E20 ship; multirate has no reader) | S6: flag in code, worker pool and policy wired in all three transports (dark); core parallel API from S5 | S6 to S10; S10 and G1 reworded (graduate before the bench, remove in FC) |
| E26 | `e26.sub-aware-anc` | On by default, 36 `[~]` items | G13, G14, G33, G35, G39, G40 software gaps; bench gaps G10, G11, G19, G23, G24, G28, G30 move to E22; G18 is post-v1 |
| E28 | `e28.dynamics-extras` | Graduated in S8 (11 Nov 2026); every extra reachable on the Dynamics page and published for stereo, N-channel, routed and binaural graphs | Owner listen and bench gaps move to E22; flag removal is FC (E28) |
| E29 | `e29.room-model` | S1 to S7, graduated in S9 | none (S8 optional, not built) |
| E8, E10, E11, E12, E25, E27 | removed | Flags gone before this policy; audited by the 6 Nov programme audit | none |

Flag-removal-at-ship slices found and reworded to "graduate" in this PR: E7 S5, E13 S8, E15 S4, E17 S5, E19 S11,
E20 S10, E21 S14, E26 S7, E28 S8, E29 S9, and E4's S30 ship note. Epics whose completion depended on owner
acceptance or the bench before the flag could go: E4 (S30 bench), E19 (E22 bench before ship), E20 (E22 bench before
removal), E26 (E22 sub checks), E28 (owner listen), E9 ("owner enables"), E13 (G8 bench). The acceptance part moves to
E22; the software part graduates.

## Flag details

| id | epic | gates |
| --- | --- | --- |
| `e4.adaptive-tonal-live` | E4 | Live adaptive tonal canceller and the supervised microphone-move re-solve; still needs the per-feature arm switch (S18b) |
| `e4.earned-cap` | E4 | Anti-noise cap earned in 3 dB steps from -40 to -18 dBFS per binding (S20); needs `e4.adaptive-tonal-live` |
| `e4.feedforward-live` | E4 | Live feed-forward cancellation (S22); S22b1 gates only the speaker-drive recording for the echo model; off means nothing sets the demand |
| `e4.conversation-unmasking` | E4 | Conversation Focus unmasking by SII per-band music cuts and syllable-rate speech detection (S30); ambient compensation only, no ANC output |
| `e4.virtual-microphone` | E4 | Tonal virtual microphone at the ears: monitor-to-ear ratio survey and effective secondary path (S26a); offline maths, no output |
| `e4.zones` | E4 | Choose the quiet zone: fixed seat, follow, or two zones with the 2 x 2 per-tone core and zone mode in the earned-cap binding (S27); offline maths, no output |
| `e4.overnight` | E4 | Overnight Quiet Zone runs: keep the Mac awake while armed (power assertion, S29) and the 10-minute thermal mean; type only, nothing arms it |
| `e26.sub-aware-anc` | E26 | On by default, including release builds (owner decision, E26 S7). Sub-aware Quiet Zone: bass-path records and readiness replace the blanket subwoofer refusal (S1 so far: mono bass on the pair no longer counts as a sub). The undeclared-receiver refusal and its declaration picker are always on |
| `e9.long-fir` | E9 | On by default (graduated, E9 S8). Graph FIRs (program, room, speaker IR, driver) of up to 262,144 taps on the non-uniform engine (`firScheme` 1) at the same 256-frame latency; Swift lifts the 32,768 eligibility and lane-plan limits. Read once at launch (takes effect on relaunch). Off (`-NotchSixtyFeatures -e9.long-fir`): 32,768 and the kernel fallback above it, unchanged |
| `e9.output-protection` | E9 | On by default (graduated, E9 S8). Every graph output is protected: sub lanes get their own PROTECTION stage with the program settings, an Advanced "Independent per output" switch gives every program lane its own stage, and an always-on hard limit (-1 dBFS, no look-ahead, zero latency) closes every output, routed outputs included; the headroom assistant (Apply, Undo) and the active-speaker failsafe (setup gate, launch banner, default-output listener) belong to it. Read once at launch (takes effect on relaunch). Off (`-NotchSixtyFeatures -e9.output-protection`): the graph is bit-identical to before |
| `e13.headphones` | E13 | Off by default. Guided personal BRIR capture in Headphones (S7): in-ear microphones, speaker passes at 1, 3 or 5 head yaws, optional headphone compensation, quality-gated passes and a review before saving. S3 to S5 (live tuning, long BRIRs, interpolation) and the elevation capture of S8 join this flag. Graduated by E13 S8 (default on; `-NotchSixtyFeatures -e13.headphones` switches it off). Off: no capture button |
| `e13.headphones-page` | E13 | On by default (graduated, E13 S13; `-NotchSixtyFeatures -e13.headphones-page` switches it off). Headphones page clean-up (S9): one target (the Device Correction Target picker is gone), bass and treble target shaping, one import in Fit and apply (both JSON formats; the EQ Proposal and local model library cards are gone), Auto headroom, the fit drawn, crossfeed Custom controls and plain wording. S10 to S12 (headphone list, generated generic HRTF, compare) join it; graduated by S13. Off: the page as E13 S8 shipped it |
| `e8.active-commissioning` | E8 | On by default (graduated, E8 S16 part 6; `-NotchSixtyFeatures -e8.active-commissioning` switches it off). Active-speaker commissioning (S12 to S16). S12: a driver role per way (subwoofer, woofer, midrange, tweeter, full range) with a lowest safe frequency; a tweeter or midrange way with no high-pass, one below that frequency or a first-order one under twice it is an error and a live edit that breaks it is refused. S13 to S16 join it; graduated by S16. Off: routing as today. Available, never armed |
| `e8.drift-meter` | E8 | Off by default. A read-only card of each output device's clock rate against the reference device (ppm, green under 50, amber to 200, red above), polled about once a second on the main actor; raw clock offset as Core Audio reports it, not post-compensation. Changes no audio |
| `e35.speaker-3d` | E35 | Graduated (on by default, S3, 7 Dec 2026; `-NotchSixtyFeatures -e35.speaker-3d` switches it off). 3D sound from two speakers: a crosstalk canceller designed by constant-beta regularised inversion from a free-field two-point-source model or from in-ear measured responses, on its own Playback page, with surround from two speakers for 5.1 and 7.1 sources and Compare blind. No microphone in the loop while playing; nothing is armed. Off: the app is as before. Removed in FC (E35) |
| `e38.moving-mic-average` | E38 | Graduated (on by default, E38 S3). Moving-mic spatial averaging: periodic band pink noise on one speaker while the microphone moves around the listening area, power-averaged into a magnitude-only library record (S2); S3 makes a moving-mic pair a room-correction magnitude source above the sub split. Active-crossover layouts play the noise through the running graph with room correction and the user EQ bypassed for the take. Off: no "Moving-mic average" entry. Removed in FC (E38) |
| `e38.silence-when-off` | E38 | Graduated (E38 S9 part 2, 14 Dec 2026; on by default, off with `-NotchSixtyFeatures -e38.silence-when-off`). Added off in E38 S8. Silence the Mac when processing is off: a Settings switch (on by default) and, while processing is off, a muted device-scoped process tap on the output the session taps, so other apps play silence instead of unprocessed audio at the device's level; one `ProcessingOffPolicy` for every input path (the E36 driver path follows in E36 S8). Processing-off status on the Dashboard, menu bar panel, tray icon and Settings; app volume greyed while off. With an active-crossover output map on the tap path, turning the switch off asks first (G123). Off: no switch, no status, volume and icon as before. Removed in FC (E38) |
| `e38.timing-only-correction` | E38 | Graduated (on by default, S5, 6 Dec 2026). Timing-only room correction: the multi-seat excess-phase correction with the level correction at 0 dB, deployed as an all-pass FIR in the room lanes after the user's EQ, Music 50 ms only (refused rather than video), chosen with "Correct" on the guided "Correct the room" step. Off: no timing-only choice. Removed in FC (E38) |
| `e38.page-timing-correction` | E38 | Graduated (on by default, S7, 7 Dec 2026). Timing correction on the Room Correction page: the design kind and lane designs from the retained positions' impulse responses, installed as `lanes`, chosen with "Correct" on the design card. Off: the page designs level only. Removed in FC (E38) |
| `e38.crossover-suggest` | E38 | Graduated (on by default, S12, 7 Dec 2026). Suggested crossover frequency: "Suggested: 90 Hz (2.1 dB; now 3.4 dB). Use" on the guided Bass step, the Speakers page and the routing editor, from the S11 core; the Bass step passes the real crossover family and order to the optimiser. Off: no lines, optimiser keeps its default LR4 split. Removed in FC (E38) |
| `e38.dynamics-restore` | E38 | Graduated in E38 S20 (on by default; the module stays off until the user switches it on). The Transients & Contrast module, listed before the Limiter: Attacks (Soften below 0, Punch above 0) and Contrast, with a per-band lift meter, the average lift and the Contrast gain; Advanced holds Range, the Contrast reference, stereo link, band amounts and crossover frequencies. The translator adds the `DYN_RESTORE_HPR` stage (about 120 ms of latency, only while the module is on and the separation engine may play). Off: no module and the graph is as before. Removed in FC (E38) |
| `e38.restore-separation` | E38 | Graduated in E38 S20. With `e38.dynamics-restore` on, the Transients & Contrast card drives the separation engine: about 120 ms of delay (included in the lip-sync total), music only (off in Video mode, with the low-latency profile, or above 8 channels at 384 kHz, each with the reason on the card), and the Music-only crossover budget becomes 250 ms less that latency. Off: the module publishes no stage (the gain engine is retired, graph ABI v65). Removed in FC (E38) |
| `e38.vu-faceplate` | E38 | Graduated in E38 S26. The Dashboard VU meter housing is about 1,150 pt wide with a left wing (vertical master volume fader, mute) and a right wing (integrated LUFS, true peak, headroom, DSP, Limit and Clip lamps); below that width the wings move under the meters. Off: the centred meter panel. Removed in FC (E38) |
| `e38.dynamics-modes` | E38 | Graduated in E38 S33 (on by default; available, nothing armed). The Compressor card gets a Mode control (Downward, Upward: the quiet side of the threshold is lifted toward it at the ratio, capped at Max Boost and faded out below the Floor; each mode keeps its own settings; Auto Makeup is off in upward; Topology is feed-forward only), a Lift readout and the upward curve; Mix moves to the main view with the parallel-compression help; the Expander card gets a Preset menu. The translator always sends the 20-value compressor block (graph ABI v66). Off (`-NotchSixtyFeatures -e38.dynamics-modes`): today's 16-value block, Mix in Extras, no Mode control, no preset menu. Removed in FC (E38) |
| `e38.measure-with-music` | E38 | Graduated in E38 S39 (on by default; available, nothing armed). Off (`-NotchSixtyFeatures -e38.measure-with-music`): no "Measure with music..." button. On: the button opens a sheet (source, start point, length, speaker); the take plays at the room sweep's RMS level with a 3 s silent pre-roll, the core estimator (measure v30/v31) runs off the main actor, the plot shades low-confidence ranges, and Save stores a `.music` record. Nothing is armed. S39 adds the Q49 rule: a music measurement feeds Room Correction only when its confident ranges cover at least 90% of 30 Hz to 20 kHz (capped at 0.45 of the rate), with a named refusal; low-confidence ranges are shaded in the library overlay and the Analysis tab, and REW, FRD and ZMA exports carry the confident ranges. These rules follow the `.music` record, so a record already saved keeps them with the flag off; every other record is unchanged. |
| `e38.imd` | E38 | Off in S35: the series is unchanged. On: each step's first repeat adds an SMPTE pair (60 Hz + 7 kHz, 4:1) and a DFD pair (19 + 20 kHz) after the multitone at the step's own peak (cap and protection refusal unchanged); the card adds IMD and DFD columns and a plot. Reported, never a stop. Nothing is armed. |
| `e38.crossover-phase-modes` | E38 | Graduated (on by default, E38 S10 part 2, 8 Dec 2026). Crossover phase modes for bass management: a picker (minimum phase, linear phase, phase-compensated Full) with each choice's latency at the current rate, a latency budget (Standard 100 ms; Music only up to 250 ms, offered while Video mode is off), and a per-system Video mode that, like the low-latency profile, plays minimum phase and keeps the choice. A mode over the budget is disabled with the figure it needs. The `BASS_MGMT` phase trailer carries taps designed off the main actor for each device rate. Routed speakers: each filtered way's DRIVER_FIR carries the speaker's shared all-pass C (Phase compensated in the routing editor). Off (`-NotchSixtyFeatures -e38.crossover-phase-modes`): no picker, graph as before. Removed in FC (E38) |
| `e30.everyday` | E30 | On by default (graduated in E30 S7 part 4, 24 Dec 2026; built from S1, 11 Dec 2026). Playback Adaptation gets its own Playback-group page straight after Dynamics (mode, Strength, Maximum lift, guided quiet baseline, status, compare, undo) and Active Acoustics links to it. The guided baseline listens for 3 s with playback paused or the app stopped and stores the level and band spectrum with the microphone; another microphone asks for a new baseline. S5 adds the Settings Volume card (maximum level, volume per Playback System), the software-volume lock while the output is the macOS default, its launch banner and Quit warning, and lets the System Volume contour follow the device volume. S6 and S7 part 1: the Dashboard warns about a device above 384 kHz and offers a supported rate; its rate picker leaves out rates another device of the setup cannot run, and a chosen rate fades out and back in; none of it arms anything. Off: Playback Adaptation stays on Active Acoustics with the one-click baseline and the volume behaves as before. Also: correction strength, the correction's age and reminder, and the calibrated level at the seat. Removed in FC (E30) |
| `e39.multi-dac` | E39 | On by default (graduated, E39 S8; available, never armed; `-NotchSixtyFeatures -e39.multi-dac` switches it off). Multi-DAC output groups: one output built from up to eight physical devices with one clock leader; every page sees one N-channel output. S1 adds the model only (stored arrangements decode as a group of one, the compiler routes a group so a two-channel DAC plus a second device can carry a sub, the common-rate resolver never resamples, legacy `outputRouting` is migrated into group plus routing in memory). Later slices add the group transport, the Output Routing page (with each device's sample format, which leaves the Dashboard), Full setup, group measurement and the health lights. Off: the Dashboard keeps its format menu, the compiler refuses a multi-device arrangement and today's single-device setup, legacy routing editor and E37 behaviour are unchanged. Removed in FC (E39) |
| `e10.seat-presets` | E10 | On by default (graduated, E10 S11 part 2, 23 Dec 2026; available, never armed; `-NotchSixtyFeatures -e10.seat-presets` switches it off). Named seat weightings on the Room Correction page: save the current Include and Weight settings under a name, designed once from the stored measurements, and play one or another through the verified deploy without measuring again; an out-of-date preset is marked and refused; the Dashboard names the active one. Off: no card, stored presets are kept but not read, and strength changes, snapshots and undo are as before. Removed in FC (E10) |
| `e11.distortion-vs-level` | E11 | Off (E11 S12). Distortion and compression against level: an on-axis Speaker Lab series of stepped sweeps from -30 dBFS in 6 dB steps, never above -6 dBFS peak, each with a seeded multitone on its first repeat; the series stops at 3 % THD or 1 dB compression (the two-level comparison against the lowest step) and refuses any step above the output protection ceiling. The results card shows THD per level, compression per band, multitone distortion and noise, and the clean level, which the user may accept as the output protection ceiling. Off: no series option and no card. Removed in FC (E11) |
| `e14.upmixer` | E14 | Graduated (S4, #917): on by default, the per-system upmix setting still off until the user turns it on. Stereo-to-surround upmixer: the correlation-mask upmix (expired Avendano-Jot method, level-only panning) spreads a stereo source over a wider speaker layout, and any real signal on a non-front lane crossfades to pass-through over one latency (20-24 ms). Added by the builder only with the system upmix setting on, class A, a layout wider than the front pair, and never while measuring, in Virtual Speakers or on headphones. Below an output buffer of 128 frames at 176.4/192 kHz or 256 at 352.8/384 kHz the N-channel session holds the stage back and the page says why (G7). The Upmixer page (S3) sets it. Off: no UPMIX stage, the graph is as before. Removed in FC (E14) |
| `e23.idle-render` | E23 | On by default (graduated). The engine skips whole blocks of exact digital silence once every tail has decayed and nothing needs the signal (generator, ANC, MIMO, probe feed, AU rack, a rebuild); a bound ANC lane feed holds it off. Read once at launch. Off: every block renders. Removed in FC (E23) |
| `e37.clock-sync` | E37 | Graduated (S6, 8 Dec 2026): on by default; `-NotchSixtyFeatures -e37.clock-sync` switches it off. Multi-DAC clock following: one master device runs the graph and each satellite device reads a ring through an adaptive resampler locked to the master. S2 adds the satellite output path for a multi-device route when the selected output is the reference device. Off: today's aggregate device. Removed in FC (E37) |
| `e31.signal-path` | E31 | Graduated (S7 part 4, 22 Dec 2026): on by default; `-NotchSixtyFeatures -e31.signal-path` switches it off. Signal path and history: the Playback > Signal path page (each stage's rate, bit depth, latency, gain and headroom, the total added delay and a bit-exact badge), undo and redo (Cmd-Z, Shift-Cmd-Z) on every page that edits sound or setup (S4: Headphones, Plug-ins, Room Correction and Speakers & Room), lip-sync, and configuration snapshots with A/B. S1 adds the model and the core latency query only; S2 adds the Signal path page (the first reader). S7 part 3: peak margins at five points and the undo refusal message. It arms nothing. Off: no Signal path page and today's pages. Removed in FC (E31) |
| `e19.mimo-treatment` | E19 | On by default (graduated, E19 S11; `-NotchSixtyFeatures -e19.mimo-treatment` switches it off). MIMO room treatment: Room Treatment screen, designer, unrouted and routed stage, safety layer, verifier. Available, never armed: no permit exists before the E22 qualification, and the arm switch and written authorisation path are unchanged. Off: today's code paths, UI and routing refusal |
| `e28.dynamics-extras` | E28 | On by default (graduated, E28 S8). Compressor mix, link, peak/RMS detector, listen and lookahead; expander hold, knee, RMS, sidechain high-pass, link and listen; multiband auto-release, bypass, solo, listen, detector, lookahead and the band-pass split, all on the Dynamics page. On: the stage blocks widen to 16, 13 and 44 values and lookahead frames add to the graph latency (A/V-sync, routing total, hand-over check). Off (`-NotchSixtyFeatures -e28.dynamics-extras`): the 10, 6 and 29 value blocks, bit-identical to before |
| `e29.room-model` | E29 | Graduated at E29 ship (on by default; `-NotchSixtyFeatures -e29.room-model` switches it off). The shared room position model: S1 is a read-only index over room-correction positions, the measurement library, combined ANC path records and the head survey (no UI yet); the seat map, music-at-seat and consumer adoption follow. Off: every feature reads its own records exactly as today |
| `e7.rate-adapt` | E7 | On by default (graduated). A speaker impulse response that carries a rate, and a SOFA HRTF in the research workspace, are resampled to the output device rate (cached per rate, original kept) and the row says "Resampled from X kHz". Off (`-NotchSixtyFeatures -e7.rate-adapt`): a rate mismatch refuses as before. Read where the engine builds the Speaker IR program and in the two rows |
| `e20.parallel-render` | E20 | On by default (graduated, E20 ship). Up to three extra realtime worker threads in the output device's Audio Workgroup render the non-uniform FIR lanes in parallel (needs `e9.long-fir`); Swift picks the worker count from the graph's estimated load. Read once at launch. `-NotchSixtyFeatures -e20.parallel-render` turns it off: no worker thread exists, the audio thread renders alone |
| `e20.multirate` | E20 | On by default (graduated, E20 ship), no reader: the multirate low-frequency slices (S7, S8) were skipped on the measured entry rule, so the flag changes nothing. Removed in FC (E20) |
| `e33.page-enhancements` | E33 | Graduated: on by default, off with `-NotchSixtyFeatures -e33.page-enhancements`. Equalizer page: band list and two-column editor, dynamic range hint, moved-to-fit note, sectioned filter picker; later slices add Dynamics, Meters, Plugins and engine changes. Off: today's pages. Removed in FC (E33) |
| `e32.dynamics-sound` | E32 | On by default (graduated, E32 S6). Dynamics: the limiter's attack never exceeds its look-ahead (a note shows when it applies), the expander's Attack opens and Release closes, and the true-peak factor follows the device rate (4x at 44.1 and 48 kHz, 2x at 88.2 and 96, 1x from 176.4 kHz) with the reported latency. Off (`-NotchSixtyFeatures -e32.dynamics-sound`): stages render as before. Removed in FC (E32) |
| `e15.follow-output` | E15 | On by default (graduated, E15 S4). Opt-in Follow macOS output, switched in Settings or the Playback System menu: the mode itself still defaults to fixed, so the selected output stays authoritative until the user turns it on. Also linked headphone entries, wireless defaults and refusals, and the source-rate probe. Off (`-NotchSixtyFeatures -e15.follow-output`): the mode is forced to fixed, no default-output listener is installed, none of those appear. Removed in FC (E15) |
| `e12.dashboard-remote` | E12 | Off by default. The Dashboard becomes the status page: link cards, health strip, attention area, now-playing line; everyday controls leave it (the menu bar panel gets them in S13). Off: today's Dashboard. Removed in FC (E12) |
| `e12.blind-listening` | E12 | On by default (graduated, E12 S28b2, 26 Nov 2026; available, never armed). Blind Listening: one comparison service (level-matched, fixed switch time, restore on every exit) behind the setup sheet's test and the Blind Listening page (S27, S28); system-profile sides, "Everything off", and room correction and bass in the approximate level match (S28b2). Off (`-NotchSixtyFeatures -e12.blind-listening`): the page and the setup sheet are as they are today. Removed in FC (E12) |
| `e19.self-qualification` | E19 | On by default (graduated, E19 S12c-ui-c; `-NotchSixtyFeatures -e19.self-qualification` switches it off). MIMO room treatment self-qualification: the evidence record and evaluator (SQ1 to SQ4, SQ7), the self-qualified permit basis, the probe arm (`MIMOGraphTreatment+Probe.swift`), the probe stimulus feed and capturer, and the guided steps on Active Acoustics > Room Treatment. Available, never armed: a permit never arms, and the arm switch and written authorisation path are unchanged; no engine baseline exists before the E22 qualification, so production issues no ticket or permit. Off: today's permit path exactly. Removed in FC (E19) |
| `e12.simple-expert-modes` | E12 | Graduated (E12 S31b, 30 Nov 2026). Inert since E38 I11 (owner, 11 Dec 2026): simple mode is withdrawn and no code reads the flag; on or off, everyone gets the full app. Stays in `FeatureFlag.all` until FC removes it. Removed in FC (E12) |
| `e12.setup-flow` | E12 | On by default, graduated (E12 S31b, 30 Nov 2026; `-NotchSixtyFeatures -e12.setup-flow` switches it off). Guided setup improvements: S10 quick path (Output, Microphone and level, one seat, alignment, bass, correction, Verify, Save), then S11 verdicts and S29-S31 shell, graphs and level runs. Off: guided setup is as it is today. Swift only. Removed in FC (E12) |
| `e12.settings-page` | E12 | Off by default. Settings window: S23 five tabs (General, Volume, Privacy, Data, About), About with licences, privacy statement and help, page-display reset, and the developer switch hidden in release builds; S24-S25 resume, permissions, backup, reset. Off: the Settings window is as it is today. Removed in FC (E12) |
| `e12.system-pages` | E12 | On by default, graduated (E12 S18 part 5, 30 Nov 2026; `-NotchSixtyFeatures -e12.system-pages` switches it off). System pages: Overview checklist and out-of-date notice, Speakers owner page, calibration summary, one Measure tab and plain wording. Swift only. Removed in FC (E12) |
| `e16.automation` | E16 | On by default, graduated (E16 S6, 29 Nov 2026); available, never armed. Automation and remote, tier 1: S1 is `ControlService` (one command path, never arms or selects an output), the App Intents (compiled in always, refuse with "Not available in this build" while off, Spotlight and Siri phrases from S6) and the remote panel's Bypass, room correction and Playback System controls; later slices add hotkeys, media-key additions and the widget. Off: intents refuse, today's remote. Removed in FC (E16) |
| `e16.local-api` | E16 | On by default, graduated (E16 S6, 29 Nov 2026); the API switch itself stays off. Local API, tier 2 (S4, S5), switchable alone with `-NotchSixtyFeatures -e16.local-api`. S4 reads it: the API listener and the Settings > Shortcuts > Local API card. Graduating never turns the API on. Removed in FC (E16) |
| `e17.export` | E17 | Off by default. Filter export (S2): Export > Filters sheet writing a WAV convolution set or an Equalizer APO folder from the running graph; S2b adds crossfeed and binaural, S3 miniDSP. Swift only. Off: the Export menu is unchanged. Removed in FC (E17) |
| `e17.dither` | E17 | Off by default. Output dither (S4): TPDF dither to the device word when its output stream is a signed integer of 16 bits or fewer; no user control. Swift only. Off: no DITHER stage, spec unchanged. Removed in FC (E17) |
| `e12.active-acoustics-page` | E12 | On by default, graduated (E12 S22, 1 Dec 2026; `-NotchSixtyFeatures -e12.active-acoustics-page` switches it off). Available, never armed. Active Acoustics page: S19 one Quiet Zone card (setup list, where to quiet, Arm and Feed-forward switches, Ready or Not ready, Advanced disclosure), then S20-S22. Off: the page is as it is today. Never arms anything. Removed in FC (E12) |
| `e34.design-language` | E34 | On by default (graduated, E34 S7; `-NotchSixtyFeatures -e34.design-language` switches it off). The app-wide design language: macOS 27 Liquid Glass rules (`docs/DESIGN_LANGUAGE.md`), the shared values and components, sidebar groups, states, dialogs, menus and accessibility settings. Off: today's look. Removed in FC (E34) |
| `e23.overload-step-down` | E23 | On by default (graduated). When the engine misses its render deadline (late blocks in 2 of 3 one-second polls), Swift disarms an armed live ANC or MIMO treatment (disarm only, never arm), then sheds optional stages in a fixed order through the core's live shed switch: analysis and meters, then denoiser and multiband, then de-esser, stereo image, crosstalk and crossfeed (`OverloadStepDownPolicy`). No rebuild and no latency change; nothing returns until Restore all. Off: the core still counts late blocks (diagnostics only); nothing is shed or disarmed for overload. Removed in FC (E23) |
| `e21.core-designers` | E21 | Graduated (on by default; `-NotchSixtyFeatures -e21.core-designers` switches it off). Room-measurement analysis (direct arrival, window, response grid) and the EQ program analyser's spectrum bands run in the portable core instead of Swift and vDSP; later E21 slices add the designers. Off: the Swift path. Removed in FC (E21) |
| `e22.bench-kit` | E22 | Off by default. The Hardware Acceptance workspace lists the bench check catalogue (`BenchCheckCatalogue.json`) beside H01-H08, filters it by hardware class and slice, records results and exports the campaign JSON. Needs the developer tools. Off: H01-H08 only. Removed in FC (E22) |
| `e36.virtual-driver` | E36 | Off by default. The optional virtual audio driver as a second input path beside the process tap. S1 adds only the input-source seam (`CaptureSource`, `HALPropertyStore`) and the `switchingInput` and `waitingForInputDevice` lifecycle states; no user-visible change yet. The process tap stays the default and the app works without the driver. Off: today's sessions. Removed in FC (E36) |

## Developer menu in release builds (E12 S23)

With `e12.settings-page` on, release builds do not offer "Show developer tools" in Settings and ignore a stored "on"
value from an older build. The Developer menu (Hardware Acceptance, Acoustic Research) appears only when the app is
launched with `-NotchSixtyDeveloperTools`. Debug builds keep the switch. With the flag off, the stored switch decides
in every build, as before.
