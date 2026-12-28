# libn60core: portable engine core (E6 S2, E21). No Apple framework, no third-party code.
cmake_minimum_required(VERSION 3.20)
project(n60core LANGUAGES C CXX)

# E21 S1: core/sources.cmake is the one source list (ci/core_sources.sh reads it; the Xcode libn60core group is checked
# against it by the app-target XCTest N60CoreABITests, which calls one entry point per translation unit).
include(sources.cmake)
# E21 S3: N60_FFT_BACKEND picks the FFT implementation behind the one contract (src/fft.hpp, src/fft_backend.hpp):
# "vdsp" (core/platform/apple/fft_vdsp.cpp, Apple only, the default there) or "portable" (the in-house radix-2, the only
# choice elsewhere). Engine code never reads a flag; the choice is this build option.
if(APPLE)
  set(N60_FFT_BACKEND_DEFAULT vdsp)
else()
  set(N60_FFT_BACKEND_DEFAULT portable)
endif()
set(N60_FFT_BACKEND ${N60_FFT_BACKEND_DEFAULT} CACHE STRING "FFT backend: vdsp (Apple) or portable")
set_property(CACHE N60_FFT_BACKEND PROPERTY STRINGS vdsp portable)
if(NOT N60_FFT_BACKEND STREQUAL "vdsp" AND NOT N60_FFT_BACKEND STREQUAL "portable")
  message(FATAL_ERROR "N60_FFT_BACKEND must be vdsp or portable")
endif()
if(N60_FFT_BACKEND STREQUAL "vdsp" AND NOT APPLE)
  message(FATAL_ERROR "N60_FFT_BACKEND=vdsp needs an Apple platform")
endif()
set(N60_FFT_VDSP OFF)
if(N60_FFT_BACKEND STREQUAL "vdsp")
  set(N60_FFT_VDSP ON)
endif()
# E21 S15 part 3e: the Quiet Zone maths keep the old Swift operation order unfused on every compiler (the file's clang
# pragma covers Apple; this flag covers GCC, whose default fuses multiply-add).
# clang-cl rejects the GCC spelling (-Werror,-Wunknown-argument) and takes it as /clang:-ffp-contract=off.
if(CMAKE_CXX_COMPILER_ID STREQUAL "Clang" AND CMAKE_CXX_COMPILER_FRONTEND_VARIANT STREQUAL "MSVC")
  set(N60_FP_CONTRACT_OFF "/clang:-ffp-contract=off")
else()
  set(N60_FP_CONTRACT_OFF "-ffp-contract=off")
endif()
set_source_files_properties(src/anc_design/quiet_zone.cpp PROPERTIES COMPILE_OPTIONS "${N60_FP_CONTRACT_OFF}")
set_source_files_properties(src/anc_design/shell_maths.cpp PROPERTIES COMPILE_OPTIONS "${N60_FP_CONTRACT_OFF}")
set_source_files_properties(src/mimo/mimo_shell_maths.cpp PROPERTIES COMPILE_OPTIONS "${N60_FP_CONTRACT_OFF}")
# E21 S16 (G125): the Tikhonov lambda scale and the adaptive target generator keep the Swift operation order unfused.
set_source_files_properties(src/anc_design/seat_design.cpp PROPERTIES COMPILE_OPTIONS "${N60_FP_CONTRACT_OFF}")
set_source_files_properties(src/correct/intelligent_target.cpp PROPERTIES COMPILE_OPTIONS "${N60_FP_CONTRACT_OFF}")
set_source_files_properties(src/measure/closeout_maths.cpp PROPERTIES COMPILE_OPTIONS "${N60_FP_CONTRACT_OFF}")
set_source_files_properties(src/export.cpp PROPERTIES COMPILE_OPTIONS "${N60_FP_CONTRACT_OFF}")
# Each source compiles once. n60core_objs holds every source except shell_maths.cpp; n60core is those objects plus
# shell_maths.cpp, and the shell-maths test (allocation-failure hook) is those same objects plus a hooks copy of
# shell_maths.cpp, so no symbol is defined twice at link time on any linker (lld-link included).
set(N60_OBJS_SOURCES ${N60_CORE_SOURCES})
list(REMOVE_ITEM N60_OBJS_SOURCES src/anc_design/shell_maths.cpp)
add_library(n60core_objs OBJECT ${N60_OBJS_SOURCES} ${N60_CORE_C_SOURCES})
file(WRITE ${CMAKE_CURRENT_BINARY_DIR}/shell_maths_hooks.cpp
  "#define N60_CORE_TEST_HOOKS 1\n#include \"${CMAKE_CURRENT_SOURCE_DIR}/src/anc_design/shell_maths.cpp\"\n")
set_source_files_properties(${CMAKE_CURRENT_BINARY_DIR}/shell_maths_hooks.cpp PROPERTIES COMPILE_OPTIONS "${N60_FP_CONTRACT_OFF}")
add_library(n60core_shell_maths_hooks OBJECT ${CMAKE_CURRENT_BINARY_DIR}/shell_maths_hooks.cpp)
add_library(n60core STATIC $<TARGET_OBJECTS:n60core_objs> src/anc_design/shell_maths.cpp)
if(N60_FFT_VDSP)
  target_sources(n60core_objs PRIVATE platform/apple/fft_vdsp.cpp)
endif()
foreach(N60_T n60core_objs n60core n60core_shell_maths_hooks)
if(N60_FFT_VDSP)
  # PUBLIC so a test that includes src/fft_backend.hpp sees the vdsp declarations the library defines.
  target_compile_definitions(${N60_T} PUBLIC N60_FFT_VDSP=1)
  target_link_libraries(${N60_T} PUBLIC "-framework Accelerate")
endif()
target_compile_features(${N60_T} PUBLIC cxx_std_20)
target_include_directories(${N60_T} PUBLIC include)
target_include_directories(${N60_T} PRIVATE src)
# E21 S1: one flag set per toolchain family. clang and gcc style on Linux and macOS; clang-cl (MSVC command line) on
# Windows, where /W4 is -Wall -Wextra, /WX is -Werror, /EHs-c- turns exceptions off and /GR- turns RTTI off.
if(MSVC)
  target_compile_options(${N60_T} PRIVATE /W4 /WX /EHs-c- /GR- -Wno-unknown-warning-option -Werror=function-effects)
  target_compile_definitions(${N60_T} PRIVATE _CRT_SECURE_NO_WARNINGS NOMINMAX _USE_MATH_DEFINES)
  # M_PI and friends come from <math.h> only with _USE_MATH_DEFINES on MSVC; the tests use them too.
  add_compile_definitions(_USE_MATH_DEFINES)
  set(N60_M "")
else()
  target_compile_options(${N60_T} PRIVATE -Wall -Wextra -Werror -Wno-unknown-warning-option -Werror=function-effects -fno-exceptions -fno-rtti)
  set(N60_M m)
endif()

# E20 S10 part 6 (G17, owner decision 13 Nov 2026): x86-64 builds default to FMA3. -mfma makes simd::fma one fused operation
# (the narrowest flag that gives it), -mavx2 allows 256-bit moves; pre-Haswell x86 is not supported and every Intel Mac that can
# run macOS 26 has FMA3. The fused result is not bit-identical to a non-FMA x86 build (arm64 is fused too, so it matches arm64
# rounding). Pass -DN60_X86_FMA=OFF to build the SSE2 baseline (simd::fma then falls back to libm per element).
option(N60_X86_FMA "Build the engine core with FMA3 on x86-64" ON)
if(N60_X86_FMA AND CMAKE_SYSTEM_PROCESSOR MATCHES "x86_64|AMD64")
  target_compile_options(${N60_T} PRIVATE -mfma -mavx2)
endif()
endforeach()
# E21 S1: the tests' scalar references must round like the engine. The engine is built with FMA (above); a reference compiled
# without it differs in the last bit on x86 (test_stereo_bass "bit for bit"), so every test target gets the same flags.
if(N60_X86_FMA AND CMAKE_SYSTEM_PROCESSOR MATCHES "x86_64|AMD64")
  add_compile_options(-mfma -mavx2)
endif()

enable_testing()
# E21 S3: with the vdsp backend as the default, a second copy of the library (n60core_portable) keeps the in-house FFT
# tested on macOS: the FFT contract, test_conv, test_measure_fft and the graph parity suite also run against it, and
# test_fft_backend compares the two backends in one process.
if(N60_FFT_VDSP)
  add_library(n60core_portable STATIC ${N60_CORE_SOURCES} ${N60_CORE_C_SOURCES})
  target_compile_features(n60core_portable PUBLIC cxx_std_20)
  target_include_directories(n60core_portable PUBLIC include)
  target_include_directories(n60core_portable PRIVATE src)
  get_target_property(N60_CORE_OPTS n60core COMPILE_OPTIONS)
  get_target_property(N60_CORE_DEFS n60core COMPILE_DEFINITIONS)
  if(N60_CORE_OPTS)
    target_compile_options(n60core_portable PRIVATE ${N60_CORE_OPTS})
  endif()
  if(N60_CORE_DEFS)
    list(REMOVE_ITEM N60_CORE_DEFS N60_FFT_VDSP=1)
    if(N60_CORE_DEFS)
      target_compile_definitions(n60core_portable PRIVATE ${N60_CORE_DEFS})
    endif()
  endif()
endif()
# E21 S1: n60/n60.h as C and n60_core_abi.
add_executable(n60core_core_abi_test tests/test_core_abi.c)
set_target_properties(n60core_core_abi_test PROPERTIES C_STANDARD 11 LINKER_LANGUAGE CXX)
target_link_libraries(n60core_core_abi_test PRIVATE n60core)
add_test(NAME n60core_core_abi COMMAND n60core_core_abi_test)
add_executable(n60core_graph_test tests/test_graph.c)
set_target_properties(n60core_graph_test PROPERTIES C_STANDARD 11)
target_link_libraries(n60core_graph_test PRIVATE n60core ${N60_M})
set_target_properties(n60core_graph_test PROPERTIES LINKER_LANGUAGE CXX)
add_test(NAME n60core_graph COMMAND n60core_graph_test)

find_package(Threads REQUIRED)
# E21 G3: test_stages.c and test_parallel.cpp have Win32 thread and affinity paths, so Windows builds them too.
add_executable(n60core_stages_test tests/test_stages.c)
set_target_properties(n60core_stages_test PROPERTIES C_STANDARD 11 LINKER_LANGUAGE CXX)
target_link_libraries(n60core_stages_test PRIVATE n60core ${N60_M} Threads::Threads)
add_test(NAME n60core_stages COMMAND n60core_stages_test)

add_executable(n60core_alloc_test tests/test_alloc.cpp)
target_include_directories(n60core_alloc_test PRIVATE src)
target_link_libraries(n60core_alloc_test PRIVATE n60core)
add_test(NAME n60core_alloc COMMAND n60core_alloc_test)

