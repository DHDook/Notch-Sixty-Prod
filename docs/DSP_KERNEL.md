# Realtime DSP graph (formerly "the render kernel")

This describes the render path as it is on `main`: the unified graph in `libn60core` (`core/src/graph.cpp`,
`core/include/n60/graph.h`). The stereo render kernel and the legacy N-channel render core were
deleted in E23 (K2, K2b, K3); every layout renders through this graph. `docs/ARCHITECTURE.md` explains where the graph
sits in the transport. The stage order and every stage's parameters are in the header comments of `graph.h`; this file
gives the shape and the contracts.

## Shape

- **One graph, N lanes.** A graph is built off the realtime thread from a stage list (`n60_graph_desc`), for the device's
  native rate and a maximum block size. The callback hands it a whole block of de-interleaved lanes; stages process the
  block (no per-frame call into a monolithic kernel). Stereo is two lanes; layouts run up to the lane limit in `graph.h`.
- **Stage positions.** Stages run in a fixed order set by their kind (the "position" in `graph.h`), not by their order in
  the list: sanitise, delta capture, input meter, gain, generator, cleanup, denoiser, mid/side, parametric EQ, dynamic EQ,
  FIR, analyser taps, image, loudness, de-esser, multiband, compressor, expander, post-EQ meter, the host-supplied
  EXTERNAL stage (the Audio Unit rack, or the Quiet Zone feed that hosts it), lane delay, bass management or stereo
  crossover, MIMO treatment, room FIR, speaker IR, ambient compensation, core dynamics, binaural, symmetry, crossfeed,
  crosstalk, output gain, headphone, pause gate, route, per-way crossover and driver FIR, delay, ANC guard and injection,
  thermal limit, protection, delta subtract, mute, ANC capture, final sanitise and final meter.
- **Format.** 32-bit float at the render boundary, at the device's native nominal rate. There is no transport SRC (see
  `ARCHITECTURE.md` for the adaptive clock bridge, which corrects drift only). Stages that need precision (parametric EQ,
  multiband and loudness gain and detector paths) carry state in double.
- **Bridge.** The bridges (`N60RealtimeAudioBridge`, `N60LiveNChannelBridge`) own the Core Audio callbacks, the capture
  ring and the output gate. They call the graph once per block; they hold no DSP stages of their own beyond the speaker
  bus, driver processing and SRC code that still runs outside the graph (see the E23 gap ledger).

## Smoothing and bypass

- Gains and EQ ramp linearly (`N60SmoothedGain`) over 5 ms, clamped to 32–4096 frames. Crossover
  changes ramp over 8 ms, clamped to 64–8192 frames. Frame counts scale with the sample rate.
- Smoothed values: input, headroom, output, master, balance, symmetry, crossfeed, crosstalk amount and
  head-shadow, and ambient level. Dynamic EQ uses its own 5 ms transition.
- A disabled EQ or ambient band keeps running until its fade-out finishes, then its state is cleared
  and it is skipped. There is no separate "parked" state. Graph bypass is a snapshot flag;
  sanitizing still applies when bypassed.

## Sample rates

- Any finite positive device rate is accepted. Every filter frequency must sit below Nyquist.
- Coefficients are computed off the realtime thread when a snapshot is prepared for its rate.
- Explicit upper limits are 384 kHz: protection (`N60_PROTECTION_MAX_SAMPLE_RATE`), the spectral
  denoiser (8–384 kHz) and dynamic EQ.
- Protection oversamples 1×, 2× or 4× (4× when the limiter and true-peak guard are both on), adding
  32 frames at 2× and 48 frames at 4×.
- The audition delay holds up to 131,072 frames.

Every stage must work at the eight standard rates (44.1, 48, 88.2, 96, 176.4, 192, 352.8 and
384 kHz). DSP changes need deterministic XCTests and an acoustic reference-lab case at those rates.

## FIR and convolution

| Runtime | Max taps | Notes |
|---|---|---|
| `N60Convolution` (program, room, speaker) | 262,144 | Non-uniform partitions, first partition 256 frames (FFT 512), three segments, 3 program slots |
| `N60ProgramFIRRuntime` (N-channel) | 32,768 | |
| `N60MIMOFIRRuntime` | 4,096 | 256-frame partitions |
| `N60BinauralRenderer` | 8,192 | |

Convolver latency is the declared filter latency plus the partition latency. FFTs go through the core FFT
abstraction (`core/src/fft.hpp`; vDSP on Apple). CPU budgets are enforced by the render benchmark (`core/bench/n60_bench.cpp`).

## Graph publication

- The control plane builds a new graph or a new snapshot off the realtime thread. A parameter-only change publishes into a
  preallocated slot with an atomic swap; a structural change builds a second graph and crossfades to it, then retires the
  old one. The realtime side never waits and never allocates.
- Each block runs against one published generation, so a block never mixes two graphs. Graph latency is reported by
  `n60_graph_latency_frames`, one authoritative value for UI and A/V sync. Device and transport buffering are not DSP latency.

## Realtime guarantees

The graph does no heap allocation, takes no locks, does no I/O, logging, UI, async or device work, and never builds or
destroys filters on the render thread (see `docs/REALTIME_RULES.md`). State lives in preallocated arenas. Telemetry,
meters and counters are atomics. `test_alloc` and the bridge alloc harness (`ci/harness_e23_bridge_alloc.c`) prove the
callbacks allocate nothing at the eight standard rates.

Diagnostics: frames rendered, non-finite samples sanitised, denormals flushed, graph generation, latency, sample rate,
channel count and bypass state. In normal operation the sanitise counters stay at zero. Stateful stages reset when their
snapshot is rebuilt.

## N-channel types

The N-channel output map and render-graph state types are core C++ (`core/src/program/live_nchannel_render_graph.cpp`,
`core/include/n60/live_nchannel_render_graph.h`; E21 S12 part 3b). The stereo bridge's same-device output map, capture rings
and start gate are core C++ too (`speaker_output_map.h`, `capture_ring.h`, `output_gate.h`; E21 S12 part 4).
