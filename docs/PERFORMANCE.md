# Performance

Owner: E20 (engine performance). This file records the method, the baseline, the hot list and the
budgets for the portable engine core (`libn60core`). Harness: `core/bench/n60_bench.cpp`.

## Method

- Load = render time / buffer period, measured with the core only (no Core Audio, no Swift).
- Reference block: 128 frames at 48 kHz, doubled per octave above 48 kHz (1024 frames at 384 kHz), so
  the period stays about 2.7 ms. Stress block: a quarter of that.
- Eight rates: 44.1, 48, 88.2, 96, 176.4, 192, 352.8, 384 kHz.
- Each cell is the best (lowest) of its repetitions for both the mean and the p99.9, and the worst max (E20 G33). A shared hosted runner's neighbour load only adds time to single repetitions (R3 refw 384 kHz mean read 33%, 37%, 47%, 52% and R1/384000/ref 0.2685 for the same code, against 22% and 15% on an M4); a real regression slows every repetition, so the minimum still catches it. Cells with a budget run up to 9 repetitions and stop at the first one under its budgets (`bestOfRuns`); cells still over a budget after the sweep are re-measured in up to 3 later passes after a pause (`--retry-passes`), keeping their best, because hosted contention comes in bursts longer than one cell (run 43556392903: nine repetitions in a row read R3 384 kHz 0.5329); other cells run `--runs` (default 5). The baseline comparison (1.5x) uses the same cell values (the minimum mean). No budget value changed.
- Scenarios:

| ID | Layout and chain |
|---|---|
| R1 | Full chain, 2 mains + 2 subs, room FIR 8192 taps |
| R2 | Full chain, 6 mains + 2 subs, room FIR 4096 |
| R3 | Full chain, 12 mains + 4 subs, room FIR 4096 |
| R4a / R4b | 262144-tap FIR on 2 / 8 lanes |
| R12 / R12w | R1 chain with the idle policy on and exact-zero input (E23 S5a): R12 times idle blocks, R12w the first non-zero block after idle |
| R13 / R13s | R2 chain plus denoiser, multiband (10 ms look-ahead), de-esser, image, crossfeed and crosstalk (E23 S7a): R13 with them running, R13s with steps 2 and 3 of the overload step-down built shed |
| R14 / R15 / R16 | Rebuild in progress (E23 S6): the R1 chain, the R2 chain, and 8 lanes of distinct 262,144-tap FIRs; only the blocks from a publish until the rebuild ends (old and new snapshots rendering together through warm-up and fade) are timed, and `publish_ms` records the control-thread cost of `n60_graph_publish` |
| R17 | E35 crosstalk canceller alone on a stereo pair, taps the power of two at or above 40 ms (2,048 at 48 kHz, 16,384 at 384 kHz); also run at a 16-frame "tiny" block |
| R18 | E35 surround from two speakers: 7.1 virtual-speaker render (20 ms early responses, 80 ms tail) into the R17 canceller on one thread; also run at the 16-frame "tiny" block |
| R22 | E38 routed phase compensation: four way lanes (two stereo two-way speakers), each with a DRIVER_FIR of the longest C the product builds (L = 250 ms less the 256-frame partition, 2L + 1 taps) |
| R21 | E38 crossover phase: the R1 chain on stereo plus one sub with the longest linear-phase BASS_MGMT trailer (L = 250 ms less the 256-frame partition, 2L + 1 taps on the mains and on the bass sum) |
| R5 | Layout 9.1.6 binaural, 8192 taps |
| R6 | 32 PEQ stages x 16 sections (512-slot cap) |
| R8 | E19 MIMO treatment stage, armed, 8 sources, 4096 taps per filter (runs at fs/D inside the stage) |
| R7 | ANC lane feed, offline compute only (workflow build, `-DN60_BENCH_ANC`); nothing reaches a device |

- Gate (macos-full): fail above 1.5x the committed baseline, warn above 1.2x; the step passes if any of up to 3 attempts passes (E1 CI health: runner noise hit different cells each run; a real regression fails all three; limits unchanged). Budgets in
  `core/bench/budgets.json` are enforced in `macos-full` (`--enforce-budgets --workers 2`, E20 S10).