add_executable(n60core_precision_audit_test tests/test_precision_audit.cpp)
target_link_libraries(n60core_precision_audit_test PRIVATE n60core)
add_test(NAME n60core_precision_audit COMMAND n60core_precision_audit_test)

add_executable(n60core_fpenv_test tests/test_fpenv.cpp)
target_link_libraries(n60core_fpenv_test PRIVATE n60core)
target_include_directories(n60core_fpenv_test PRIVATE src)
add_test(NAME n60core_fpenv COMMAND n60core_fpenv_test)
add_executable(n60core_protection_halfband_test tests/test_protection_halfband.cpp)
target_link_libraries(n60core_protection_halfband_test PRIVATE n60core)
add_test(NAME n60core_protection_halfband COMMAND n60core_protection_halfband_test)
add_executable(n60core_binaural_tail_test tests/test_binaural_tail.cpp)
target_link_libraries(n60core_binaural_tail_test PRIVATE n60core)
add_test(NAME n60core_binaural_tail COMMAND n60core_binaural_tail_test)
add_executable(n60core_binaural_interp_test tests/test_binaural_interp.cpp)
target_link_libraries(n60core_binaural_interp_test PRIVATE n60core)
add_test(NAME n60core_binaural_interp COMMAND n60core_binaural_interp_test)
add_executable(n60core_parallel_test tests/test_parallel.cpp)
target_link_libraries(n60core_parallel_test PRIVATE n60core Threads::Threads)
add_test(NAME n60core_parallel COMMAND n60core_parallel_test)
# E20 S6b (G26): the same test pinned to two cores, three workers plus the render thread contending for them.
add_test(NAME n60core_parallel_two_cores COMMAND n60core_parallel_test)
set_tests_properties(n60core_parallel_two_cores PROPERTIES ENVIRONMENT "N60_PARALLEL_TEST_CPUS=2;N60_PARALLEL_TEST_LITE=1")

add_executable(n60core_legacy_c_ports_test tests/test_legacy_c_ports.cpp)
target_link_libraries(n60core_legacy_c_ports_test PRIVATE n60core)
add_test(NAME n60core_legacy_c_ports COMMAND n60core_legacy_c_ports_test)

add_executable(n60core_protection_parallel_test tests/test_protection_parallel.cpp)
target_link_libraries(n60core_protection_parallel_test PRIVATE n60core Threads::Threads)
add_test(NAME n60core_protection_parallel COMMAND n60core_protection_parallel_test)

add_executable(n60core_simd_parity_test tests/test_simd_parity.cpp)
target_link_libraries(n60core_simd_parity_test PRIVATE n60core)
target_include_directories(n60core_simd_parity_test PRIVATE src)
add_test(NAME n60core_simd_parity COMMAND n60core_simd_parity_test check)

add_executable(n60core_fxlms_simd_test tests/test_fxlms_simd.cpp)
target_link_libraries(n60core_fxlms_simd_test PRIVATE n60core)
target_include_directories(n60core_fxlms_simd_test PRIVATE src)
add_test(NAME n60core_fxlms_simd COMMAND n60core_fxlms_simd_test check)

add_executable(n60core_speaker_bus_block_test tests/test_speaker_bus_block.cpp)
target_link_libraries(n60core_speaker_bus_block_test PRIVATE n60core)
add_test(NAME n60core_speaker_bus_block COMMAND n60core_speaker_bus_block_test)

add_executable(n60core_stereo_copy_test tests/test_stereo_copy.cpp)
target_link_libraries(n60core_stereo_copy_test PRIVATE n60core)
add_test(NAME n60core_stereo_copy COMMAND n60core_stereo_copy_test)

add_executable(n60core_fft_conv_test tests/test_fft_conv.cpp)
target_link_libraries(n60core_fft_conv_test PRIVATE n60core)
target_include_directories(n60core_fft_conv_test PRIVATE src)
add_test(NAME n60core_fft_conv COMMAND n60core_fft_conv_test check)

add_executable(n60core_dsp_test tests/test_dsp.c)
set_target_properties(n60core_dsp_test PROPERTIES C_STANDARD 11 LINKER_LANGUAGE CXX)
target_link_libraries(n60core_dsp_test PRIVATE n60core ${N60_M})
add_test(NAME n60core_dsp COMMAND n60core_dsp_test)

add_executable(n60core_system_test tests/test_system.c)
set_target_properties(n60core_system_test PROPERTIES C_STANDARD 11 LINKER_LANGUAGE CXX)
target_link_libraries(n60core_system_test PRIVATE n60core ${N60_M})
add_test(NAME n60core_system COMMAND n60core_system_test)

add_executable(n60core_ambient_sections_test tests/test_ambient_sections.c)
set_target_properties(n60core_ambient_sections_test PROPERTIES C_STANDARD 11 LINKER_LANGUAGE CXX)
target_link_libraries(n60core_ambient_sections_test PRIVATE n60core ${N60_M})
add_test(NAME n60core_ambient_sections COMMAND n60core_ambient_sections_test)
add_executable(n60core_ambient_carry_test tests/test_ambient_carry.c)
set_target_properties(n60core_ambient_carry_test PROPERTIES C_STANDARD 11 LINKER_LANGUAGE CXX)
target_link_libraries(n60core_ambient_carry_test PRIVATE n60core ${N60_M})
add_test(NAME n60core_ambient_carry COMMAND n60core_ambient_carry_test)

add_executable(n60core_external_test tests/test_external.c)
set_target_properties(n60core_external_test PROPERTIES C_STANDARD 11 LINKER_LANGUAGE CXX)
target_link_libraries(n60core_external_test PRIVATE n60core ${N60_M})
add_test(NAME n60core_external COMMAND n60core_external_test)

add_executable(n60core_rebuild_test tests/test_rebuild.c)
set_target_properties(n60core_rebuild_test PROPERTIES C_STANDARD 11 LINKER_LANGUAGE CXX)
target_link_libraries(n60core_rebuild_test PRIVATE n60core ${N60_M})
add_test(NAME n60core_rebuild COMMAND n60core_rebuild_test)

add_executable(n60core_denoiser_carry_test tests/test_denoiser_carry.c)
set_target_properties(n60core_denoiser_carry_test PROPERTIES C_STANDARD 11 LINKER_LANGUAGE CXX)
target_link_libraries(n60core_denoiser_carry_test PRIVATE n60core ${N60_M})
add_test(NAME n60core_denoiser_carry COMMAND n60core_denoiser_carry_test)

add_executable(n60core_layout_test tests/test_layout.c)
set_target_properties(n60core_layout_test PROPERTIES C_STANDARD 11 LINKER_LANGUAGE CXX)
target_link_libraries(n60core_layout_test PRIVATE n60core ${N60_M})
add_test(NAME n60core_layout COMMAND n60core_layout_test)

add_executable(n60core_multisub_test tests/test_multisub.c)
set_target_properties(n60core_multisub_test PROPERTIES C_STANDARD 11 LINKER_LANGUAGE CXX)
target_link_libraries(n60core_multisub_test PRIVATE n60core ${N60_M})
add_test(NAME n60core_multisub COMMAND n60core_multisub_test)

add_executable(n60core_readbacks_test tests/test_readbacks.c)
set_target_properties(n60core_readbacks_test PROPERTIES C_STANDARD 11 LINKER_LANGUAGE CXX)
target_link_libraries(n60core_readbacks_test PRIVATE n60core ${N60_M})
add_test(NAME n60core_readbacks COMMAND n60core_readbacks_test)
add_executable(n60core_rider_test tests/test_rider.cpp)
target_link_libraries(n60core_rider_test PRIVATE n60core)
add_test(NAME n60core_rider COMMAND n60core_rider_test)

# E23 T2: graph output against the frozen kernel corpus (tests/e23_corpus.h). Portable: no NotchSixty sources, so they run on
# Linux too. A -DN60_E23_WRITE_CORPUS build (kernel reference, Apple-only) regenerates the .inc files.
foreach(name cleanup fracdelay image)
  add_executable(n60core_${name}_parity_test tests/test_${name}_parity.c)
  set_target_properties(n60core_${name}_parity_test PROPERTIES C_STANDARD 11 LINKER_LANGUAGE CXX)
  target_link_libraries(n60core_${name}_parity_test PRIVATE n60core ${N60_M})
  add_test(NAME n60core_${name}_parity COMMAND n60core_${name}_parity_test)
endforeach()

# E11 S1: measurement core (n60/measure.h). The tests reach the internal offline FFT, so they see src/.
add_executable(n60core_measure_fft_test tests/test_measure_fft.cpp)
target_include_directories(n60core_measure_fft_test PRIVATE src)
target_link_libraries(n60core_measure_fft_test PRIVATE n60core)
add_test(NAME n60core_measure_fft COMMAND n60core_measure_fft_test)

add_executable(n60core_measure_test tests/test_measure.cpp)
target_include_directories(n60core_measure_test PRIVATE src)
target_link_libraries(n60core_measure_test PRIVATE n60core)
add_test(NAME n60core_measure COMMAND n60core_measure_test)
# E21 S14 part 2 (G6, G78): power spectrum, spectrum plan and linear convolution (measure v9).
add_executable(n60core_measure_spectrum_test tests/test_measure_spectrum.cpp)
target_link_libraries(n60core_measure_spectrum_test PRIVATE n60core)
add_test(NAME n60core_measure_spectrum COMMAND n60core_measure_spectrum_test)

# E11 S2: timing reference and repeat averaging.
add_executable(n60core_measure_timing_test tests/test_measure_timing.cpp)
target_link_libraries(n60core_measure_timing_test PRIVATE n60core)
add_test(NAME n60core_measure_timing COMMAND n60core_measure_timing_test)

# E11 S3: distortion (H2-H5) and decay (EDT, T20, T30, RT60).
add_executable(n60core_measure_analysis_test tests/test_measure_analysis.cpp)
target_link_libraries(n60core_measure_analysis_test PRIVATE n60core)
add_test(NAME n60core_measure_analysis COMMAND n60core_measure_analysis_test)

# E19 S1: predicted treated IR and per-source modes in the reference room.
add_executable(n60core_measure_predict_test tests/test_measure_predict.cpp)
target_link_libraries(n60core_measure_predict_test PRIVATE n60core)
add_test(NAME n60core_measure_predict COMMAND n60core_measure_predict_test)

# E11 S4: waterfall (CSD) and spectrogram.
add_executable(n60core_measure_waterfall_test tests/test_measure_waterfall.cpp)
target_link_libraries(n60core_measure_waterfall_test PRIVATE n60core)
add_test(NAME n60core_measure_waterfall COMMAND n60core_measure_waterfall_test)

