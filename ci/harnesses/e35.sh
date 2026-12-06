# Sourced by ci/run_harnesses.sh (shares its helpers: harness, selected, run_timed, build_core_objs, CORE_OBJS, STRICT, RT, OUT, passed, failed).
# Behavioural harnesses owned by epic E35.

# E35 S1: crosstalk cancellation designer (n60/xtc.h): separation at the ears on the free-field model at the eight
# rates, constant regularisation recovered from the filters, headroom figure, determinism, measured mode, refusals.
if selected e35_xtc_design; then
    build_core_objs
    if [ "$CORE_OK" = 1 ]; then
        if clang++ -std=c++20 -O2 -Wall -Wextra -Werror -Icore/include -Icore/src core/tests/test_xtc.cpp \
            "${CORE_OBJS[@]}" -o "$OUT/e35_core_xtc" && run_timed "$OUT/e35_core_xtc"; then
            passed+=(e35_xtc_design)
        else
            failed+=(e35_xtc_design)
        fi
    else
        failed+=(e35_xtc_design)
    fi
fi

# E35 S1: acoustic reference lab: the realised filters against an independent evaluation of the constant-beta
# Kirkeby inverse of the free-field model, and the separation at the ears, at the eight standard rates.
if selected e35_xtc_reference; then
    echo "::group::e35_xtc_reference"
    if python3 ci/acoustic_reference_lab/e35_xtc_reference.py; then
        passed+=(e35_xtc_reference)
    else
        failed+=(e35_xtc_reference)
    fi
    echo "::endgroup::"
fi

# E35 S2: the CROSSTALK stage (graph ABI v58): refusals and live posts, latency 256 + m, strength 0 bit-exact delay,
# strength 1 against a direct 2x2 convolution at any block size, the strength mix, separation through a measured plant
# at the eight rates, a click-free filter swap while playing, history reset and shedding.
if selected e35_xtc_stage; then
    build_core_objs
    if [ "$CORE_OK" = 1 ]; then
        if clang++ -std=c++20 -O2 -Wall -Wextra -Werror -Icore/include -Icore/src core/tests/test_xtc_stage.cpp \
            "${CORE_OBJS[@]}" -o "$OUT/e35_core_xtc_stage" && run_timed "$OUT/e35_core_xtc_stage"; then
            passed+=(e35_xtc_stage)
        else
            failed+=(e35_xtc_stage)
        fi
    else
        failed+=(e35_xtc_stage)
    fi
fi

# E35 S2: acoustic reference lab: the graph stage's impulse responses against an independent evaluation of the
# constant-beta Kirkeby inverse (strength 1 and the strength 0.5 mix) and the separation at the ears, at the eight rates.
if selected e35_xtc_stage_reference; then
    echo "::group::e35_xtc_stage_reference"
    if python3 ci/acoustic_reference_lab/e35_xtc_stage_reference.py; then
        passed+=(e35_xtc_stage_reference)
    else
        failed+=(e35_xtc_stage_reference)
    fi
    echo "::endgroup::"
fi

# E35 S3 part 4 (G5): acoustic reference lab: measured mode from responses cut as the in-ear measurement cuts them (one
# time base, 2 ms pre-roll, 50 ms, quiet capture level) against an independent evaluation of the constant-beta Kirkeby
# inverse with the remaining common delay accounted, and the separation at the ears, at the eight rates.
if selected e35_xtc_measured_reference; then
    echo "::group::e35_xtc_measured_reference"
    if python3 ci/acoustic_reference_lab/e35_xtc_measured_reference.py; then
        passed+=(e35_xtc_measured_reference)
    else
        failed+=(e35_xtc_measured_reference)
    fi
    echo "::endgroup::"
fi

# E35 S3 part 5 (G6): surround from two speakers, the capture-side virtual-speaker renderer (n60/xtc_surround.h):
# refusals, 7.1 from an interleaved capture through a channel map against direct convolution at the eight rates, the
# late tail, the peak-safe gain, determinism, no allocation while processing, silence on bad arguments.
if selected e35_xtc_surround; then
    build_core_objs
    if [ "$CORE_OK" = 1 ]; then
        if clang++ -std=c++20 -O2 -Wall -Wextra -Werror -Icore/include -Icore/src core/tests/test_xtc_surround.cpp \
            "${CORE_OBJS[@]}" -o "$OUT/e35_core_xtc_surround" && run_timed "$OUT/e35_core_xtc_surround"; then
            passed+=(e35_xtc_surround)
        else
            failed+=(e35_xtc_surround)
        fi
    else
        failed+=(e35_xtc_surround)
    fi
fi

# E35 S3 part 5 (G6): acoustic reference lab: the render against an independent direct convolution, and each virtual
# speaker through the constant-beta Kirkeby inverse of the free-field plant arriving at the ears within 0.5 dB of the
# ideal render's fidelity (at least 12 dB), at the eight standard rates.
if selected e35_xtc_surround_reference; then
    echo "::group::e35_xtc_surround_reference"
    if python3 ci/acoustic_reference_lab/e35_xtc_surround_reference.py; then
        passed+=(e35_xtc_surround_reference)
    else
        failed+=(e35_xtc_surround_reference)
    fi
    echo "::endgroup::"
fi

# E35 S3 (G17): the surround render through the bridge's capture callback: a block that crosses the end of the stereo
# ring is rendered in two calls and still equals the direct render; an overrun renders only the stored frames and counts
# the rest; a capture buffer of another channel count is refused; no allocation in the callbacks. Eight rates,
# interleaved and planar capture buffers.
if selected e35_surround_capture; then
    build_core_objs
    # shellcheck disable=SC2086
    harness e35_surround_capture "${STRICT[@]}" -O2 -include stddef.h -I"$RT" -Icore/include -Ici \
        ci/harness_e35_surround_capture.c $ALL_RT ${CORE_OBJS[@]+"${CORE_OBJS[@]}"} -lc++ -framework Accelerate \
        -framework CoreAudio
fi