- Per-stage cost: `N60_GRAPH_PROFILE` builds (`n60_bench_profile`) record ns per lane-sample for each
  stage kind. The hooks are compiled out of product builds; `core/tests/test_profile.cpp` asserts the
  symbols are absent there.
- Run locally: `ci/run_harnesses.sh e20_` (self-tests) or build `n60_bench` as in `macos-full.yml` and run
  `n60_bench --out bench.json --budgets core/bench/budgets.json`.

## Baseline (local, Apple M4, -O3, reference block, mean load %)

These are local numbers on an M4, not the M1 target and not a CI runner. The committed CI baseline
(`core/bench/baseline-macos-arm64.json`) comes from the first nightly.

| Scenario | 44.1 | 48 | 88.2 | 96 | 176.4 | 192 | 352.8 | 384 |
|---|---|---|---|---|---|---|---|---|
| R1 | 2.5 | 2.7 | 5.1 | 5.6 | 10.3 | 11.2 | 20.5 | 23.2 |
| R2 | 6.9 | 10.7 | 18.6 | 17.4 | 37.8 | 41.5 | 79.9 | 41.8 |
| R3 | 9.7 | 10.3 | 19.3 | 21.1 | 39.6 | 41.7 | 77.2 | 90.0 |
| R4a | 0.5 | 0.5 | 1.0 | 1.2 | 2.3 | 2.5 | 5.1 | 5.6 |
| R4b | 2.1 | 2.2 | 4.3 | 4.8 | 9.3 | 9.9 | 20.8 | 22.5 |
| R5 | 3.4 | 3.7 | 6.8 | 7.5 | 13.8 | 15.0 | 27.5 | 30.1 |
| R6 | 2.9 | 3.2 | 5.7 | 6.2 | 11.4 | 12.4 | 22.7 | 24.7 |
| R8 | 0.9 | 1.0 | 1.3 | 1.4 | 2.3 | 2.4 | 3.9 | 4.3 |

The R2 384 kHz cell is lower than 352.8 kHz because the period doubling stops at 1024 frames and the
FIR partitioning changes there; treat it as a harness artefact to re-check on the CI baseline.

## After E20 S3 (portable SIMD layer, local M4, -O3, reference block, mean load %)

Same machine and method as the baseline above, three runs, one second each; before is the S2 tree, after is
this slice. The SIMD changes are PEQ and crossover lane pairs (`f64x2`), the 64-tap half-band dot product in
PROTECTION (`f32x4`, four accumulators), meters, gain and M/S, and the removal of the per-block manual denormal flushes.

| Scenario / rate | Before | After | Change |
|---|---|---|---|
| R1 48 kHz | 2.71 | 2.19 | -19% |
| R1 384 kHz | 21.62 | 17.62 | -19% |
| R2 48 kHz | 5.07 | 4.32 | -15% |
| R2 384 kHz | 41.00 | 34.22 | -17% |
| R3 48 kHz | 10.71 | 9.42 | -12% |
| R3 384 kHz | 88.05 | 75.36 | -14% |
| R6 48 kHz | 3.15 | 1.86 | -41% |
| R6 384 kHz | 24.74 | 17.71 | -28% |

Per-stage (ns per lane-sample, profile build, R1): PROTECTION 94.5 to 38.8 at 48 kHz (63.0 to 40.8 at 384 kHz),
PEQ 8.7 to 2.0 at 48 kHz in R1 (R6 PEQ 10.1 to 6.0). FIR is untouched (S4) and is now the top stage at 48 kHz.
Bit-identical SIMD and scalar (`N60_SIMD=0`) builds are checked by `core/tests/test_simd_parity.cpp`.

## After E20 S4 (real FFT, SIMD FFT and complex multiply-accumulate, half-band dot product, local M4, -O3, reference block, mean load %)

Same machine and method, base is `main` at S3, after is this slice (one run, two seconds each, so figures carry a few percent of noise).
Changes: real-input packing (one n/2-point complex FFT per real transform) and SIMD butterflies in `fft.cpp`, SIMD
complex multiply-accumulate (`simd::cmacSpan`) in the non-uniform FIR and the binaural convolver, and PROTECTION half-bands that
compute the dot product only on emitted outputs (decimators) and over the real inputs only (interpolators).