# E21 S5: room response analysis and program spectrum.
add_executable(n60core_measure_room_analysis_test tests/test_measure_room_analysis.cpp)
target_link_libraries(n60core_measure_room_analysis_test PRIVATE n60core)
add_test(NAME n60core_measure_room_analysis COMMAND n60core_measure_room_analysis_test)

# E21 S15 part 2: analysis meters, stereo view, channel mix and peak (measure v12).
add_executable(n60core_measure_meters_test tests/test_measure_meters.cpp)
target_link_libraries(n60core_measure_meters_test PRIVATE n60core)
add_test(NAME n60core_measure_meters COMMAND n60core_measure_meters_test)

# E21 S15 part 3b: EQ response and headroom maths (graph functions), programme loudness meter and spectrum display (measure v14).
add_executable(n60core_eq_response_test tests/test_eq_response.cpp)
target_link_libraries(n60core_eq_response_test PRIVATE n60core)
add_test(NAME n60core_eq_response COMMAND n60core_eq_response_test)
add_executable(n60core_measure_loudness_test tests/test_measure_loudness.cpp)
target_link_libraries(n60core_measure_loudness_test PRIVATE n60core)
add_test(NAME n60core_measure_loudness COMMAND n60core_measure_loudness_test)

# E11 S7: generator stage (ABI v14).
add_executable(n60core_generator_test tests/test_generator.cpp)
target_include_directories(n60core_generator_test PRIVATE src)
target_link_libraries(n60core_generator_test PRIVATE n60core)
add_test(NAME n60core_generator COMMAND n60core_generator_test)

# E38 S1: moving-microphone average (measure ABI v7) and the band generators (graph ABI v56).
add_executable(n60core_moving_average_test tests/test_moving_average.cpp)
target_include_directories(n60core_moving_average_test PRIVATE src tests)
target_link_libraries(n60core_moving_average_test PRIVATE n60core)
add_test(NAME n60core_moving_average COMMAND n60core_moving_average_test)

# E11 S12: distortion and compression against level, multitone distortion (measure ABI v8).
add_executable(n60core_measure_level_test tests/test_measure_level.cpp)
target_include_directories(n60core_measure_level_test PRIVATE src tests)
target_link_libraries(n60core_measure_level_test PRIVATE n60core)
add_test(NAME n60core_measure_level COMMAND n60core_measure_level_test)

# E38 I15 S34: two-tone IMD and DFD (measure ABI v29).
add_executable(n60core_measure_twotone_test tests/test_measure_twotone.cpp)
target_include_directories(n60core_measure_twotone_test PRIVATE src tests)
target_link_libraries(n60core_measure_twotone_test PRIVATE n60core)
add_test(NAME n60core_measure_twotone COMMAND n60core_measure_twotone_test)

# E19 S12c-sub: probe feed stage (ABI v51).
add_executable(n60core_probe_feed_test tests/test_probe_feed.cpp)
target_include_directories(n60core_probe_feed_test PRIVATE src)
target_link_libraries(n60core_probe_feed_test PRIVATE n60core)
add_test(NAME n60core_probe_feed COMMAND n60core_probe_feed_test)

# E11 S8: input monitor ring, SPL meter and RTA.
add_executable(n60core_measure_monitor_test tests/test_measure_monitor.cpp)
target_link_libraries(n60core_measure_monitor_test PRIVATE n60core Threads::Threads)
add_test(NAME n60core_measure_monitor COMMAND n60core_measure_monitor_test)

# E10 S1: room-correction design core (n60/correct.h): FDW, minimum phase, mixed-phase synthesis, pre-ringing audit.
add_executable(n60core_correct_test tests/test_correct.cpp)
target_include_directories(n60core_correct_test PRIVATE src)
target_link_libraries(n60core_correct_test PRIVATE n60core)
add_test(NAME n60core_correct COMMAND n60core_correct_test)

# E10 S3: two-band ROOM_FIR stage (ABI v15).
add_executable(n60core_room_fir_test tests/test_room_fir.cpp)
target_link_libraries(n60core_room_fir_test PRIVATE n60core)
add_test(NAME n60core_room_fir COMMAND n60core_room_fir_test)

# E10 S6: joint bass optimiser (n60/correct.h section 5).
add_executable(n60core_correct_bass_test tests/test_correct_bass.cpp)
target_include_directories(n60core_correct_bass_test PRIVATE src)
target_link_libraries(n60core_correct_bass_test PRIVATE n60core)
add_test(NAME n60core_correct_bass COMMAND n60core_correct_bass_test)

# E38 S11: suggested crossover frequency and the optimiser's family and order (n60/correct.h section 10, ABI v11).
add_executable(n60core_correct_suggest_test tests/test_correct_suggest.cpp)
target_link_libraries(n60core_correct_suggest_test PRIVATE n60core)
add_test(NAME n60core_correct_suggest COMMAND n60core_correct_suggest_test)

# E8 S1: crossover filter library (n60/xover.h): Butterworth, Bessel, Linkwitz-Riley, Linkwitz transform.
add_executable(n60core_xover_test tests/test_xover.cpp)
target_link_libraries(n60core_xover_test PRIVATE n60core)
add_test(NAME n60core_xover COMMAND n60core_xover_test)

# E8 housekeeping: the engine crossover stages summed coherently at all eight rates (issue #121 evidence).
add_executable(n60core_xover_highrate_engine_test tests/test_xover_highrate_engine.cpp)
target_link_libraries(n60core_xover_highrate_engine_test PRIVATE n60core)
add_test(NAME n60core_xover_highrate_engine COMMAND n60core_xover_highrate_engine_test)

# E38 S8: crossover phase modes (BASS_MGMT linear and compensated, n60_xover_phase_comp_*) at the eight rates.
add_executable(n60core_xover_phase_test tests/test_xover_phase.cpp)
target_link_libraries(n60core_xover_phase_test PRIVATE n60core)
add_test(NAME n60core_xover_phase COMMAND n60core_xover_phase_test)

# E8 S2: ROUTE and XOVER graph stages (ABI v17).
add_executable(n60core_route_test tests/test_route.cpp)
target_include_directories(n60core_route_test PRIVATE src)
target_link_libraries(n60core_route_test PRIVATE n60core)
add_test(NAME n60core_route COMMAND n60core_route_test)

# E8 S8: near-field driver linearisation (n60_xover_linearise_*).
add_executable(n60core_xover_linearise_test tests/test_xover_linearise.cpp)
target_link_libraries(n60core_xover_linearise_test PRIVATE n60core)
add_test(NAME n60core_xover_linearise COMMAND n60core_xover_linearise_test)

# E8 S7: linear-phase FIR crossovers (n60_xover_fir_*, N60_STAGE_DRIVER_FIR).
add_executable(n60core_xover_fir_test tests/test_xover_fir.cpp)
target_link_libraries(n60core_xover_fir_test PRIVATE n60core)
add_test(NAME n60core_xover_fir COMMAND n60core_xover_fir_test)

# E8 S15: measured alignment (n60_xover_align_*).
add_executable(n60core_xover_align_test tests/test_xover_align.cpp)
target_link_libraries(n60core_xover_align_test PRIVATE n60core)
add_test(NAME n60core_xover_align COMMAND n60core_xover_align_test)

# E9 S4: designer single-band caps (n60/correct.h ABI v4, n60/xover.h ABI v5).
add_executable(n60core_designer_caps_test tests/test_designer_caps.cpp)
target_link_libraries(n60core_designer_caps_test PRIVATE n60core)
add_test(NAME n60core_designer_caps COMMAND n60core_designer_caps_test)

# E8 A6a: multi-sub delay, gain and polarity search (n60/correct.h section 6).
add_executable(n60core_correct_multisub_test tests/test_correct_multisub.cpp)
target_link_libraries(n60core_correct_multisub_test PRIVATE n60core)
add_test(NAME n60core_correct_multisub COMMAND n60core_correct_multisub_test)

# E21 S6: room-correction FIR design maths (n60/correct.h section 7).
add_executable(n60core_room_design_test tests/test_room_design.cpp)
target_link_libraries(n60core_room_design_test PRIVATE n60core)
add_test(NAME n60core_room_design COMMAND n60core_room_design_test)

# E21 S16: closeout maths (measure v26, export v4).
add_executable(n60core_closeout_maths_test tests/test_closeout_maths.cpp)
target_link_libraries(n60core_closeout_maths_test PRIVATE n60core)
add_test(NAME n60core_closeout_maths COMMAND n60core_closeout_maths_test)

# E21 S16: adaptive target generator (n60/correct.h section 7b).
add_executable(n60core_correct_intelligent_target_test tests/test_correct_intelligent_target.cpp)
target_link_libraries(n60core_correct_intelligent_target_test PRIVATE n60core)
add_test(NAME n60core_correct_intelligent_target COMMAND n60core_correct_intelligent_target_test)

# E21 S7a: multichannel calibration alignment maths (n60/correct.h section 8).
add_executable(n60core_calibration_align_test tests/test_calibration_align.cpp)
target_link_libraries(n60core_calibration_align_test PRIVATE n60core)
add_test(NAME n60core_calibration_align COMMAND n60core_calibration_align_test)

# E21 S7b: multi-sub optimiser (n60/correct.h section 9).
add_executable(n60core_multisub_optimise_test tests/test_multisub_optimise.cpp)
target_link_libraries(n60core_multisub_optimise_test PRIVATE n60core)
add_test(NAME n60core_multisub_optimise COMMAND n60core_multisub_optimise_test)

add_executable(n60core_anc_actuators_test tests/test_anc_actuators.cpp)
target_link_libraries(n60core_anc_actuators_test PRIVATE n60core)
add_test(NAME n60core_anc_actuators COMMAND n60core_anc_actuators_test)

# E27 S2c: analyser taps (ABI v21).
add_executable(n60core_analyser_tap_test tests/test_analyser_tap.cpp)
target_link_libraries(n60core_analyser_tap_test PRIVATE n60core)
add_test(NAME n60core_analyser_tap COMMAND n60core_analyser_tap_test)

# E6 S12a: cleanup stage (DC, infrasonic, mains notch, hum detector).
add_executable(n60core_cleanup_test tests/test_cleanup.cpp)
target_link_libraries(n60core_cleanup_test PRIVATE n60core)
target_include_directories(n60core_cleanup_test PRIVATE src)
add_test(NAME n60core_cleanup COMMAND n60core_cleanup_test)

# E6 S12b: image (stereo mode, widener) and de-ess (de-harsh, de-esser) stages (ABI v23).
add_executable(n60core_image_test tests/test_image.cpp)
target_link_libraries(n60core_image_test PRIVATE n60core)
add_test(NAME n60core_image COMMAND n60core_image_test)

