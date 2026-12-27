# Single list of libn60core sources, relative to core/. E21 S1.
# Read by core/CMakeLists.txt and, through ci/core_sources.sh, by every CI script. Add a new file here only.
set(N60_CORE_SOURCES
    src/graph.cpp src/idle.cpp src/shed.cpp src/snapshot.cpp src/fft.cpp src/stages_dsp.cpp src/conv/nufir.cpp src/stages_system.cpp
    src/stages_matrix.cpp src/stages_generator.cpp src/stages_cleanup.cpp src/stages_image.cpp src/stages_loudness.cpp
    src/stages_multiband.cpp src/stages_restore.cpp src/stages_route.cpp src/stages_mimo.cpp src/fold.cpp src/host.cpp src/layout.cpp src/resample.cpp
    src/measure/offline_fft.cpp src/measure/ess.cpp src/measure/deconvolve.cpp src/measure/reference_room.cpp
    src/measure/timing.cpp src/measure/offset.cpp src/measure/loopback.cpp src/measure/excitation.cpp src/measure/moving_average.cpp src/measure/level_series.cpp src/measure/multitone.cpp src/measure/twotone.cpp src/measure/distortion.cpp src/measure/decay.cpp src/measure/waterfall.cpp
    src/measure/monitor_ring.cpp src/measure/spl.cpp src/measure/rta.cpp src/measure/predict.cpp src/measure/room_analysis.cpp src/measure/spectrum.cpp src/measure/analysis_meters.cpp src/measure/spectrogram.cpp src/measure/shell_stats.cpp src/measure/closeout_maths.cpp src/measure/dualfft.cpp src/measure/program_source.cpp src/measure/lab_stats.cpp src/measure/ambient_unmask.cpp src/measure/room_lab.cpp src/measure/capture_shaping.cpp src/measure/lab_recommend.cpp src/mimo/design.cpp src/mimo/mimo_shell_maths.cpp src/correct/suggest.cpp
    src/correct/minphase.cpp src/correct/design.cpp src/correct/synth.cpp src/correct/bass.cpp src/correct/room_design.cpp src/correct/intelligent_target.cpp src/correct/calibration_align.cpp
    src/correct/multisub_search.cpp src/correct/multisub_optimize.cpp src/abi.cpp src/xover/xover.cpp src/xover/align.cpp src/xover/phase_comp.cpp src/headroom/headroom.cpp src/eqfit/eqfit.cpp src/eqmatched.cpp src/eq_linear_phase.cpp src/export.cpp
    src/speaker/correction.cpp src/speaker/candidates.cpp src/speaker/crossover.cpp src/speaker/characterise.cpp src/speaker/verify.cpp
    src/anc_design/seat_design.cpp src/anc_design/fir_compile.cpp src/anc_design/clock_upstream.cpp src/anc_design/ambient.cpp src/anc_design/quiet_zone.cpp src/anc_design/shell_maths.cpp
    src/vd_ring.cpp src/vd_forward.cpp src/hrtf.cpp src/xtc/design.cpp src/xtc/stage.cpp src/xtc/surround.cpp src/roommodel/interpolate.cpp src/roommodel/locate.cpp src/upmix/upmix.cpp src/upmix/stage.cpp src/restore_hpr/separator.cpp src/restore_hpr/stage.cpp
    src/anc/fxlms.cpp src/anc/remote_tonal.cpp src/anc/anc_guard.cpp src/anc/ff_live.cpp src/anc/ff_echo.cpp
    src/anc/ff_shadow.cpp src/anc/ff_survey.cpp src/anc/anc_lane_feed.cpp
    src/program/program_layout.cpp src/program/program_transport_core.cpp src/program/bass_management.cpp
    src/program/program_lane.cpp src/program/program_fir.cpp src/program/live_nchannel_render_graph.cpp
    src/program/speaker_output_map.cpp src/stereo_copy.cpp src/program/capture_ring.cpp src/program/output_gate.cpp
    src/program/spatial.cpp src/program/fractional_delay.cpp src/program/mixed_phase.cpp src/program/dynamic_eq.cpp
    src/program/denoiser_snapshot.cpp src/program/dynamics_config.cpp
    src/program/channel_router.cpp src/program/downmix.cpp src/program/linked_dynamics.cpp src/program/dynamics_legacy_advanced.cpp
    src/program/protection.cpp src/program/spectral_denoiser.cpp src/program/adaptive_sample_rate.cpp src/conv/convolution.cpp
    src/program/headphone_dsp.cpp src/program/binaural_profile.cpp src/program/binaural_renderer.cpp src/program/head_tracking.cpp
    src/program/head_tracked_binaural_runtime.cpp src/program/loudness_capture.cpp src/program/speaker_driver_processing.cpp
    src/program/subwoofer_tuning.cpp
    src/eq_response.cpp src/eq_routing_response.cpp src/eq_peq_fit.cpp src/measure/loudness_meter.cpp src/measure/spectrum_display.cpp
    src/measure/seat_level.cpp src/rack_level.cpp
    src/sofa/sofa_document.cpp src/sofa/inflate.cpp src/sofa/hdf5_reader.cpp src/sofa/sofa_file.cpp
    src/clock/estimator.cpp src/clock/resampler.cpp src/clock/satellite.cpp src/clock/probe.cpp
    src/mimo/legacy_correction.cpp src/mimo/legacy_fir_runtime.cpp src/mimo/legacy_room_treatment.cpp
    src/correct/legacy_multisub_optimizer.cpp src/correct/legacy_multichannel_calibration.cpp src/correct/legacy_measurement_campaign.cpp
    src/speaker/legacy_correction_designer.cpp src/anc/ff_preview_fir.cpp src/anc/ff_deadline_bridge.cpp)
# C translation units of the core (existing C moved in, not rewritten): the Quiet Zone tonal runtime. Not read by ci/core_sources.sh,
# which lists C++ only; the CI scripts compile it by name.
set(N60_CORE_C_SOURCES src/anc/active_quiet_zone.c)
