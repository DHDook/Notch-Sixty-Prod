# Sourced by ci/run_harnesses.sh (shares its helpers: harness, selected, run_timed, build_core_objs, CORE_OBJS, STRICT, RT, OUT, passed, failed).
# Harnesses from before the epic plan (PR34 to PR117 era names).

# Standalone DSP maths (PR34 parity set).
for name in bandpass compiled_eq constantq linkwitz; do
    harness "pr34_$name" "${STRICT[@]}" "ci/validate_pr34_$name.c"
done
for name in mixed_phase speaker_crossfeed; do
    harness "pr34_$name" "${STRICT[@]}" "ci/validate_pr34_$name.c" -lm
done
harness pr34_dynamic_domains "${STRICT[@]}" -I"$RT" -Icore/include ci/validate_pr34_dynamic_domains.c -lm

harness pr34_mid_side "${STRICT[@]}" ci/validate_pr34_mid_side.c -lm
# The rack exchange in $ALL_RT_NO_BRIDGE feeds the core's rack level tap (E33 G118), so these two link libn60core.
if selected pr43_driver_runtime || selected pr38_denoiser_advanced; then
    build_core_objs
fi
# shellcheck disable=SC2086
harness pr43_driver_runtime "${STRICT[@]}" -include stddef.h -I"$RT" -Icore/include ci/validate_pr43_driver_runtime.c $ALL_RT_NO_BRIDGE \
    ${CORE_OBJS[@]+"${CORE_OBJS[@]}"} -lc++ -framework Accelerate

# Semantic N-channel engine (PR53-60, PR66): router, lanes, bass management,
# headphone and binaural DSP, calibration, spatial, transport, head tracking.
harness pr53_channel_router "${STRICT[@]}" -I"$RT" -Icore/include ci/validate_pr53_channel_router.c -lm
for name in pr54_nchannel_lanes pr55_multichannel_bass_management pr55_subwoofer_tuning pr56_headphone_dsp \
    pr57_binaural_renderer pr60_nchannel_transport \
    pr60_coreaudio_transport pr66_head_tracking; do
    harness "$name" "${STRICT[@]}" -O2 -I"$RT" -Icore/include "ci/validate_$name.c" -lm
done
# Stereo realtime kernel and bridge contracts (PR35, PR38, PR41).
harness pr35_denoiser_bounded_reset "${STRICT[@]}" -I"$RT" -Icore/include ci/validate_pr35_denoiser_bounded_reset.c
harness pr35_denoiser_validated_fastpath "${STRICT[@]}" -I"$RT" -Icore/include ci/validate_pr35_denoiser_validated_fastpath.c
harness pr35_disabled_dsp_fastpath "${STRICT[@]}" -include stddef.h -I"$RT" -Icore/include ci/validate_pr35_disabled_dsp_fastpath.c \
    -lm
harness pr35_protection_sparse_reset "${STRICT[@]}" -I"$RT" -Icore/include ci/validate_pr35_protection_sparse_reset.c
# shellcheck disable=SC2086
harness pr35_transition_ack "${STRICT[@]}" -O2 -include stddef.h -I"$RT" -Icore/include ci/validate_pr35_transition_ack.c $ALL_RT \
    -Icore/include ${CORE_OBJS[@]+"${CORE_OBJS[@]}"} -lc++ -framework Accelerate -framework CoreAudio
# shellcheck disable=SC2086
harness e6_nchannel_graph "${STRICT[@]}" -O2 -include stddef.h -I"$RT" -Icore/include ci/harness_e6_nchannel_graph.c $ALL_RT \
    -Icore/include ${CORE_OBJS[@]+"${CORE_OBJS[@]}"} -lc++ -framework Accelerate -framework CoreAudio
# shellcheck disable=SC2086
harness e8_routed_output "${STRICT[@]}" -O2 -include stddef.h -I"$RT" -Icore/include ci/harness_e8_routed_output.c $ALL_RT \
    -Icore/include ${CORE_OBJS[@]+"${CORE_OBJS[@]}"} -lc++ -framework Accelerate -framework CoreAudio
# E23 K1b: the realtime callbacks of both bridges allocate nothing (malloc logger armed around the IOProcs).
# shellcheck disable=SC2086
harness e23_bridge_alloc "${STRICT[@]}" -O2 -include stddef.h -I"$RT" -Icore/include ci/harness_e23_bridge_alloc.c $ALL_RT \
    -Icore/include ${CORE_OBJS[@]+"${CORE_OBJS[@]}"} -lc++ -framework Accelerate -framework CoreAudio