# E38 S27: the Mono switch (IMAGE true mono) sums, glides in and out, and carries across a swap.
add_executable(n60core_mono_toggle_test tests/test_mono_toggle.cpp)
target_link_libraries(n60core_mono_toggle_test PRIVATE n60core Threads::Threads)
add_test(NAME n60core_mono_toggle COMMAND n60core_mono_toggle_test)

# E38 S27 part 4: the crossfade law of a rebuild, its delay check, and edits that merge or are refused.
add_executable(n60core_fade_law_test tests/test_fade_law.cpp)
target_link_libraries(n60core_fade_law_test PRIVATE n60core)
add_test(NAME n60core_fade_law COMMAND n60core_fade_law_test)

# E6 S12f2: state carry across a swap, non-finite reset, corner precision.
add_executable(n60core_state_carry_test tests/test_state_carry.cpp)
target_link_libraries(n60core_state_carry_test PRIVATE n60core)
add_test(NAME n60core_state_carry COMMAND n60core_state_carry_test)

# E6 S12h: loudness and multiband carry, carry bytes charged to the budget, deferred-swap path.
add_executable(n60core_stage_carry2_test tests/test_stage_carry2.cpp)
target_include_directories(n60core_stage_carry2_test PRIVATE src)
target_link_libraries(n60core_stage_carry2_test PRIVATE n60core)
add_test(NAME n60core_stage_carry2 COMMAND n60core_stage_carry2_test)

# E6 S12h (G36): float image and de-ess stages against a double reference at 80 Hz and a 1000 ms release.
add_executable(n60core_image_precision_test tests/test_image_precision.cpp)
target_include_directories(n60core_image_precision_test PRIVATE src)
target_link_libraries(n60core_image_precision_test PRIVATE n60core)
add_test(NAME n60core_image_precision COMMAND n60core_image_precision_test)

# E28 S7a: compressor mix, link amount, detector, lookahead (ABI v33).
add_executable(n60core_comp_extras_test tests/test_comp_extras.cpp)
target_link_libraries(n60core_comp_extras_test PRIVATE n60core)
add_test(NAME n60core_comp_extras COMMAND n60core_comp_extras_test)
# E38 I10 S32: upward compression (graph ABI v66, measure ABI v28).
add_executable(n60core_comp_upward_test tests/test_comp_upward.cpp)
target_link_libraries(n60core_comp_upward_test PRIVATE n60core)
add_test(NAME n60core_comp_upward COMMAND n60core_comp_upward_test)
add_executable(n60core_exp_extras_test tests/test_exp_extras.cpp)
target_link_libraries(n60core_exp_extras_test PRIVATE n60core)
add_test(NAME n60core_exp_extras COMMAND n60core_exp_extras_test)

# E33 S5a: expander lookahead (ABI v41).
add_executable(n60core_exp_lookahead_test tests/test_exp_lookahead.cpp)
target_link_libraries(n60core_exp_lookahead_test PRIVATE n60core)
add_test(NAME n60core_exp_lookahead COMMAND n60core_exp_lookahead_test)

# E28 S7c: multiband bypass, solo, listen, detector and lookahead (ABI v37).
add_executable(n60core_mb_extras_test tests/test_mb_extras.cpp)
target_link_libraries(n60core_mb_extras_test PRIVATE n60core)
add_test(NAME n60core_mb_extras COMMAND n60core_mb_extras_test)

# E33 S5b: multiband with 2 to 5 bands (ABI v42).
add_executable(n60core_mb_nband_test tests/test_mb_nband.cpp)
target_link_libraries(n60core_mb_nband_test PRIVATE n60core)
target_include_directories(n60core_mb_nband_test PRIVATE tests)
add_test(NAME n60core_mb_nband COMMAND n60core_mb_nband_test)

# E38 S17: the HPR separator (core/src/restore_hpr).
add_executable(n60core_restore_hpr_split_test tests/test_restore_hpr_split.cpp)
target_link_libraries(n60core_restore_hpr_split_test PRIVATE n60core)
target_include_directories(n60core_restore_hpr_split_test PRIVATE src)
add_test(NAME n60core_restore_hpr_split COMMAND n60core_restore_hpr_split_test)
set_tests_properties(n60core_restore_hpr_split PROPERTIES COST 50)

# E28 G42: multiband band-pass tree (split mode, parameter 43).
add_executable(n60core_mb_split_test tests/test_mb_split.cpp)
target_link_libraries(n60core_mb_split_test PRIVATE n60core)
add_test(NAME n60core_mb_split COMMAND n60core_mb_split_test)

# E32 S4: gain-reduction telemetry without make-up, crossover edit crossfade, limiter lookahead toggle.
add_executable(n60core_e32_dynamics_core_test tests/test_e32_dynamics_core.cpp)
target_link_libraries(n60core_e32_dynamics_core_test PRIVATE n60core)
add_test(NAME n60core_e32_dynamics_core COMMAND n60core_e32_dynamics_core_test)
add_executable(n60core_e32_dynamics_sound_test tests/test_e32_dynamics_sound.cpp)
target_link_libraries(n60core_e32_dynamics_sound_test PRIVATE n60core)
add_test(NAME n60core_e32_dynamics_sound COMMAND n60core_e32_dynamics_sound_test)

add_executable(n60core_limiter_auto_release_test tests/test_limiter_auto_release.cpp)
target_link_libraries(n60core_limiter_auto_release_test PRIVATE n60core)
add_test(NAME n60core_limiter_auto_release COMMAND n60core_limiter_auto_release_test)

# E33 S21: fit EQ bands to a curve (n60/eqfit.h).
add_executable(n60core_eqfit_test tests/test_eqfit.cpp)
target_link_libraries(n60core_eqfit_test PRIVATE n60core)
add_test(NAME n60core_eqfit COMMAND n60core_eqfit_test)

# E33 S10: input overs at METER_IN (ABI v44).
add_executable(n60core_input_overs_test tests/test_input_overs.cpp)
target_link_libraries(n60core_input_overs_test PRIVATE n60core)
add_test(NAME n60core_input_overs COMMAND n60core_input_overs_test)

# E23 S6: n60_graph_prepare / n60_graph_publish_prepared (G11; append-only, no ABI bump).
add_executable(n60core_prepare_test tests/test_prepare.cpp)
target_link_libraries(n60core_prepare_test PRIVATE n60core)
add_test(NAME n60core_prepare COMMAND n60core_prepare_test)

# E23 S5a: idle render path (ABI v53).
add_executable(n60core_idle_test tests/test_idle.cpp)
target_link_libraries(n60core_idle_test PRIVATE n60core)
target_include_directories(n60core_idle_test PRIVATE src)
add_test(NAME n60core_idle COMMAND n60core_idle_test)

# E23 S5e: the graph rests after the audible tail while slow control state goes on settling; twin tests at every rate.
add_executable(n60core_idle_rest_test tests/test_idle_rest.cpp)
target_link_libraries(n60core_idle_rest_test PRIVATE n60core)
target_include_directories(n60core_idle_rest_test PRIVATE src)
find_package(Threads REQUIRED)
target_link_libraries(n60core_idle_rest_test PRIVATE Threads::Threads)
# Split so that no entry nears ctest's 1200 s limit (as one entry it took 1040 s on Linux and timed out on Windows).
# Together the entries are every case at every rate, plus the wake cost. Cases 0 and 1 are the heavy representative graphs.
foreach(case 0 1)
  add_test(NAME n60core_idle_rest_case${case}_low COMMAND n60core_idle_rest_test cases ${case} ${case} 0 5)
  add_test(NAME n60core_idle_rest_case${case}_352800 COMMAND n60core_idle_rest_test cases ${case} ${case} 6 6)
  add_test(NAME n60core_idle_rest_case${case}_384000 COMMAND n60core_idle_rest_test cases ${case} ${case} 7 7)
endforeach()
add_test(NAME n60core_idle_rest_case2 COMMAND n60core_idle_rest_test cases 2 2 0 7)
add_test(NAME n60core_idle_rest_case3_4 COMMAND n60core_idle_rest_test cases 3 4 0 7)
add_test(NAME n60core_idle_rest_case5_on COMMAND n60core_idle_rest_test cases 5 12 0 7)
# S5f: regime crossings, a rebuild during the rest, rider with clipper, centre leveler; and quiet programme.
add_test(NAME n60core_idle_rest_case13_14 COMMAND n60core_idle_rest_test cases 13 14 0 7)
add_test(NAME n60core_idle_rest_case15_on COMMAND n60core_idle_rest_test cases 15 -1 0 7)
add_test(NAME n60core_idle_rest_quiet_representative COMMAND n60core_idle_rest_test quiet 0)
add_test(NAME n60core_idle_rest_quiet_rider COMMAND n60core_idle_rest_test quiet 1)
add_test(NAME n60core_idle_rest_wake COMMAND n60core_idle_rest_test wake)

# E33 S13: LFE out of the compressor and expander detector, centre-aware dialogue leveler (ABI v45).
add_executable(n60core_surround_detector_test tests/test_surround_detector.cpp)
target_link_libraries(n60core_surround_detector_test PRIVATE n60core)
add_test(NAME n60core_surround_detector COMMAND n60core_surround_detector_test)

# E6 S12c: loudness (match, contour, dialogue leveler) stage (ABI v24).
add_executable(n60core_loudness_test tests/test_loudness.cpp)
target_link_libraries(n60core_loudness_test PRIVATE n60core)
add_test(NAME n60core_loudness COMMAND n60core_loudness_test)

# E30 S4: seat level calibration maths against the generator and the loudness meter (measure ABI v34).
add_executable(n60core_seat_level_test tests/test_seat_level.cpp)
target_link_libraries(n60core_seat_level_test PRIVATE n60core)
add_test(NAME n60core_seat_level COMMAND n60core_seat_level_test)

# E30 S5: volume limit and the headroom of the volume-following contour, against the LOUDNESS stage (measure ABI v35).
add_executable(n60core_volume_safety_test tests/test_volume_safety.cpp)
target_link_libraries(n60core_volume_safety_test PRIVATE n60core)
add_test(NAME n60core_volume_safety COMMAND n60core_volume_safety_test)

# E6 S12e: PEQ kernel types 8-10 and wide chains (ABI v26).
add_executable(n60core_peq_wide_test tests/test_peq_wide.cpp)
target_link_libraries(n60core_peq_wide_test PRIVATE n60core)
add_test(NAME n60core_peq_wide COMMAND n60core_peq_wide_test)

# E33 S26: matched EQ filters (graph ABI v47).
add_executable(n60core_eq_matched_test tests/test_eq_matched.cpp)
target_link_libraries(n60core_eq_matched_test PRIVATE n60core)
add_test(NAME n60core_eq_matched COMMAND n60core_eq_matched_test)

