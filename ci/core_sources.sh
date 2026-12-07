# FFT note (E21 G20): these CI scripts compile the portable radix-2 FFT (no N60_FFT_VDSP), so harness and benchmark numbers describe the same FFT on every OS. The vDSP backend is built and tested by CMake ctest (n60core_fft_backend, fft_outputs_*).
# Single list of libn60core sources (paths under core/src, without extension), read from core/sources.cmake (E21 S1),
# which is the one source of truth. Sourced by ci/run_harnesses.sh, ci/build_benchmarks.sh and the workflows.
#   CORE_SOURCES      every C++ source except src/program/* and src/anc/*
#   ANC_SOURCES       the C++ sources under src/anc (E21 S14, G26)
#   PROGRAM_SOURCES   the C++ sources under src/program, without the directory (E21 S14)
#   CORE_C_SOURCES    the C translation units (N60_CORE_C_SOURCES: the Quiet Zone tonal runtime)
# src/program/* (E21 S12 part 3) stays out of CORE_SOURCES: run_harnesses.sh and build_benchmarks.sh compile those objects
# once and link them into every binary (PROGRAM_OBJS). src/anc/* and the C sources stay out of CORE_SOURCES because the
# sanitizer jobs in macos-full.yml link CORE_SOURCES alone; run_harnesses.sh and build_benchmarks.sh add ANC_SOURCES and
# CORE_C_SOURCES to their core objects, so neither keeps its own list of ANC objects (the render kernel that needed
# them beside the core objects was deleted in E23). The standalone E4 and E26 harness scripts in ci/harnesses/ still
# compile their own ANC objects and do not link the core objects (E21 G81).
_n60_sources_cmake="$(dirname "${BASH_SOURCE[0]}")/../core/sources.cmake"
_n60_core_list="$(sed -n '/^set(N60_CORE_SOURCES/,/)/p' "$_n60_sources_cmake" | grep -o 'src/[A-Za-z0-9_/]*\.cpp' | sed 's|^src/||; s|\.cpp$||')"
CORE_SOURCES=()
ANC_SOURCES=()
PROGRAM_SOURCES=()
while IFS= read -r _f; do
    [ -n "$_f" ] || continue
    case "$_f" in
        program/*) PROGRAM_SOURCES+=("${_f#program/}") ;;
        anc/*) ANC_SOURCES+=("$_f") ;;
        *) CORE_SOURCES+=("$_f") ;;
    esac
done <<< "$_n60_core_list"
CORE_C_SOURCES=()
while IFS= read -r _f; do
    [ -n "$_f" ] && CORE_C_SOURCES+=("$_f")
done < <(sed -n '/^set(N60_CORE_C_SOURCES/,/)/p' "$_n60_sources_cmake" | grep -o 'src/[A-Za-z0-9_/]*\.c\b' | sed 's|^src/||; s|\.c$||')
unset _n60_sources_cmake _n60_core_list _f