# E23 K2 leftovers (E20 G9, G44): the output callback flushes subnormals through the core scope and restores the
# caller's mode; the realtime sources build with -Werror=function-effects, so both IOProcs are verified nonblocking.
# shellcheck disable=SC2086
harness e23_bridge_fpenv "${STRICT[@]}" -Wno-unknown-warning-option -Werror=function-effects -O2 -include stddef.h \
    -I"$RT" -Icore/include ci/harness_e23_bridge_fpenv.c $ALL_RT \
    -Icore/include ${CORE_OBJS[@]+"${CORE_OBJS[@]}"} -lc++ -framework Accelerate -framework CoreAudio
# shellcheck disable=SC2086
harness e6_shutdown_fade "${STRICT[@]}" -O2 -include stddef.h -I"$RT" -Icore/include ci/harness_e6_shutdown_fade.c $ALL_RT \
    -Icore/include ${CORE_OBJS[@]+"${CORE_OBJS[@]}"} -lc++ -framework Accelerate -framework CoreAudio
# shellcheck disable=SC2086
harness e21_nchannel_gain "${STRICT[@]}" -O2 -include stddef.h -I"$RT" -Icore/include ci/harness_e21_nchannel_gain.c $ALL_RT \
    -Icore/include ${CORE_OBJS[@]+"${CORE_OBJS[@]}"} -lc++ -framework Accelerate -framework CoreAudio
# shellcheck disable=SC2086
harness pr38_denoiser_advanced "${STRICT[@]}" -O2 -include stddef.h -I"$RT" -Icore/include ci/validate_pr38_denoiser_advanced.c $ALL_RT_NO_BRIDGE \
    ${CORE_OBJS[@]+"${CORE_OBJS[@]}"} -lc++ -framework Accelerate
# shellcheck disable=SC2086
harness pr41_same_device_output_map "${STRICT[@]}" -O2 -include stddef.h -I"$RT" -Icore/include ci/validate_pr41_same_device_output_map.c $ALL_RT \
    -Icore/include ${CORE_OBJS[@]+"${CORE_OBJS[@]}"} -lc++ -framework Accelerate -framework CoreAudio

# shellcheck disable=SC2086
harness e28_route_meter "${STRICT[@]}" -O2 -include stddef.h -I"$RT" -Icore/include ci/harness_e28_route_meter.c $ALL_RT \
    -Icore/include ${CORE_OBJS[@]+"${CORE_OBJS[@]}"} -lc++ -framework Accelerate -framework CoreAudio

# shellcheck disable=SC2086
harness e28_loudness_capture "${STRICT[@]}" -O2 -include stddef.h -I"$RT" -Icore/include ci/harness_e28_loudness_capture.c $ALL_RT \
    -Icore/include ${CORE_OBJS[@]+"${CORE_OBJS[@]}"} -lc++ -framework Accelerate -framework CoreAudio

# E21 S14 part 4 (G86): the same harness under ThreadSanitizer, so the release/acquire publication of the late-allocated
# loudness planes (SetDemand on the consumer thread, BeginBlock on the callback thread) is checked by the sanitizer and not
# only by review. The core's loudness_capture object is rebuilt with -fsanitize=thread (its stores are the ones to see);
# the rest of the core objects stay uninstrumented. Nightly and PR runs both reach this through run_harnesses.sh.
if selected e28_loudness_capture_tsan && [ "$CORE_OK" = 1 ]; then
    tsan_obj="$OUT/n60_program_loudness_capture_tsan.o"
    tsan_objs=()
    for obj in ${CORE_OBJS[@]+"${CORE_OBJS[@]}"}; do
        [ "$obj" = "$OUT/n60_program_loudness_capture.o" ] || tsan_objs+=("$obj")
    done
    if clang++ -std=c++20 -O1 -g -fsanitize=thread -Wno-unknown-warning-option -fno-exceptions -fno-rtti -Icore/include -Icore/src \
        -c core/src/program/loudness_capture.cpp -o "$tsan_obj"; then
        # shellcheck disable=SC2086
        harness e28_loudness_capture_tsan "${STRICT[@]}" -O1 -g -fsanitize=thread -include stddef.h -I"$RT" -Icore/include \
            ci/harness_e28_loudness_capture.c $ALL_RT "$tsan_obj" ${tsan_objs[@]+"${tsan_objs[@]}"} -lc++ -framework Accelerate -framework CoreAudio
    else
        failed+=(e28_loudness_capture_tsan)
    fi