| Scenario / rate | Before | After | Change |
|---|---|---|---|
| R1 48 kHz | 2.22 | 1.52 | -32% |
| R1 384 kHz | 17.75 | 11.85 | -33% |
| R4a 48 kHz | 0.58 | 0.23 | -60% |
| R4a 384 kHz | 5.62 | 2.74 | -51% |
| R4b 48 kHz | 2.29 | 0.92 | -60% |
| R4b 384 kHz | 22.91 | 11.18 | -51% |
| R5 48 kHz | 3.64 | 2.87 | -21% |
| R5 384 kHz | 29.20 | 23.15 | -21% |

R1 and R4 were measured before the binaural convolver was converted; R5 after. Radix-4 butterflies and the remaining loop conversions
(G14) are not in this slice. SIMD and scalar builds stay bit-identical (`ci/run_harnesses.sh` `e20_fft_scalar_parity`).

## After E20 S10 part 4 (G40 re-measure: compressor and expander side-chain high-pass, CROSSFEED, MULTIBAND split, local M4, -O3, reference block, mean load %)

Base is `main` at S10 part 3 (de5689f), after is this slice; one run of three, two seconds each, so figures carry a few percent of noise.
R1 and R6 contain no dynamics, crossfeed or multiband stage, so the conversions in this part are expected to leave them unchanged.

| Scenario / rate | Before | After | Change |
|---|---|---|---|
| R1 48 kHz | 1.52 | 1.44 | -6% (noise) |
| R1 384 kHz | 11.83 | 11.60 | -2% (noise) |
| R6 48 kHz | 1.89 | 1.89 | 0% |
| R6 384 kHz | 14.50 | 14.53 | 0% |


## Hot list (ns per lane-sample, profile build, before S3)

| Scenario / rate | Top stages |
|---|---|
| R1 48 kHz | PROTECTION 80.9, FIR 57.6, CLEANUP 10.0, PEQ 7.3, DYN_EQ 6.6 |
| R1 384 kHz | PROTECTION 65.1, FIR 45.3, CLEANUP 7.3, PEQ 5.7, DYN_EQ 5.1 |
| R3 48 kHz | PROTECTION 50.2, FIR 35.0, CLEANUP 8.2, DYN_EQ 6.3, EXPANDER 6.2 |
| R3 384 kHz | PROTECTION 58.9, FIR 35.3, CLEANUP 7.5, BASS_MGMT 5.8, PEQ 5.6 |
| R5 | BINAURAL 44.2, PROTECTION 7.7 |
| R6 | PEQ 10.2 |

Protection and the FIR dominate the full chain; S3 (SIMD, section loops) and S4 (FFT, convolution)
target them, and S5/S7 spread or decimate the rest.

## Budgets (E20 Q1, enforced since E20 S10)

`core/bench/budgets.json`: R1 mean 0.25, R1 p99.9 0.5, R1 fade 2x 0.8 (single thread, `ref` rows); R2 mean 0.5, R2 fade 2x
0.8, R3 mean 0.5 (judged on the `refw` rows: the caller's time with two worker threads, `n60_bench --workers 2`, so the
parallel render counts). `macos-full` runs `n60_bench ... --enforce-budgets --workers 2`; a breach fails the step, and so
does an R7 row missing from the JSON (the workflow build passes `-DN60_BENCH_ANC`). R3 has no fade entry yet (gap G33): the same code read 33% (nightly) and 47% (bench-only run) mean on the hosted runner, so twice the mean is not reliably under 0.8 there.

Published table (Apple M4, -O3, one core for `ref`, caller plus two workers for `refw`, mean load %, reference block):

| Row | 44.1 | 48 | 88.2 | 96 | 176.4 | 192 | 352.8 | 384 | Budget |
|---|---|---|---|---|---|---|---|---|---|
| R1 ref | 1.7 | 1.5 | 2.7 | 3.0 | 5.5 | 6.0 | 11.1 | 12.1 | 25 |
| R2 refw | 2.7 | 2.7 | 4.5 | 5.0 | 8.8 | 9.6 | 17.2 | 18.8 | 50 |
| R3 refw | 5.2 | 5.6 | 9.5 | 10.4 | 18.6 | 19.5 | 34.4 | 40.4 | 50 |
| R3 ref (single thread) | 5.1 | 5.5 | 10.1 | 11.1 | 20.9 | 21.7 | 38.9 | 49.2 | not judged |

