#!/usr/bin/env bash
# Compile and link every render/bridge benchmark into $1 (default: $RUNNER_TEMP/benchmarks). Link only:
# nothing is run. Used by pr.yml (so a link failure shows on the PR) and by macos-full.yml (which then
# runs the binaries). Needs macOS (Accelerate, CoreAudio). E1 S7.
set -euo pipefail
cd "$(dirname "$0")/.."
RT=NotchSixty/Audio/Realtime
OUT="${1:-${RUNNER_TEMP:-/tmp}/benchmarks}"
mkdir -p "$OUT"
# E21 S14 (G26): every core object comes from core/sources.cmake through ci/core_sources.sh: CORE_SOURCES, the ANC sources
# (src/anc), the program-lane ports (src/program) and the C tonal runtime. No ANC object list is kept here.
source ci/core_sources.sh
CORE_OBJS=()
for f in "${CORE_SOURCES[@]}" "${ANC_SOURCES[@]}"; do
  obj="$OUT/n60core_${f//\//_}.o"
  clang++ -std=c++20 -O3 -Wall -Wextra -Wno-unknown-warning-option -Werror=function-effects -fno-exceptions -fno-rtti -Icore/include -Icore/src -c "core/src/$f.cpp" -o "$obj"
  CORE_OBJS+=("$obj")
done
for f in "${PROGRAM_SOURCES[@]}"; do
  obj="$OUT/n60program_$f.o"
  clang++ -std=c++20 -O3 -Wall -Wextra -Wno-unknown-warning-option -Werror=function-effects -fno-exceptions -fno-rtti -Icore/include -Icore/src -c "core/src/program/$f.cpp" -o "$obj"
  CORE_OBJS+=("$obj")
done
for f in "${CORE_C_SOURCES[@]}"; do
  obj="$OUT/n60core_${f//\//_}_c.o"
  clang -std=c11 -O3 -Wall -Wextra -include stddef.h -Icore/include -c "core/src/$f.c" -o "$obj"
  CORE_OBJS+=("$obj")
done
ALL="$(find "$RT" -name '*.c' -print) NotchSixty/Audio/UnifiedGraph/N60GraphAudioUnitRack.c"
# shellcheck disable=SC2086
clang -std=c11 -O3 -Wall -Wextra -include stddef.h -I"$RT" -Icore/include \
  ci/benchmark_pr35_realtime_bridge.c $ALL "${CORE_OBJS[@]}" -lc++ \
  -framework Accelerate -framework CoreAudio -o "$OUT/bridge-O3"
# E8 A6a: design time of the multi-sub search (8 subs x 8 seats x 128 bins). The legacy optimiser header is core C++
# now (E21 S12 part 9), so this links the core objects.
clang -std=c11 -O3 -Wall -Wextra -I"$RT" -Icore/include -Ici ci/validate_e8_multi_sub_tools.c "${CORE_OBJS[@]}" \
  -lc++ -lm -o "$OUT/multisub"
# E37 S1: clock follower resampler CPU at 8 channels and 384 kHz (core/bench/clock_bench.cpp).
clang++ -std=c++20 -O3 -Wall -Wextra -fno-exceptions -fno-rtti -Icore/include -Icore/src core/bench/clock_bench.cpp \
  core/src/clock/resampler.cpp core/src/clock/estimator.cpp -o "$OUT/clock_bench"
clang -std=c11 -O2 -Wall -Wextra -I"$RT" -Icore/include ci/benchmark_nonuniform_convolution.c "${CORE_OBJS[@]}" -lc++ \
  -o "$OUT/convolution"
# E20 S1: graph render benchmark (core/bench/n60_bench.cpp). The timing binary links product objects (no profile
# hooks) and the ANC lane feed (R7); a second binary links a -DN60_GRAPH_PROFILE snapshot object for the
# per-stage ns/sample rows.
clang++ -std=c++20 -O3 -Wall -Wextra -fno-exceptions -fno-rtti -DN60_GRAPH_PROFILE -Icore/include -Icore/src \
  -c core/src/snapshot.cpp -o "$OUT/n60core_snapshot_profile.o"
PROFILE_OBJS=()
for obj in "${CORE_OBJS[@]}"; do
  if [ "$obj" = "$OUT/n60core_snapshot.o" ]; then PROFILE_OBJS+=("$OUT/n60core_snapshot_profile.o"); else PROFILE_OBJS+=("$obj"); fi
done
clang++ -std=c++20 -O3 -Wall -Wextra -DN60_BENCH_ANC -I"$RT" -Icore/include -Icore/src core/bench/n60_bench.cpp \
  "${CORE_OBJS[@]}" -framework Accelerate -o "$OUT/n60_bench"
clang++ -std=c++20 -O3 -Wall -Wextra -DN60_BENCH_PROFILE -Icore/include -Icore/src core/bench/n60_bench.cpp \
  "${PROFILE_OBJS[@]}" -framework Accelerate -o "$OUT/n60_bench_profile"
echo "benchmarks linked in $OUT"