# E33 S27: linear-phase EQ design in the core, four lengths at the eight rates.
add_executable(n60core_eq_linear_phase_test tests/test_eq_linear_phase.cpp)
target_link_libraries(n60core_eq_linear_phase_test PRIVATE n60core)
add_test(NAME n60core_eq_linear_phase COMMAND n60core_eq_linear_phase_test)

# E33 S20: per-speaker-group EQ lists as per-lane PEQ stages.
add_executable(n60core_eq_groups_test tests/test_eq_groups.cpp)
target_link_libraries(n60core_eq_groups_test PRIVATE n60core)
add_test(NAME n60core_eq_groups COMMAND n60core_eq_groups_test)

# E6 S12g2: lane delay ahead of bass management (ABI v28).
add_executable(n60core_lane_delay_test tests/test_lane_delay.cpp)
target_link_libraries(n60core_lane_delay_test PRIVATE n60core)
add_test(NAME n60core_lane_delay COMMAND n60core_lane_delay_test)
# E38 S54: the source-lane delays ahead of ROUTE (ABI v73).
add_executable(n60core_source_delay_test tests/test_source_delay.cpp)
target_link_libraries(n60core_source_delay_test PRIVATE n60core)
add_test(NAME n60core_source_delay COMMAND n60core_source_delay_test)
add_executable(n60core_bridge_parts_test tests/test_bridge_parts.cpp)
target_link_libraries(n60core_bridge_parts_test PRIVATE n60core)
add_test(NAME n60core_bridge_parts COMMAND n60core_bridge_parts_test)
# E21 S12 part 6: portable SOFA document (validation, indexing, ownership) on synthetic decoded arrays.
add_executable(n60core_sofa_document_test tests/test_sofa_document.cpp)
target_link_libraries(n60core_sofa_document_test PRIVATE n60core)
add_test(NAME n60core_sofa_document COMMAND n60core_sofa_document_test)
# E21 S12 G66a: in-house DEFLATE/zlib and HDF5 reader behind N60SOFADocumentCreateFromBuffer, on generated AES69 fixtures
# (tools/sofa/make_fixture.py); the reader test also sweeps truncations and corruptions (argument 2 is the sweep stride, 1 = every byte).
add_executable(n60core_inflate_test tests/test_inflate.cpp)
target_link_libraries(n60core_inflate_test PRIVATE n60core)
target_include_directories(n60core_inflate_test PRIVATE src)
add_test(NAME n60core_inflate COMMAND n60core_inflate_test ${CMAKE_CURRENT_SOURCE_DIR}/tests/fixtures/sofa)
add_executable(n60core_sofa_reader_test tests/test_sofa_reader.cpp)
target_link_libraries(n60core_sofa_reader_test PRIVATE n60core)
target_include_directories(n60core_sofa_reader_test PRIVATE src)
add_test(NAME n60core_sofa_reader COMMAND n60core_sofa_reader_test ${CMAKE_CURRENT_SOURCE_DIR}/tests/fixtures/sofa 1)
# E21 S12 part 6: channel router, downmix, linked-dynamics maps and the legacy denoiser setter.
add_executable(n60core_program_maps_test tests/test_program_maps.cpp)
target_link_libraries(n60core_program_maps_test PRIVATE n60core)
add_test(NAME n60core_program_maps COMMAND n60core_program_maps_test)
# E21 S12 part 8: headphone DSP, binaural runtime, head tracking, loudness capture, driver processing and sub tuning at the eight rates.
add_executable(n60core_headphone_binaural_test tests/test_headphone_binaural.cpp)
target_link_libraries(n60core_headphone_binaural_test PRIVATE n60core)
add_test(NAME n60core_headphone_binaural COMMAND n60core_headphone_binaural_test)
# E21 S12 part 7: partitioned convolver on the core FFT, against direct convolution at the eight standard rates.
add_executable(n60core_convolution_test tests/test_convolution.cpp)
target_link_libraries(n60core_convolution_test PRIVATE n60core)
add_test(NAME n60core_convolution COMMAND n60core_convolution_test)
# E21 S12 part 5 (G62, G63): two-thread SPSC ring and gate-seqlock tests at production sizes, and tile-write equality.
# E21 S12 part 6 (G64): std::thread only, so the Windows lane runs it too.
add_executable(n60core_bridge_threads_test tests/test_bridge_threads.cpp)
target_link_libraries(n60core_bridge_threads_test PRIVATE n60core Threads::Threads)
if(MSVC)
  target_compile_definitions(n60core_bridge_threads_test PRIVATE _CRT_SECURE_NO_WARNINGS)
endif()
add_test(NAME n60core_bridge_threads COMMAND n60core_bridge_threads_test)

# E8 S13: the long-term power limit (ABI v49).
add_executable(n60core_thermal_limit_test tests/test_thermal_limit.cpp)
target_link_libraries(n60core_thermal_limit_test PRIVATE n60core)
add_test(NAME n60core_thermal_limit COMMAND n60core_thermal_limit_test)
add_executable(n60core_dither_test tests/test_dither.cpp)
target_link_libraries(n60core_dither_test PRIVATE n60core)
add_test(NAME n60core_dither COMMAND n60core_dither_test)

# E7 S1: capacities in time (20 ms delay, 500 ms split fractional delay, 20 ms look-ahead at 4x) at the eight rates.
add_executable(n60core_rate_capacity_test tests/test_rate_capacity.cpp)
target_link_libraries(n60core_rate_capacity_test PRIVATE n60core)
add_test(NAME n60core_rate_capacity COMMAND n60core_rate_capacity_test)

# E21 S14 part 5 (G87): block meter, rate match and safety limiter kernels moved out of the bridges, eight rates.
add_executable(n60core_block_meter_test tests/test_block_meter.cpp)
target_link_libraries(n60core_block_meter_test PRIVATE n60core)
add_test(NAME n60core_block_meter COMMAND n60core_block_meter_test)
add_executable(n60core_rack_level_test tests/test_rack_level.cpp)
target_link_libraries(n60core_rack_level_test PRIVATE n60core)
add_test(NAME n60core_rack_level COMMAND n60core_rack_level_test)

# E7 S2: control-plane asset resampler at all 64 pairs of the eight standard rates.
add_executable(n60core_resample_test tests/test_resample.cpp)
target_link_libraries(n60core_resample_test PRIVATE n60core)
add_test(NAME n60core_resample COMMAND n60core_resample_test)


# E6 S12d: multiband compressor stage (ABI v25).
add_executable(n60core_multiband_test tests/test_multiband.cpp)
target_link_libraries(n60core_multiband_test PRIVATE n60core)
add_test(NAME n60core_multiband COMMAND n60core_multiband_test)

add_executable(n60core_stereo_bass_test tests/test_stereo_bass.cpp)
target_link_libraries(n60core_stereo_bass_test PRIVATE n60core)
add_test(NAME n60core_stereo_bass COMMAND n60core_stereo_bass_test)

# E9 S1: non-uniform partitioned FIR engine, tested directly (internal header, so the src include path).
add_executable(n60core_conv_test tests/test_conv.cpp)
target_link_libraries(n60core_conv_test PRIVATE n60core)
target_include_directories(n60core_conv_test PRIVATE src)
add_test(NAME n60core_conv COMMAND n60core_conv_test)

add_executable(n60core_conv_rebuild_test tests/test_conv_rebuild.cpp)
target_link_libraries(n60core_conv_rebuild_test PRIVATE n60core)
target_include_directories(n60core_conv_rebuild_test PRIVATE src)
add_test(NAME n60core_conv_rebuild COMMAND n60core_conv_rebuild_test)

# E19 S2: MIMO room treatment design core (n60/mimo.h).
add_executable(n60core_mimo_test tests/test_mimo.cpp)
target_link_libraries(n60core_mimo_test PRIVATE n60core)
add_test(NAME n60core_mimo COMMAND n60core_mimo_test)
# E19 S3: realisation check (solved response against the taps, edge energy, overshoot).
add_executable(n60core_mimo_realise_test tests/test_mimo_realise.cpp)
target_link_libraries(n60core_mimo_realise_test PRIVATE n60core)
add_test(NAME n60core_mimo_realise COMMAND n60core_mimo_realise_test)

# E9 S6: per-output headroom maths (n60/headroom.h).
add_executable(n60core_headroom_test tests/test_headroom.cpp)
target_include_directories(n60core_headroom_test PRIVATE src)
target_link_libraries(n60core_headroom_test PRIVATE n60core)
add_test(NAME n60core_headroom COMMAND n60core_headroom_test)

# E12 S28b1: K-weighted pink-noise level of one output.
add_executable(n60core_headroom_level_test tests/test_headroom_level.cpp)
target_link_libraries(n60core_headroom_level_test PRIVATE n60core)
add_test(NAME n60core_headroom_level COMMAND n60core_headroom_level_test)

# E19 S4: MIMO treatment graph stage (ABI v33).
add_executable(n60core_mimo_stage_test tests/test_mimo_stage.cpp)
target_include_directories(n60core_mimo_stage_test PRIVATE src)
target_link_libraries(n60core_mimo_stage_test PRIVATE n60core)
add_test(NAME n60core_mimo_stage COMMAND n60core_mimo_stage_test)

# E19 S5: MIMO safety (headroom term, budget, excursion cap).
add_executable(n60core_mimo_safety_test tests/test_mimo_safety.cpp)
target_link_libraries(n60core_mimo_safety_test PRIVATE n60core)
add_test(NAME n60core_mimo_safety COMMAND n60core_mimo_safety_test)

# E21 S8: in-house dense solvers (src/linalg/linalg.hpp, header only) and the designer at 32 sources.
add_executable(n60core_linalg_test tests/test_linalg.cpp)
target_include_directories(n60core_linalg_test PRIVATE src)
add_test(NAME n60core_linalg COMMAND n60core_linalg_test)

add_executable(n60core_mimo_n32_test tests/test_mimo_n32.cpp)
target_link_libraries(n60core_mimo_n32_test PRIVATE n60core)
add_test(NAME n60core_mimo_n32 COMMAND n60core_mimo_n32_test)
# E21 S15 part 3m (G118): MIMO shell maths (mimo v5).
add_executable(n60core_mimo_shell_maths_test tests/test_mimo_shell_maths.cpp)
target_link_libraries(n60core_mimo_shell_maths_test PRIVATE n60core)
add_test(NAME n60core_mimo_shell_maths COMMAND n60core_mimo_shell_maths_test)

# E21 S0: the E4 ANC harnesses that exercise the moved sources (they live in ci/ with their shared plant helpers).
# The harness uses ci/n60_test_complex.h, not C99 _Complex, so it builds on clang-cl too (E21 S14 part 2, G77).
add_executable(n60core_e4_fxlms_test ../ci/harness_e4_fxlms.c)
set_target_properties(n60core_e4_fxlms_test PROPERTIES C_STANDARD 11 LINKER_LANGUAGE CXX)
target_include_directories(n60core_e4_fxlms_test PRIVATE ../ci)
target_link_libraries(n60core_e4_fxlms_test PRIVATE n60core ${N60_M})
add_test(NAME n60core_e4_fxlms COMMAND n60core_e4_fxlms_test)