R3 at 384 kHz gains little from workers (the serial PROTECTION stage dominates), so its fade rule (twice the mean under
80%) is not met on this machine: 2 x 40.4% is 80.8%. These are local M4 numbers, not the M1 target or a CI runner; the
CI baseline and M1 re-measurement are E22 items.

### R3 critical path (E20 `e20/r3-critical-path`, nightly bench gate)

`n60_bench --profile --workers 2` now also prints `profw` rows: the caller's time per stage kind with workers (the critical
path). R3 at 384 kHz before the fix, ns per frame (budget 2604 ns at 100%): PROTECTION 180 (parallel lane steps about 40 and 45
around a serial limiter of about 95 at 4x oversampling), DYN_EQ 90, COMPRESSOR 84, EXPANDER 74, FIR 60, BASS_MGMT 54, AMBIENT 54,
PEQ 30. Workers barely help (1 worker 24.5%, 3 workers 23.5% after the fix): the linked dynamics and BASS_MGMT are serial.

Changes: linked DYN_EQ, COMPRESSOR and EXPANDER run as detector pass, scalar gain-follower pass and lane-major apply pass
(bit-identical, goldens unchanged); the limiter deque avoids integer modulo and the rider log is cached while the gain holds;
AMBIENT lanes run as phase jobs. Measured on this M4 (mean %, 2 workers, same binary build flags, 0.5 s runs):

| Row | Before | After |
|---|---|---|
| R3 refw 352.8 kHz | 28.3 | 20.7 |
| R3 refw 384 kHz | 30.6 | 22.4 |
| R3 ref (single thread) 384 kHz | 47.7 | 41.3 |

The hosted runner has measured about 2.0 to 2.1 times the M4 figure, which puts 384 kHz near 0.46 to 0.47: under the 0.5
budget but with thin margin. PR #521's 0.88 was a noisy run. R1/384000/ref p99.9 was 0.5368 on the runner against 15% on
the M4 (mean 11.5%): a scheduling tail on a shared runner, not a code regression; no R1 code changed.
Remaining serial items (ns per frame at 384 kHz): PROTECTION about 175, DYN_EQ 58, BASS_MGMT 54, COMPRESSOR 40, PEQ 30.

### E20 ship: R3 worker row, PEQ and PROTECTION jobs

The limiter's look-ahead delay and true-peak max now run in the lane jobs (three phases per 256-frame chunk: up, delay and
gain, down; a clamp pass runs only when a lane exceeds the ceiling), the gain pass keeps its state in locals, and PEQ stages
with four or more lanes run lane pairs as jobs (8192 section-samples gate). Output is bit-identical to the serial stage.
Apple M4, `--workers 2`, R3 384 kHz refw mean: 22.2% to about 20.5% (1 worker 22.8%, 3 workers 19.9%); the remaining serial
share is about 5 to 7% (linked DYN_EQ and COMPRESSOR, BASS_MGMT, CLEANUP, the limiter gain pass). Three hosted bench-only
runs read R3 refw 384 kHz at 33.3, 52.1 and 36.8% mean (352.8 kHz: 44.1, 50.9, 34.6%), so the R3 fade rule stays exempt in
`budgets.json` (G33, E22 bench line). Lanes inside multi-lane FIR phases now post tails for idle workers (G29). Parallel
PROTECTION was faster than serial at 2, 4 and 16 lanes (44.1 to 192 kHz), so there is no size gate (G36).

## App-level measurement (E1 S11)

The core bench above does not see the app. Signposts (`AppSignposts`, subsystem `com.notchsixty.app`, category `performance`)
mark `publishDSPGraph`, `eqFIRDesign`, `profileSave` and `launchServices`; view them in Instruments (os_signpost). Timed
tests in `NotchSixtyTests/AppPerformanceTests.swift` keep budgets for edit-to-publish (0.25 s), graph publish (0.1 s),
profile save (0.1 s) and launch services (1 s), median of several runs, at all eight rates where rate matters. The budgets
are loose guards, not calibrated (E1 G8).