fi

# Adaptive-rate transport (PR69-71).
harness pr69_adaptive_src "${STRICT[@]}" -O2 -I"$RT" -Icore/include ci/validate_pr69_adaptive_src.c -lm
harness pr70_stereo_transport_sim "${STRICT[@]}" -O2 -I"$RT" -Icore/include ci/validate_pr70_stereo_transport_sim.c -lm
harness pr71_nchannel_adaptive_src "${STRICT[@]}" -O2 -I"$RT" -Icore/include ci/validate_pr71_nchannel_adaptive_src.c -lm

# MIMO room treatment (PR73-74; PR77 live integration deleted in E23 K3 part 2b).
# PR59 spatial maths and the MIMO headers are core C++ now (E21 S12 part 9), so these link libn60core.
if selected pr59_advanced_spatial || selected pr73_mimo_room_treatment || selected pr74_mimo_fir_runtime; then
    build_core_objs
fi
for name in pr59_advanced_spatial pr73_mimo_room_treatment pr74_mimo_fir_runtime; do
    # shellcheck disable=SC2086
    harness "$name" "${STRICT[@]}" -O2 -I"$RT" -Icore/include "ci/validate_$name.c" \
        ${CORE_OBJS[@]+"${CORE_OBJS[@]}"} -lc++ -lm
done

# Audio Unit rack exchange and stage-fault containment (PR82, PR84A).
# The exchange feeds the core's rack level tap (E33 G118), so these link libn60core.
if selected pr82_audio_unit_rack_exchange || selected pr84a_audio_unit_stage_fault_gate; then
    build_core_objs
fi
for name in pr82_audio_unit_rack_exchange pr84a_audio_unit_stage_fault_gate; do
    # shellcheck disable=SC2086
    harness "$name" "${STRICT[@]}" -O2 -I"$RT" -Icore/include "ci/validate_$name.c" \
        "$RT/N60AudioUnitRackExchange.c" "$RT/N60AudioUnitLiveRackBridge.c" \
        ${CORE_OBJS[@]+"${CORE_OBJS[@]}"} -lc++ -framework Accelerate -lm
done

# SOFA/AES69 macOS bridge (PR85, E21 G66b): file read plus the core's in-house decoder; behaviour checked on the generated fixtures.
SOFA=NotchSixty/Audio/SOFA
SOFA_OBJS=()
for unit in sofa_document sofa_file hdf5_reader inflate; do
    if ! clang++ -std=c++20 -O2 -Wall -Wextra -Werror -fno-exceptions -fno-rtti -Icore/include -Icore/src -c "core/src/sofa/$unit.cpp" -o "$OUT/n60_$unit.o"; then
        echo "failed to compile $unit" >&2
        exit 1
    fi
    SOFA_OBJS+=("$OUT/n60_$unit.o")
done
harness pr85_sofa_bridge -std=gnu11 -O2 -Wall -Wextra -I"$SOFA" -Icore/include \
    ci/validate_pr85_sofa_bridge.c "$SOFA/N60SOFABridge.c" "${SOFA_OBJS[@]}" -lc++ -lm

# Output timing (PR96), FIR runtimes (PR107), realtime resource soak (PR101).
harness pr96_output_timing_smoke -std=c11 -I"$RT" -Icore/include -framework CoreAudio ci/pr96_output_timing_smoke.c
harness pr107_live_fir_render "${STRICT[@]}" -O2 -I"$RT" -Icore/include ci/validate_pr107_live_fir_render.c -lm
harness pr107_program_fir_runtime "${STRICT[@]}" -O2 -I"$RT" -Icore/include ci/validate_pr107_program_fir_runtime.c -lm
# shellcheck disable=SC2086
harness pr101_realtime_resource_soak "${STRICT[@]}" -O3 -arch arm64 -include stddef.h -I"$RT" -Icore/include \
    ci/validate_pr101_realtime_resource_soak.c $ALL_RT -Icore/include ${CORE_OBJS[@]+"${CORE_OBJS[@]}"} -lc++ -framework Accelerate -framework CoreAudio