add_executable(n60core_e4_remote_tonal_test ../ci/harness_e4_remote_tonal.cpp)
target_include_directories(n60core_e4_remote_tonal_test PRIVATE ../ci)
target_link_libraries(n60core_e4_remote_tonal_test PRIVATE n60core)
add_test(NAME n60core_e4_remote_tonal COMMAND n60core_e4_remote_tonal_test)

# E21 S9a: speaker maths (n60/speaker.h).
add_executable(n60core_speaker_test tests/test_speaker.cpp)
target_link_libraries(n60core_speaker_test PRIVATE n60core)
add_test(NAME n60core_speaker COMMAND n60core_speaker_test)

# E21 S9b: crossover feasibility, classifier, early window and preview scoring (n60/speaker.h v2).
add_executable(n60core_speaker_s9b_test tests/test_speaker_s9b.cpp)
target_link_libraries(n60core_speaker_s9b_test PRIVATE n60core)
add_test(NAME n60core_speaker_s9b COMMAND n60core_speaker_s9b_test)
add_executable(n60core_speaker_verify_test tests/test_speaker_verify.cpp)
target_link_libraries(n60core_speaker_verify_test PRIVATE n60core)
add_test(NAME n60core_speaker_verify COMMAND n60core_speaker_verify_test)
add_executable(n60core_measure_lab_recommend_test tests/test_measure_lab_recommend.cpp)
target_link_libraries(n60core_measure_lab_recommend_test PRIVATE n60core)
add_test(NAME n60core_measure_lab_recommend COMMAND n60core_measure_lab_recommend_test)

# E21 S10a: ANC design maths (n60/anc_design.h): virtual seat designer, causal FIR compiler, HAL clock, upstream survey.
add_executable(n60core_anc_design_test tests/test_anc_design.cpp)
target_link_libraries(n60core_anc_design_test PRIVATE n60core)
add_test(NAME n60core_anc_design COMMAND n60core_anc_design_test)
# E21 S14 (G31): ANC design maths under injected nothrow-allocation failure (errors reported, estimator fails closed).
add_executable(n60core_anc_design_alloc_test tests/test_anc_design_alloc.cpp)
target_link_libraries(n60core_anc_design_alloc_test PRIVATE n60core)
add_test(NAME n60core_anc_design_alloc COMMAND n60core_anc_design_alloc_test)

# E36 S3: virtual driver programme ring and clock steering (n60/vd_ring.h).
add_executable(n60core_vd_ring_test tests/test_vd_ring.cpp)
target_link_libraries(n60core_vd_ring_test PRIVATE n60core)
add_test(NAME n60core_vd_ring COMMAND n60core_vd_ring_test)

# E37 S1: multi-DAC clock following (n60/clock.h).
add_executable(n60core_clock_test tests/test_clock.cpp)
target_link_libraries(n60core_clock_test PRIVATE n60core)
target_include_directories(n60core_clock_test PRIVATE tests)
add_test(NAME n60core_clock COMMAND n60core_clock_test)

# E37 S2: the satellite output path against two simulated clocks, and the ring across real threads (G2; TSan in macos-full).
add_executable(n60core_satellite_test tests/test_satellite.cpp)
target_link_libraries(n60core_satellite_test PRIVATE n60core)
target_include_directories(n60core_satellite_test PRIVATE tests)
add_test(NAME n60core_satellite COMMAND n60core_satellite_test)
# E37 S2b: program mode (the capture-to-output bridges' use of the clock core).
add_executable(n60core_satellite_program_test tests/test_satellite_program.cpp)
target_link_libraries(n60core_satellite_program_test PRIVATE n60core)
target_include_directories(n60core_satellite_program_test PRIVATE tests)
add_test(NAME n60core_satellite_program COMMAND n60core_satellite_program_test)
# E31 S7 part 2 (G21, G22): the lip-sync input side against the bridges' rate converters and the anchored satellite lead.
add_executable(n60core_lipsync_input_delay_test tests/test_lipsync_input_delay.cpp)
target_link_libraries(n60core_lipsync_input_delay_test PRIVATE n60core)
# E21 S15 part 3h: the long renders run as parallel entries, and COST starts them first under `ctest --parallel` (the
# legacy pairs render 400 s of audio each). No argument still runs every group.
add_test(NAME n60core_lipsync_input_delay COMMAND n60core_lipsync_input_delay_test clock 0 anchor)
add_test(NAME n60core_lipsync_input_delay_clock_b COMMAND n60core_lipsync_input_delay_test clock 1)
add_test(NAME n60core_lipsync_input_delay_clock_c COMMAND n60core_lipsync_input_delay_test clock 2)
add_test(NAME n60core_lipsync_input_delay_legacy_44100_48000 COMMAND n60core_lipsync_input_delay_test legacy 0)
add_test(NAME n60core_lipsync_input_delay_legacy_384000_48000 COMMAND n60core_lipsync_input_delay_test legacy 1)
add_test(NAME n60core_lipsync_input_delay_legacy_48000_96000 COMMAND n60core_lipsync_input_delay_test legacy 2)
set_tests_properties(n60core_lipsync_input_delay n60core_lipsync_input_delay_clock_b n60core_lipsync_input_delay_clock_c
                     n60core_lipsync_input_delay_legacy_44100_48000 n60core_lipsync_input_delay_legacy_384000_48000
                     n60core_lipsync_input_delay_legacy_48000_96000 PROPERTIES COST 1000)
# E37 S4a: offset probe, offset estimate and the anchored satellite delay against simulated devices and a loopback input.
add_executable(n60core_clock_offset_test tests/test_clock_offset.cpp)
target_link_libraries(n60core_clock_offset_test PRIVATE n60core)
target_include_directories(n60core_clock_offset_test PRIVATE tests src)
add_test(NAME n60core_clock_offset COMMAND n60core_clock_offset_test)
# E39 S6a: the group start offset estimate (stamp windows, least-squares fit, two simulated clocks).
add_executable(n60core_clock_group_offset_test tests/test_clock_group_offset.cpp)
target_link_libraries(n60core_clock_group_offset_test PRIVATE n60core)
target_include_directories(n60core_clock_group_offset_test PRIVATE tests)
add_test(NAME n60core_clock_group_offset COMMAND n60core_clock_group_offset_test)
add_executable(n60core_clock_threads_test tests/test_clock_threads.cpp)
target_link_libraries(n60core_clock_threads_test PRIVATE n60core)
add_test(NAME n60core_clock_threads COMMAND n60core_clock_threads_test)

# E13 S11: generic HRTF generator (n60/hrtf.h).
add_executable(n60core_hrtf_test tests/test_hrtf.cpp)
target_link_libraries(n60core_hrtf_test PRIVATE n60core)
add_test(NAME n60core_hrtf COMMAND n60core_hrtf_test)

# E29 S3: room-model interpolation (n60/roommodel.h).
add_executable(n60core_roommodel_test tests/test_roommodel.cpp)
target_link_libraries(n60core_roommodel_test PRIVATE n60core)
add_test(NAME n60core_roommodel COMMAND n60core_roommodel_test)

# E14 S1: stereo upmixer (n60/upmix.h).
add_executable(n60core_upmix_test tests/test_upmix.cpp)
target_link_libraries(n60core_upmix_test PRIVATE n60core)
add_test(NAME n60core_upmix COMMAND n60core_upmix_test)
add_executable(n60core_upmix_stage_test tests/test_upmix_stage.cpp)
target_link_libraries(n60core_upmix_stage_test PRIVATE n60core)
add_test(NAME n60core_upmix_stage COMMAND n60core_upmix_stage_test)
add_executable(n60core_upmix_stft_identity_test tests/test_upmix_stft_identity.cpp)
target_link_libraries(n60core_upmix_stft_identity_test PRIVATE n60core)
target_include_directories(n60core_upmix_stft_identity_test PRIVATE tests)
add_test(NAME n60core_upmix_stft_identity COMMAND n60core_upmix_stft_identity_test)
# On Apple the in-house radix-2 copy is checked bit-exact too (the test picks its hash by N60_FFT_VDSP); other platforms check the
# tolerance fingerprint only, since libm and compiler rounding make their hashes differ from the macOS references.
if(N60_FFT_VDSP)
  add_executable(n60core_upmix_stft_identity_portable_test tests/test_upmix_stft_identity.cpp)
  target_link_libraries(n60core_upmix_stft_identity_portable_test PRIVATE n60core_portable)
  target_include_directories(n60core_upmix_stft_identity_portable_test PRIVATE tests)
  add_test(NAME n60core_upmix_stft_identity_portable COMMAND n60core_upmix_stft_identity_portable_test)
endif()

# E35 S1: crosstalk cancellation design (n60/xtc.h).
add_executable(n60core_xtc_test tests/test_xtc.cpp)
target_link_libraries(n60core_xtc_test PRIVATE n60core)
add_test(NAME n60core_xtc COMMAND n60core_xtc_test)
# E35 S2: the CROSSTALK stage (graph ABI v58).
add_executable(n60core_xtc_stage_test tests/test_xtc_stage.cpp)
target_link_libraries(n60core_xtc_stage_test PRIVATE n60core)
add_test(NAME n60core_xtc_stage COMMAND n60core_xtc_stage_test)
# E35 S3 part 5 (G6): surround from two speakers, the capture-side virtual-speaker render (n60/xtc_surround.h).
add_executable(n60core_xtc_surround_test tests/test_xtc_surround.cpp)
target_link_libraries(n60core_xtc_surround_test PRIVATE n60core)
add_test(NAME n60core_xtc_surround COMMAND n60core_xtc_surround_test)

# E21 S10b: passive ambient field analysis (n60/anc_design.h v2).
add_executable(n60core_ambient_field_test tests/test_ambient_field.cpp)
target_link_libraries(n60core_ambient_field_test PRIVATE n60core)
add_test(NAME n60core_ambient_field COMMAND n60core_ambient_field_test)

# E21 S15 part 3e (G104, G109): Quiet Zone tonal maths (n60/anc_design.h v3) and the speaker driver bus scalars.
add_executable(n60core_anc_quiet_zone_test tests/test_anc_quiet_zone.cpp)
target_link_libraries(n60core_anc_quiet_zone_test PRIVATE n60core)
add_test(NAME n60core_anc_quiet_zone COMMAND n60core_anc_quiet_zone_test)
# E21 S15 part 3l (G117, G123): Quiet Zone, feed-forward and protection shell maths (anc_design v4).
# The allocation-failure hook exists only here: the test links the shared core objects and the hooks copy of
# shell_maths.cpp, not n60core.
add_executable(n60core_anc_shell_maths_test tests/test_anc_shell_maths.cpp
  $<TARGET_OBJECTS:n60core_objs> $<TARGET_OBJECTS:n60core_shell_maths_hooks>)