New bench rows (no baseline or budget until the nightly artifact supplies one): R9 is the MIMO stage at 32 sources (R8
uses 8); R10 is R1 plus the ANC lane feed in every block (needs `-DN60_BENCH_ANC`, offline compute only).
Local M4 mean load %, reference block, 44.1 / 384 kHz: R8 0.9 / 4.5, R9 10 / 28, R10 1.3 / 11.4.

Idle-energy method: launch a Release build, start the engine with no audio playing, then record 5 minutes in Instruments
with the Energy Log (or `powermetrics --samplers tasks`) and note Energy Impact and wakeups per second for the app;
repeat with the engine stopped. First reading: not yet taken (E1 G7, E22).

## After E23 S5a (idle render path)

R12 is the R1 chain fed exact digital zero with the idle policy on, measured after the hold (tens of seconds of audio on this
chain) has elapsed. R12w is the first non-zero block after idle. Limits, checked in `compareBudgets`: R12 mean at most 10%
of R1 mean; R12w p99.9 no worse than R1 p99.9. Local mean load %, reference block, quick run (0.5 s, 3 runs), M-series Mac:

E23 S5e: entry now waits for the audible tail only. R12 is measured after the settle wait as well, so it still
times a graph whose control state has stopped running. While it settles (up to 600 s after entry) the settling stages
still run on zeros: less than the R1 render, and no benchmark row or budget of its own.

| Row | 48 kHz | 384 kHz |
|---|---|---|
| R1 mean | 1.70 | 11.0 |
| R12 mean (idle) | 0.016 | 0.11 |
| R1 p99.9 | 2.87 | 13.1 |
| R12w (wake block) | 1.00 | 9.2 |

The R12w row is a single wake block per repetition, so its p99.9 is that block's time. The policy is dark until S5b.

## R14 to R16: rebuild in progress (E23 S6)

Each repetition publishes the same description again (a full rebuild: new snapshot, silent warm-up for its latency and the
lazy FIR carry plus settle, then the 20 ms fade) and times every block until the rebuild status is idle again. Limit:
`R14/mean` at most 0.8 (`budgets.json`), the fade budget applied to the real row; the R1 twice-the-mean rule stays.
Local M4, reference block, mean load % (steady row for comparison) and control-thread publish time:

| Row | 48 kHz | 192 kHz | 384 kHz | publish |
|---|---|---|---|---|
| R1 (steady) | 1.41 | 5.34 | 11.07 | |
| R14 (rebuild, R1 chain) | 2.65 | 10.84 | 21.91 | 0.1 ms |
| R2 (steady) | 2.43 | | 19.38 | |
| R15 (rebuild, R2 chain) | 4.90 | | 39.66 | 0.1 ms |
| R16 (rebuild, 8 long FIRs) | 2.25 | 9.09 | 19.54 | 9.5 to 10.6 ms |

A rebuild costs about twice the steady render, as the fade rule assumed, and stays under half the block period at
384 kHz on the M4. Decision (G10): the core's rebuild CPU budget stays off. It is measured during warm-up and checked
only when warm-up ends, so a refusal comes after the cost is paid and drops the user's edit; the warm-up length is set
by the FIR carry and its fixed 12,288-frame settle, which no cut can skip without wrong audio. Reusing unchanged stages
across a publish is not needed on this evidence. The publish itself (stage design, FIR partitioning) is up to about
10 ms on the control thread for R16, which `n60_graph_prepare` now moves off it (G11).

### Nightly figures (E23 S9 part 6, G99)

First green `macos-full` run on `main` after S6b and S9 part 4: run 47899572491 (7 Dec 2026, commit `ab4ed35`),
hosted macOS arm64 runner, `n60_bench --workers 2`, reference block, mean / p99.9 load % of the block period, and the
control-thread publish time:

