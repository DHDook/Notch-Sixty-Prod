# Sourced by ci/run_harnesses.sh (shares its helpers: harness, selected, run_timed, build_core_objs, CORE_OBJS, STRICT, RT, OUT, passed, failed).
# Behavioural harnesses owned by epic E4.
#
# E21 S14 part 2 (G81): every harness links the ANC objects from CORE_OBJS (build_core_objs compiles ANC_SOURCES and
# CORE_C_SOURCES from core/sources.cmake with the core flags: -fno-exceptions, -fno-rtti, -Werror=function-effects), so
# this script keeps no ANC object list of its own.

# e4_core_harness <name> <compile args...>: builds the core objects once, then compiles and runs a C harness against them.
e4_core_harness() {
    local name=$1
    selected "$name" || return 0
    build_core_objs
    if [ "$CORE_OK" != 1 ]; then
        failed+=("$name")
        return 0
    fi
    shift
    harness "$name" "$@" "${CORE_OBJS[@]}" -lm
}

# e4_core_cxx_build <name> <source>: builds the core objects once, then compiles a C++ harness against them.
e4_core_cxx_build() {
    local name=$1 src=$2
    build_core_objs
    [ "$CORE_OK" = 1 ] && clang++ -std=c++20 -O2 -Wall -Wextra -Werror -include stddef.h -Icore/include -Ici "$src" \
        "${CORE_OBJS[@]}" -o "$OUT/$name"
}

# E4 S4: speaker-ANC howl guard, the first C++20 engine core.
e4_core_harness e4_anc_guard "${STRICT[@]}" -O2 ci/harness_e4_anc_guard.c
# E4 S14: dead-man lease on the anti-noise in the render kernel.
# E4 S15: live howl guard in the render kernel.
# E4 S18a: adaptive gain mailbox, phase-anchor telemetry ring and ambient host-time anchors.
e4_core_harness e4_gain_mailbox "${STRICT[@]}" -O2 -include stddef.h -I"$RT" ci/harness_e4_gain_mailbox.c \
    "$RT/N60AmbientMonitorBridge.c" -framework CoreAudio -framework AudioToolbox
# E4 S20: earned-cap ceiling and the attempt-cap fix in the Quiet Zone runtime.
e4_core_harness e4_earned_cap "${STRICT[@]}" -O2 -include stddef.h ci/harness_e4_earned_cap.c
# E4 S21: per-tone excursion caps in the Quiet Zone runtime.
e4_core_harness e4_excursion_cap "${STRICT[@]}" -O2 -include stddef.h ci/harness_e4_excursion_cap.c

# E4 S13: acoustic twin (closed-loop room simulator) with the tonal canceller and
# howl guard in the loop. SOAK=1 adds the long drift and fault soak and the 8-hour overnight run (E4 S29).
if selected e4_acoustic_twin; then
    if e4_core_cxx_build e4_acoustic_twin ci/harness_e4_acoustic_twin.cpp; then
        echo "::group::e4_acoustic_twin"
        if run_timed "$OUT/e4_acoustic_twin" && { [ "${SOAK:-0}" != 1 ] || run_timed "$OUT/e4_acoustic_twin" --soak; } \
            && { [ "${SOAK:-0}" != 1 ] || run_timed "$OUT/e4_acoustic_twin" --overnight; }; then
            passed+=(e4_acoustic_twin)
        else
            failed+=(e4_acoustic_twin)
        fi
        echo "::endgroup::"
    else
        failed+=(e4_acoustic_twin)
    fi
fi
# E4 S18a: remote tonal worker core (microphone blocks on host time) on the acoustic twin.
# SOAK=1 adds the one-hour drift soak.
if selected e4_remote_tonal; then
    if e4_core_cxx_build e4_remote_tonal ci/harness_e4_remote_tonal.cpp; then
        echo "::group::e4_remote_tonal"
        if run_timed "$OUT/e4_remote_tonal" && { [ "${SOAK:-0}" != 1 ] || run_timed "$OUT/e4_remote_tonal" --soak; }; then
            passed+=(e4_remote_tonal)
        else
            failed+=(e4_remote_tonal)
        fi
        echo "::endgroup::"
    else
        failed+=(e4_remote_tonal)
    fi
fi
# E4 S22: programme removal (kernel demodulation of the music at each tone, and the remote tonal
# core taking it out of the error signal) at the eight standard rates.
if selected e4_programme_removal; then
    if e4_core_cxx_build e4_programme_removal ci/harness_e4_programme_removal.cpp; then
        echo "::group::e4_programme_removal"
        if run_timed "$OUT/e4_programme_removal"; then
            passed+=(e4_programme_removal)
        else
            failed+=(e4_programme_removal)
        fi
        echo "::endgroup::"
    else
        failed+=(e4_programme_removal)
    fi
fi
# E4 S5: adaptive ANC core (FxLMS) on a simulated plant.
e4_core_harness e4_fxlms "${STRICT[@]}" -O2 -Ici ci/harness_e4_fxlms.c
# E4 S9a: feed-forward shadow canceller (1 x 2 x 1 block FxLMS) on a simulated plant.
e4_core_harness e4_ff_shadow "${STRICT[@]}" -O2 -Ici ci/harness_e4_ff_shadow.c
# E4 S22b1: feed-forward echo stage (leakage removal, offset search, gap, drift) on a simulated plant.
e4_core_harness e4_ff_echo "${STRICT[@]}" -O2 ci/harness_e4_ff_echo.c
# E4 S25a: live feed-forward filter (native head plus decimated tail) on a simulated plant.
e4_core_harness e4_ff_live "${STRICT[@]}" -O2 ci/harness_e4_ff_live.c
# E4 S22b3: the echo stage on a simulated 128 ms leakage at the eight rates.
e4_core_harness e4_ff_live_echo "${STRICT[@]}" -O2 -Ici ci/harness_e4_ff_live_echo.c
# E4 S25b: live feed-forward wiring in the render kernel (reference ring, gate, loss trip, lease, drive).
# E4 S9b1: feed-forward survey (Welch H1 transfer and coherence) on a simulated plant.
e4_core_harness e4_ff_survey "${STRICT[@]}" -O2 -Ici ci/harness_e4_ff_survey.c