target_compile_definitions(n60core_anc_shell_maths_test PRIVATE N60_CORE_TEST_HOOKS=1)
target_compile_features(n60core_anc_shell_maths_test PUBLIC cxx_std_20)
target_include_directories(n60core_anc_shell_maths_test PRIVATE include src)
if(N60_FFT_VDSP)
  target_compile_definitions(n60core_anc_shell_maths_test PRIVATE N60_FFT_VDSP=1)
  target_link_libraries(n60core_anc_shell_maths_test PRIVATE "-framework Accelerate")
endif()
add_test(NAME n60core_anc_shell_maths COMMAND n60core_anc_shell_maths_test)

# E21 S3: FFT backends. test_fft_backend compares vDSP with the in-house transforms and checks vDSP allocates nothing in
# forward and inverse; the portable-library copies keep the old FFT paths under test on Apple.
add_executable(n60core_parity_suite_test tests/test_parity_suite.c)
set_target_properties(n60core_parity_suite_test PROPERTIES C_STANDARD 11 LINKER_LANGUAGE CXX)
target_link_libraries(n60core_parity_suite_test PRIVATE n60core ${N60_M})
if(N60_FFT_VDSP)
  # The golden hashes are pinned to the in-house FFT; the vdsp build compares the energy fingerprints (0.02 dB, E21 G32).
  add_test(NAME n60core_parity_suite COMMAND n60core_parity_suite_test)
  set_tests_properties(n60core_parity_suite PROPERTIES ENVIRONMENT "N60_PARITY_GOLDEN_MODE=energy")
  add_executable(n60core_parity_suite_portable_test tests/test_parity_suite.c)
  set_target_properties(n60core_parity_suite_portable_test PROPERTIES C_STANDARD 11 LINKER_LANGUAGE CXX)
  target_link_libraries(n60core_parity_suite_portable_test PRIVATE n60core_portable ${N60_M})
  add_test(NAME n60core_parity_suite_portable COMMAND n60core_parity_suite_portable_test)

  add_executable(n60core_fft_backend_test tests/test_fft_backend.cpp)
  target_link_libraries(n60core_fft_backend_test PRIVATE n60core)
  target_include_directories(n60core_fft_backend_test PRIVATE src)
  add_test(NAME n60core_fft_backend COMMAND n60core_fft_backend_test)

  # Engine outputs (program FIR, binaural, measurement) from both libraries agree within -120 dBFS peak at the eight rates.
  add_executable(n60core_fft_outputs_vdsp_test tests/test_fft_outputs.cpp)
  target_link_libraries(n60core_fft_outputs_vdsp_test PRIVATE n60core)
  add_executable(n60core_fft_outputs_portable_test tests/test_fft_outputs.cpp)
  target_link_libraries(n60core_fft_outputs_portable_test PRIVATE n60core_portable)
  add_test(NAME n60core_fft_outputs_write_vdsp COMMAND n60core_fft_outputs_vdsp_test write ${CMAKE_BINARY_DIR}/fft_outputs_vdsp.bin)
  add_test(NAME n60core_fft_outputs_write_portable COMMAND n60core_fft_outputs_portable_test write ${CMAKE_BINARY_DIR}/fft_outputs_portable.bin)
  add_test(NAME n60core_fft_outputs_compare COMMAND n60core_fft_outputs_vdsp_test compare
           ${CMAKE_BINARY_DIR}/fft_outputs_vdsp.bin ${CMAKE_BINARY_DIR}/fft_outputs_portable.bin)
  set_tests_properties(n60core_fft_outputs_write_vdsp n60core_fft_outputs_write_portable PROPERTIES FIXTURES_SETUP n60_fft_outputs)
  set_tests_properties(n60core_fft_outputs_compare PROPERTIES FIXTURES_REQUIRED n60_fft_outputs)

  foreach(t fft_conv measure_fft conv)
    set(src tests/test_${t}.cpp)
    add_executable(n60core_${t}_portable_test ${src})
    target_link_libraries(n60core_${t}_portable_test PRIVATE n60core_portable)
    target_include_directories(n60core_${t}_portable_test PRIVATE src)
  endforeach()
  add_test(NAME n60core_fft_conv_portable COMMAND n60core_fft_conv_portable_test check)
  add_test(NAME n60core_measure_fft_portable COMMAND n60core_measure_fft_portable_test)
  add_test(NAME n60core_conv_portable COMMAND n60core_conv_portable_test)
else()
  add_test(NAME n60core_parity_suite COMMAND n60core_parity_suite_test)
  if(WIN32)
    # clang-cl (MSVC UCRT libm) rounds one binaural golden (layout 2, 48 kHz) across a 0.05 dB hash step that Linux and
    # macOS agree on (nightly 23 Nov 2026), so Windows compares the energy fingerprints within 0.02 dB instead (E21 G32).
    set_tests_properties(n60core_parity_suite PROPERTIES ENVIRONMENT "N60_PARITY_GOLDEN_MODE=energy")
  endif()
endif()

# E21 S4: the realtime ANC sources (src/anc) and the E4 harnesses and reference-lab probes that exercise them, built against
# libn60core so they run wherever the core builds (Linux CI, macOS; the C99 _Complex users are skipped on clang-cl, gap G3).
add_executable(n60core_anc_lane_feed_test tests/test_anc_lane_feed.cpp)
target_link_libraries(n60core_anc_lane_feed_test PRIVATE n60core)
add_test(NAME n60core_anc_lane_feed COMMAND n60core_anc_lane_feed_test)

# E21 G25: every ANC Create returns null (no abort, no leak) when any allocation fails; the test injects the failure.
add_executable(n60core_anc_init_failure_test tests/test_anc_init_failure.cpp)
target_link_libraries(n60core_anc_init_failure_test PRIVATE n60core)
add_test(NAME n60core_anc_init_failure COMMAND n60core_anc_init_failure_test)

add_executable(n60core_e4_acoustic_twin_test ../ci/harness_e4_acoustic_twin.cpp)
target_include_directories(n60core_e4_acoustic_twin_test PRIVATE ../ci)
target_link_libraries(n60core_e4_acoustic_twin_test PRIVATE n60core)
add_test(NAME n60core_e4_acoustic_twin COMMAND n60core_e4_acoustic_twin_test)

# E21 S14 part 2 (G77): the E4 C harnesses and probes use ci/n60_test_complex.h instead of C99 <complex.h>, so
# they build on clang-cl too (no MSVC guard).
foreach(h anc_guard ff_shadow ff_echo ff_live ff_live_echo ff_survey)
  add_executable(n60core_e4_${h}_test ../ci/harness_e4_${h}.c)
  set_target_properties(n60core_e4_${h}_test PROPERTIES C_STANDARD 11 LINKER_LANGUAGE CXX)
  target_include_directories(n60core_e4_${h}_test PRIVATE ../ci)
  target_link_libraries(n60core_e4_${h}_test PRIVATE n60core ${N60_M})
  add_test(NAME n60core_e4_${h} COMMAND n60core_e4_${h}_test)
endforeach()

# The reference-lab cases: the C probe is built here, the Python reference (stdlib only) checks its numbers.
find_package(Python3 COMPONENTS Interpreter)
if(Python3_Interpreter_FOUND)
  foreach(p anc_guard ff_shadow ff_survey fxlms remote_tonal)
    add_executable(n60core_e4_${p}_probe ../ci/acoustic_reference_lab/e4_${p}_probe.c)
    set_target_properties(n60core_e4_${p}_probe PROPERTIES C_STANDARD 11 LINKER_LANGUAGE CXX)
    target_include_directories(n60core_e4_${p}_probe PRIVATE ../ci)
    target_link_libraries(n60core_e4_${p}_probe PRIVATE n60core ${N60_M})
    add_test(NAME n60core_e4_${p}_reference
             COMMAND ${Python3_EXECUTABLE} -I ${CMAKE_CURRENT_SOURCE_DIR}/../ci/acoustic_reference_lab/e4_${p}_reference.py)
    set_tests_properties(n60core_e4_${p}_reference PROPERTIES ENVIRONMENT "N60_E4_PROBE=$<TARGET_FILE:n60core_e4_${p}_probe>")
  endforeach()
endif()
# E29 S5: room-model acoustic locate (n60/roommodel.h).
add_executable(n60core_roommodel_locate_test tests/test_roommodel_locate.cpp)
target_link_libraries(n60core_roommodel_locate_test PRIVATE n60core)
add_test(NAME n60core_roommodel_locate COMMAND n60core_roommodel_locate_test)

# E21 S11: the host entry n60_host_process (n60/host.h) and the offline host n60_render. The tool renders a layout
# graph on plain buffers with no audio device, and --check proves its output does not depend on the block size; ctest
# runs it at the eight standard rates, on every OS the core builds on.
add_executable(n60core_host_test tests/test_host.cpp)
target_link_libraries(n60core_host_test PRIVATE n60core)
add_test(NAME n60core_host COMMAND n60core_host_test)
add_executable(n60_render tools/n60_render.cpp)
target_link_libraries(n60_render PRIVATE n60core)
foreach(rate 44100 48000 88200 96000 176400 192000 352800 384000)
  add_test(NAME n60core_render_stereo_${rate} COMMAND n60_render --layout stereo --rate ${rate} --noise --protection --check)
endforeach()
add_test(NAME n60core_render_5_1 COMMAND n60_render --layout 5.1 --rate 96000 --noise --protection --check 61)
add_test(NAME n60core_render_7_1_384k COMMAND n60_render --layout 7.1 --rate 384000 --seconds 0.1 --sine 440 --check 300)

# E17 S3: export domain (n60/export.h): the exported PEQ section is the graph's own.
add_executable(n60core_export_test tests/test_export.cpp)
target_link_libraries(n60core_export_test PRIVATE n60core)
add_test(NAME n60core_export COMMAND n60core_export_test)
# E21 S15 part 3a (G97): the export renderer's impulse-set maths (export v2) at the eight standard rates.
add_executable(n60core_export_impulse_test tests/test_export_impulse.cpp)
target_link_libraries(n60core_export_impulse_test PRIVATE n60core)
add_test(NAME n60core_export_impulse COMMAND n60core_export_impulse_test)
# E21 S15 part 3a (G93): loopback probe analysis (measure v13) at the eight standard rates.
add_executable(n60core_measure_loopback_test tests/test_measure_loopback.cpp)
target_link_libraries(n60core_measure_loopback_test PRIVATE n60core)
add_test(NAME n60core_measure_loopback COMMAND n60core_measure_loopback_test)