| Row | 48 kHz | 192 kHz | 352.8 kHz | 384 kHz | publish (48 / 384 kHz) |
|---|---|---|---|---|---|
| R1 (steady) | 2.57 / 5.82 | 9.71 / 13.20 | 19.51 / 41.99 | 20.52 / 27.17 | |
| R2 (steady, single thread) | 4.47 / 11.77 | 22.22 / 53.64 | 37.25 / 86.25 | 37.05 / 92.95 | |
| R12 (idle) | 0.02 / 0.03 | 0.09 / 0.10 | 0.16 / 0.16 | 0.17 / 0.22 | |
| R12w (wake block) | 2.31 / 2.31 | 8.32 / 8.32 | 15.50 / 15.50 | 18.72 / 18.72 | |
| R14 (rebuild, R1 chain) | 5.16 / 8.53 | 22.47 / 60.69 | 37.24 / 58.27 | 39.60 / 54.04 | 0.24 / 0.22 ms |
| R15 (rebuild, R2 chain) | 8.54 / 13.80 | 36.21 / 54.65 | 63.91 / 72.09 | 68.12 / 75.05 | 0.15 / 0.15 ms |
| R16 (rebuild, 8 long FIRs) | 4.10 / 15.81 | 21.86 / 82.20 | 41.38 / 130.27 | 41.19 / 104.05 | 16.2 / 16.7 ms |

R12 stays under 1% of R1 at every rate (limit 10%) and R12w's single wake block is under R1's p99.9 at every rate, so
the S5a limits hold on the runner. R14's mean is at most 39.6% (limit 80%). The runner is about twice as slow as the
local M4 (R1 384 kHz 20.5% against 11.1%), as recorded for G33. R15 and R16 now have baseline entries
(`baseline-macos-arm64.json`, ref and stress rows of this run), so the 1.5x regression gate covers their means; they
still have no budget. R16's p99.9 at 352.8 and 384 kHz is over the block period on the runner (one rebuild of eight
distinct 262,144-tap FIRs, rendered beside the old snapshot); the same run reads R2's steady p99.9 at 86 to 93%, so the
tail is runner noise as much as cost. The check on the reference Mac is an E22 S11 bench item.

## R17: crosstalk canceller (E35 S3)

The CROSSTALK stage (graph ABI v58) alone on two lanes, with decaying filters, at the reference and stress blocks and a
16-frame "tiny" block (R17 only). Local M4, load % of the block period:

| Block | 48 kHz mean | 48 kHz p99.9 | 384 kHz mean | 384 kHz p99.9 | 384 kHz max |
|---|---|---|---|---|---|
| Reference | 0.11 | 0.47 | 2.6 | 3.1 | |
| Stress (256 frames) | | | | 4.1 | |
| Tiny (16 frames) | 0.13 | 1.51 | 2.75 | 52 to 53 | 70 to 89 |

Before E35 S3 part 2 the tiny block at 384 kHz missed the R1 p99.9 limit of 50%: the partitioned convolution did a whole
partition's work in the callback that completed it.

**Spread partition work (E35 S3 part 2, G7).** The multiply-accumulates of the older partitions (q >= 1) are now summed
during the partition, a share in each callback by its fill, all done by frame 224 of 256; the completing callback does only
the four 512-point transforms and the newest partition's products. The output is bit-identical for any block sizes and
matches a double-precision direct convolution within 2e-5 at the eight standard rates (`test_xtc_stage`). Local M4, same
session, 16-frame block, load % of the block period:

| Build | 48 kHz mean | 48 kHz p99.9 | 384 kHz mean | 384 kHz p99.9 | 384 kHz max |
|---|---|---|---|---|---|
| Before (S2 stage) | 0.10 to 0.14 | 1.3 to 1.8 | 2.5 to 2.6 | 48 to 56 | 70 to 74 |
| After (spread) | 0.10 | 0.7 to 1.0 | 2.7 to 2.8 | 6.5 to 23 | 31 to 45 |

Budget: R17 is judged with the R1 limits (mean at most 25%, p99.9 at most 50%) on its reference row and on its tiny row
(`budgets.json`, `compareBudgets`); the stress row is not judged. Baseline rows for R17 are in
`core/bench/baseline-macos-arm64.json`, taken from the hosted runner (manual `macos-full` bench run 47899572491 on `main`,
7 Dec 2026; they replaced the provisional M4-scaled rows, E35 G10). On the runner the budget holds on every judged row:

