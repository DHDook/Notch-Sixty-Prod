# Sourced by ci/run_harnesses.sh (shares its helpers: harness, selected, run_timed, build_core_objs, CORE_OBJS, STRICT, RT, OUT, passed, failed).
# Behavioural harnesses owned by epic E38.

# E38 I10 S32: upward compression (graph ABI v66, measure ABI v28) at the eight standard rates.
if selected e38_comp_upward; then
    build_core_objs
    if [ "$CORE_OK" = 1 ]; then
        if clang++ -std=c++20 -O2 -Wall -Wextra -Werror -Icore/include -Icore/src core/tests/test_comp_upward.cpp \
            "${CORE_OBJS[@]}" -o "$OUT/e38_core_comp_upward" && run_timed "$OUT/e38_core_comp_upward"; then
            passed+=(e38_core_comp_upward)
        else
            failed+=(e38_core_comp_upward)
        fi
    else
        failed+=(e38_comp_upward)
    fi
fi