# E38 I16 S37: dual-channel FFT estimator, resampler and mono mix (measure v30) at the eight standard rates.
add_executable(n60core_measure_dualfft_test tests/test_measure_dualfft.cpp)
target_link_libraries(n60core_measure_dualfft_test PRIVATE n60core)
# One ctest entry per device rate plus one for the resampler and argument cases, so ctest --parallel runs them side by side.
foreach(idx RANGE 0 7)
  add_test(NAME n60core_measure_dualfft_rate${idx} COMMAND n60core_measure_dualfft_test rate:${idx})
endforeach()
add_test(NAME n60core_measure_dualfft COMMAND n60core_measure_dualfft_test misc)

add_executable(n60core_measure_spectrogram_test tests/test_measure_spectrogram.cpp)
target_link_libraries(n60core_measure_spectrogram_test PRIVATE n60core)
add_test(NAME n60core_measure_spectrogram COMMAND n60core_measure_spectrogram_test)
# E21 S15 part 3d (G98): listening-test and capture statistics, and the SOFA delay bake.
add_executable(n60core_measure_shell_stats_test tests/test_measure_shell_stats.cpp)
target_link_libraries(n60core_measure_shell_stats_test PRIVATE n60core)
add_test(NAME n60core_measure_shell_stats COMMAND n60core_measure_shell_stats_test)
# E21 S15 part 3k (G116, G120): Speaker Lab, System Setup, measurement and listening-test statistics.
add_executable(n60core_measure_lab_stats_test tests/test_measure_lab_stats.cpp)
target_link_libraries(n60core_measure_lab_stats_test PRIVATE n60core)
add_test(NAME n60core_measure_lab_stats COMMAND n60core_measure_lab_stats_test)
# E21 S15 part 3n (G119): headroom v5 two-band equivalent and deviation biquad, export v3 section Qs and scaled copy,
# measure v23 master volume taper.
add_executable(n60core_shell_maths_3n_test tests/test_shell_maths_3n.cpp)
target_link_libraries(n60core_shell_maths_3n_test PRIVATE n60core)
add_test(NAME n60core_shell_maths_3n COMMAND n60core_shell_maths_3n_test)
# E21 S15 part 3g (G107, G108): routing and headphone responses, the headphone PEQ fit, and capture shaping and level match.
add_executable(n60core_eq_routing_response_test tests/test_eq_routing_response.cpp)
target_link_libraries(n60core_eq_routing_response_test PRIVATE n60core)
add_test(NAME n60core_eq_routing_response COMMAND n60core_eq_routing_response_test)
add_executable(n60core_measure_capture_shaping_test tests/test_measure_capture_shaping.cpp)
target_link_libraries(n60core_measure_capture_shaping_test PRIVATE n60core)
add_test(NAME n60core_measure_capture_shaping COMMAND n60core_measure_capture_shaping_test)

# E21 S15 part 3f (G105, G106): ambient, conversation-unmasking, room, subwoofer and lab maths.
add_executable(n60core_measure_ambient_unmask_test tests/test_measure_ambient_unmask.cpp)
target_link_libraries(n60core_measure_ambient_unmask_test PRIVATE n60core)
add_test(NAME n60core_measure_ambient_unmask COMMAND n60core_measure_ambient_unmask_test)

# E30 S1: the guided quiet-baseline steadiness check.
add_executable(n60core_measure_ambient_baseline_test tests/test_measure_ambient_baseline.cpp)
target_link_libraries(n60core_measure_ambient_baseline_test PRIVATE n60core)
add_test(NAME n60core_measure_ambient_baseline COMMAND n60core_measure_ambient_baseline_test)

add_executable(n60core_measure_room_lab_test tests/test_measure_room_lab.cpp)
target_link_libraries(n60core_measure_room_lab_test PRIVATE n60core)
add_test(NAME n60core_measure_room_lab COMMAND n60core_measure_room_lab_test)

# E23 S7a: late blocks and the overload shed (ABI v54). The test needs graph.cpp built with -DN60_GRAPH_PROFILE for the
# render-cost hook (graph_debug.hpp). E1 nightly fix (4 Dec 2026): that copy is its own static library, linked before n60core,
# so every linker resolves the graph symbols from it and never pulls n60core's graph object. Compiling graph.cpp into the
# test executable relied on the object coming first on the link line, which MSBuild does not guarantee (lld-link reported
# every n60_graph_* symbol twice on core-windows).
add_library(n60core_graph_profile STATIC src/graph.cpp)
target_compile_definitions(n60core_graph_profile PRIVATE N60_GRAPH_PROFILE)
target_include_directories(n60core_graph_profile PRIVATE src)
get_target_property(N60_GRAPH_PROFILE_OPTS n60core COMPILE_OPTIONS)
if(N60_GRAPH_PROFILE_OPTS)
  target_compile_options(n60core_graph_profile PRIVATE ${N60_GRAPH_PROFILE_OPTS})
endif()
get_target_property(N60_GRAPH_PROFILE_DEFS n60core COMPILE_DEFINITIONS)
if(N60_GRAPH_PROFILE_DEFS)
  target_compile_definitions(n60core_graph_profile PRIVATE ${N60_GRAPH_PROFILE_DEFS})
endif()
target_link_libraries(n60core_graph_profile PUBLIC n60core)
add_executable(n60core_shed_test tests/test_shed.cpp)
target_compile_definitions(n60core_shed_test PRIVATE N60_GRAPH_PROFILE)
target_compile_options(n60core_shed_test PRIVATE -Wno-unknown-warning-option)
target_include_directories(n60core_shed_test PRIVATE src)
target_link_libraries(n60core_shed_test PRIVATE n60core_graph_profile n60core Threads::Threads)
add_test(NAME n60core_shed COMMAND n60core_shed_test)
# E38 S50: collect and read at the moment a graph retires (hook of the same graph.cpp copy).
add_executable(n60core_retire_order_test tests/test_retire_order.cpp)
target_compile_definitions(n60core_retire_order_test PRIVATE N60_GRAPH_PROFILE)
target_include_directories(n60core_retire_order_test PRIVATE src)
target_link_libraries(n60core_retire_order_test PRIVATE n60core_graph_profile n60core Threads::Threads)
add_test(NAME n60core_retire_order COMMAND n60core_retire_order_test)

# E31 S1: n60_graph_describe_latency, the per-stage latency rule, against impulses through built graphs at the eight rates.
add_executable(n60core_stage_latency_test tests/test_stage_latency.cpp)
target_link_libraries(n60core_stage_latency_test PRIVATE n60core)
add_test(NAME n60core_stage_latency COMMAND n60core_stage_latency_test)
# E38 S18: the HPR dynamics restore stage (ABI v64).
add_executable(n60core_restore_hpr_test tests/test_restore_hpr.cpp)
target_link_libraries(n60core_restore_hpr_test PRIVATE n60core Threads::Threads)
target_include_directories(n60core_restore_hpr_test PRIVATE tests src)
add_test(NAME n60core_restore_hpr COMMAND n60core_restore_hpr_test)
# ctest --parallel starts higher-COST tests first: this one renders all eight rates, so it must not be left to the tail.
set_tests_properties(n60core_restore_hpr PROPERTIES COST 100)

# ctest --parallel starts the highest COST first. Seconds measured on the Linux CI runner (E38 S39); keeps the long tests
# from starting last and running past the end of the queue. Tests that do not exist in a configuration are skipped.
set(N60_TEST_COSTS
  n60core_lipsync_input_delay 15
  n60core_lipsync_input_delay_clock_b 16
  n60core_lipsync_input_delay_legacy_44100_48000 33
  n60core_lipsync_input_delay_legacy_384000_48000 49
  n60core_lipsync_input_delay_clock_c 66
  n60core_restore_hpr 33
  n60core_precision_audit 10
  n60core_lipsync_input_delay_legacy_48000_96000 79
  n60core_restore_hpr_split 34
  n60core_parallel_two_cores 19
  n60core_dsp 11
  n60core_parallel 31
  n60core_measure 12
  n60core_measure_loudness 13
  n60core_measure_predict 26
  n60core_measure_analysis 34
  n60core_moving_average 22
  n60core_room_fir 19
  n60core_measure_level 51
  n60core_correct_bass 53
  n60core_xover_highrate_engine 14
  n60core_correct_suggest 101
  n60core_designer_caps 39
  n60core_measure_timing 246
  n60core_multisub_optimise 28
  n60core_mb_nband 24
  n60core_surround_detector 19
  n60core_sofa_reader 20
  n60core_resample 26
  n60core_stereo_bass 11
  n60core_conv_rebuild 59
  n60core_xover_phase 332
  n60core_correct 432
  n60core_mimo_stage 14
  n60core_mimo_safety 72
  n60core_mimo 153
  n60core_mimo_n32 39
  n60core_mimo_realise 174
  n60core_idle 397
  n60core_idle_rest_case0_low 120
  n60core_idle_rest_case0_352800 120
  n60core_idle_rest_case0_384000 120
  n60core_idle_rest_case1_low 120
  n60core_idle_rest_case1_352800 120
  n60core_idle_rest_case1_384000 120
  n60core_idle_rest_case2 120
  n60core_idle_rest_case3_4 150
  n60core_idle_rest_case5_on 80
  n60core_idle_rest_case13_14 60
  n60core_idle_rest_case15_on 100
  n60core_idle_rest_quiet_representative 60
  n60core_idle_rest_quiet_rider 60
  n60core_idle_rest_wake 60
  n60core_satellite 43
  n60core_clock 100
  n60core_e4_remote_tonal 138
  n60core_roommodel 16
  n60core_upmix_stage 14
  n60core_satellite_program 83
  n60core_xtc 23
  n60core_upmix 46
  n60core_e4_ff_shadow 21
  n60core_e4_ff_echo 26
  n60core_e4_ff_live 26
  n60core_e4_ff_survey_reference 14
  n60core_e4_ff_survey 27
  n60core_e4_remote_tonal_reference 11
  n60core_measure_dualfft_rate4 19
  n60core_e4_ff_live_echo 75
  n60core_measure_dualfft_rate5 21
  n60core_clock_offset 194
  n60core_shed 17
  n60core_measure_dualfft_rate6 38
  n60core_measure_dualfft_rate7 39
)
list(LENGTH N60_TEST_COSTS n60_cost_len)
math(EXPR n60_cost_last "${n60_cost_len} - 1")
foreach(i RANGE 0 ${n60_cost_last} 2)
  math(EXPR j "${i} + 1")
  list(GET N60_TEST_COSTS ${i} n60_cost_name)
  list(GET N60_TEST_COSTS ${j} n60_cost_value)
  if(TEST ${n60_cost_name})
    set_tests_properties(${n60_cost_name} PROPERTIES COST ${n60_cost_value})
  endif()
endforeach()