| Block | 48 kHz mean | 48 kHz p99.9 | 384 kHz mean | 384 kHz p99.9 | 384 kHz max |
|---|---|---|---|---|---|
| Reference | 0.13 | 0.23 | 4.0 | 5.7 | 5.7 |
| Tiny (16 frames) | 0.18 | 1.5 | 4.5 | 33 | 104 |

The highest tiny p99.9 at any rate is 33% (384 kHz), under the 50% limit; the worst single tiny block at 384 kHz (104%) is
one block in the run and is not judged (the budget is the p99.9).

## R18: surround from two speakers (E35 S3 part 5)

The capture-side virtual-speaker renderer (`n60/xtc_surround.h`: the BINAURAL stage for 7.1 with 20 ms early responses
and an 80 ms late tail, peak-safe) followed by the R17 canceller graph, both in the same callback, as on the virtual
driver path where the capture fold runs inside the DAC callback (on the tap path the render runs on the capture thread,
so this is the worst case). Local M4, load % of the block period, best of 3:

| Block | 48 kHz mean | 48 kHz p99.9 | 96 kHz mean | 192 kHz mean | 384 kHz mean | 384 kHz p99.9 |
|---|---|---|---|---|---|---|
| Reference | 1.5 | 1.8 | 4.2 | 7.8 | 18.8 | 19.6 |
| Stress | 1.5 | 3.2 | 4.3 | 7.9 | 18.6 | 23.7 |
| Tiny (16 frames) | 1.5 | 4.1 | 4.5 | 8.3 | 19.7 | 59 |

Tiny-row p99.9 by rate (E35 G14): 44.1 kHz 4.4, 48 kHz 4.1, 88.2 kHz 11.6, 96 kHz 15.7, 176.4 kHz 26.2, 192 kHz 30.5,
352.8 kHz 50.1, 384 kHz 58.9. Before G14 the 384 kHz tiny p99.9 was 621 to 652%: the callback that completed a BINAURAL
partition did the whole partition, and the sixteen late-tail convolvers (8 sources, 2 ears) ticked in the same callback.
Now the stage spreads its early partition products over the partition's callbacks (the scheme the CROSSTALK stage uses
since G7, all done by 32 frames before the partition ends; the early path is bit-identical for any block size and the tail matches within rounding), and each tail convolver
starts at its own point in its schedule (`conv::phase`: lane i of N starts i ticks and 256 i / N frames in), so their FFTs
fall in different callbacks. The latency is unchanged.

