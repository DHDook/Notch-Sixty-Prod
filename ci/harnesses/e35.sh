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