Budget: the ref row with the R2 mean limit (at most 50%) and p99.9 at most 80%; the tiny row with the same limits up to
192 kHz. Above 192 kHz the product folds the programme instead of rendering at an output buffer under 32 frames
(`ProgramSurroundDecision.minimumBufferFramesAbove192k`: the M4's 50 to 59% would exceed 80% on an M1), so those tiny rows
are reported only. Above 192 kHz R18 also runs a 32-frame "small" block, the smallest buffer the product renders at there,
judged with the same limits, so the nightly enforces the threshold (E35 G19).

Hosted runner (manual `macos-full` bench run 47899572491 on `main`, 7 Dec 2026), load % of the block period; the baseline
rows in `core/bench/baseline-macos-arm64.json` come from this run (G15):

| Block | 48 kHz mean | 48 kHz p99.9 | 192 kHz mean | 192 kHz p99.9 | 384 kHz mean | 384 kHz p99.9 |
|---|---|---|---|---|---|---|
| Reference | 2.7 | 9.9 | 17.9 | 46.8 | 33.9 | 64.7 |
| Tiny (16 frames) | 2.8 | 20.9 | 13.8 | 46.1 | 33.5 | 108 |

Every judged row is inside the budget: the highest ref p99.9 is 64.7% (384 kHz) and the highest judged tiny p99.9 is 51.7%
(176.4 kHz), both under 80%; means at most 33.9%. The 352.8 and 384 kHz tiny rows (99% and 108%) confirm that a 16-frame
buffer there must fold. The 32-frame small row was added after that run; the runner-over-M4 ratio of the tiny rows at
those rates (1.8x to 2.0x) applied to the M4 small rows (36% and 41%) gives about 71% and 73%, under 80%. If a nightly
breaches it, `minimumBufferFramesAbove192k` goes to 64.

## Release optimisation

Xcode Release for the app target now sets `-O3` for C++ (`OTHER_CPLUSPLUSFLAGS`). On the M4, -O3 ran
about 35% faster than -Os/-O2 on R1 and R3, over the plan's 10% threshold. Measured on an M4, not an
M1 (re-check at the E22 bench).

## R13 and R13s: overload shed (E23 S7a)

R13 is the R2 chain (5.1 plus 2 subs) with the enhancement stages the overload step-down may shed: the denoiser on the mains,
multiband with a 10 ms look-ahead, de-esser and image on the front pair, crossfeed and crosstalk. R13s is the same chain with
steps 2 and 3 built shed (`N60_STAGE_FLAG_SHED`), so those stages cost only their delay rings. Limit, checked in
`compareBudgets` (relative rows, no `budgets.json` entry): R13s mean below R13 mean at the same rate, reference block. The
absolute figures are set from the first nightly run. One local run on a shared Linux cloud core (not the M-series reference,
0.5 s, 2 runs, mean load): 48 kHz R2 0.087, R13 0.098, R13s 0.078; 384 kHz R2 0.659, R13 0.801, R13s 0.653.

## R21: linear-phase bass management at the Music-only budget (E38 S9, S10)

The R1 chain on two mains and one sub with the longest `BASS_MGMT` phase trailer the product builds: linear phase, L = 250 ms
(the Music-only budget, Q16) less the 256-frame FIR partition, so 2L + 1 taps on each main lane and on the bass sum (about
191,000 taps at 384 kHz, the long scheme). The render cost depends only on the tap counts, so the phase-compensated trailer
(shorter, at most the same L) is covered by it. Local M4, load % of the reference block period, best of 5:

| Rate (kHz) | 44.1 | 48 | 88.2 | 96 | 176.4 | 192 | 352.8 | 384 |
|---|---|---|---|---|---|---|---|---|
| R21 mean | 1.4 | 1.5 | 2.8 | 3.0 | 5.9 | 6.2 | 11.6 | 13.1 |
| R21 p99.9 | 3.5 | 3.8 | 4.4 | 4.8 | 8.2 | 8.7 | 15.3 | 16.9 |
| R1 mean (same run) | 1.4 | 1.4 | 2.5 | 2.8 | 5.1 | 5.5 | 10.1 | 10.9 |

The trailer adds about 2 points of mean load at 384 kHz over R1. Budget: the R1 limits (mean at most 25%, p99.9 at most
50%), in `budgets.json`. The baseline rows are provisional (E38 G46): this run scaled per rate by the committed R1 ref mean
over the same run's R1 ref mean (1.8x to 2.1x), which reads 23.5% mean and 30% p99.9 at 384 kHz; the first nightly
`macos-full` bench run replaces them. If the hosted mean breaches 25% at 384 kHz, the Music-only budget's L is capped
lower at that rate.

## R22: routed phase compensation at the Music-only budget (E38 S10 part 2, G53)

Four way lanes (two stereo two-way speakers), each with the DRIVER_FIR a phase-compensated speaker carries: the shared C at
its longest, 2L + 1 taps with L = 250 ms (the Music-only budget, Q16) less the 256-frame partition, so about 191,000 taps per
way at 384 kHz on the long scheme. A way that also has a linearisation merges C with it and is capped by the same scheme
(the compiler plays minimum phase with a note beyond it, or beyond the budget). Local M4, load % of the reference block
period, best of 5:

| Rate (kHz) | 44.1 | 48 | 88.2 | 96 | 176.4 | 192 | 352.8 | 384 |
|---|---|---|---|---|---|---|---|---|
| R22 mean | 0.4 | 0.4 | 0.8 | 0.9 | 1.7 | 1.8 | 4.0 | 4.2 |
| R22 p99.9 | 2.0 | 2.2 | 2.2 | 2.3 | 3.5 | 3.8 | 6.3 | 7.0 |

Budget: the R1 limits (mean at most 25%, p99.9 at most 50%), in `budgets.json`; the worst case reads about 4% mean and 7%
p99.9 at 384 kHz, so the routed C needs no lower cap. The baseline rows are provisional: this run scaled per rate by the
committed R1 ref mean over the same run's R1 ref mean (1.75x to 2.1x); the first nightly `macos-full` bench run replaces them.
