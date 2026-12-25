# Sourced by ci/run_harnesses.sh (shares its helpers: selected, OUT, passed, failed).
# Acoustic reference lab and reviewer-noise checks (Python).

# Acoustic reference lab: the E4 production-header probes checked against independent Python oracles at every
# standard rate from 44.1 to 384 kHz. (The PR117 lab's cases now run in `RateMatrixTests`; E7 S5.)
if selected e4_anc_guard_reference; then
    echo "::group::e4_anc_guard_reference"
    if python3 ci/acoustic_reference_lab/e4_anc_guard_reference.py; then
        passed+=(e4_anc_guard_reference)
    else
        failed+=(e4_anc_guard_reference)
    fi
    echo "::endgroup::"
fi
if selected e4_ff_survey_reference; then
    echo "::group::e4_ff_survey_reference"
    if python3 ci/acoustic_reference_lab/e4_ff_survey_reference.py; then
        passed+=(e4_ff_survey_reference)
    else
        failed+=(e4_ff_survey_reference)
    fi
    echo "::endgroup::"
fi
if selected e4_ff_shadow_reference; then
    echo "::group::e4_ff_shadow_reference"
    if python3 ci/acoustic_reference_lab/e4_ff_shadow_reference.py; then
        passed+=(e4_ff_shadow_reference)
    else
        failed+=(e4_ff_shadow_reference)
    fi
    echo "::endgroup::"
fi
if selected e4_remote_tonal_reference; then
    echo "::group::e4_remote_tonal_reference"
    if python3 ci/acoustic_reference_lab/e4_remote_tonal_reference.py; then
        passed+=(e4_remote_tonal_reference)
    else
        failed+=(e4_remote_tonal_reference)
    fi
    echo "::endgroup::"
fi
if selected e4_fxlms_reference; then
    echo "::group::e4_fxlms_reference"
    if python3 ci/acoustic_reference_lab/e4_fxlms_reference.py; then
        passed+=(e4_fxlms_reference)
    else
        failed+=(e4_fxlms_reference)
    fi
    echo "::endgroup::"
fi
if selected e4_reviewer_noise; then
    echo "::group::e4_reviewer_noise"
    # E4 S31: the reviewer noise generator is byte-identical across runs.
    RN="$OUT/reviewer_noise"
    rm -rf "$RN"
    if python3 -I ci/generate_reviewer_noise.py "$RN/a" --seconds 1 \
        && python3 -I ci/generate_reviewer_noise.py "$RN/b" --seconds 1 \
        && [ "$(ls "$RN/a" | wc -l)" -eq 7 ] && diff -r "$RN/a" "$RN/b"; then
        passed+=(e4_reviewer_noise)
    else
        failed+=(e4_reviewer_noise)
    fi
    echo "::endgroup::"
fi

# E13 S12 (G29): the generic HRTF (delay and head-shadow level per direction) against the published rigid-sphere model at the eight rates.
if selected e13_generic_hrtf_reference; then
    echo "::group::e13_generic_hrtf_reference"
    if python3 -I ci/acoustic_reference_lab/e13_generic_hrtf_reference.py; then
        passed+=(e13_generic_hrtf_reference)
    else
        failed+=(e13_generic_hrtf_reference)
    fi
    echo "::endgroup::"
fi

# E38 S11: suggested crossover frequency (multiroom mains/sub against a brute-force scan; two-way usable bands against analytic edges) at the eight rates.
if selected e38_xoversuggest_reference; then
    echo "::group::e38_xoversuggest_reference"
    if python3 -I ci/acoustic_reference_lab/e38_xoversuggest_reference.py; then
        passed+=(e38_xoversuggest_reference)
    else
        failed+=(e38_xoversuggest_reference)
    fi
    echo "::endgroup::"
fi

# E38 S32: upward compressor (static curve and release trajectory against an independent model) at the eight rates.
if selected e38_upward_reference; then
    echo "::group::e38_upward_reference"
    if python3 -I ci/acoustic_reference_lab/e38_upward_reference.py; then
        passed+=(e38_upward_reference)
    else
        failed+=(e38_upward_reference)
    fi
    echo "::endgroup::"
fi

# E38 S27 part 3 (G160): widener switched off (glide against the LR4 closed form, then bit exact) at the eight rates.
if selected e38_widener_off_reference; then
    echo "::group::e38_widener_off_reference"
    if python3 -I ci/acoustic_reference_lab/e38_widener_off_reference.py; then
        passed+=(e38_widener_off_reference)
    else
        failed+=(e38_widener_off_reference)
    fi
    echo "::endgroup::"
fi

# E38 S47: the Dynamic Gain Rider's start and release, heard at the output, against its written law at the eight rates.
if selected e38_rider_reference; then
    echo "::group::e38_rider_reference"
    if python3 -I ci/acoustic_reference_lab/e38_rider_reference.py; then
        passed+=(e38_rider_reference)
    else
        failed+=(e38_rider_reference)
    fi
    echo "::endgroup::"
fi

# E38 S49 (G191): the Mains Notch following a drifting hum, and not a bass line, against the textbook notch at the eight rates.
if selected e38_mains_track_reference; then
    echo "::group::e38_mains_track_reference"
    if python3 -I ci/acoustic_reference_lab/e38_mains_track_reference.py; then
        passed+=(e38_mains_track_reference)
    else
        failed+=(e38_mains_track_reference)
    fi
    echo "::endgroup::"
fi

# E38 G165: volume 0, mute and full balance (straight 5 ms ramps, then exact silence) at the eight rates.
if selected e38_zero_volume_reference; then
    echo "::group::e38_zero_volume_reference"
    if python3 -I ci/acoustic_reference_lab/e38_zero_volume_reference.py; then
        passed+=(e38_zero_volume_reference)
    else
        failed+=(e38_zero_volume_reference)
    fi
    echo "::endgroup::"
fi

# E38 S42, S45: the Output headroom estimate against rendered peaks (crossover output with Quiet Zone; treatment on a silent side; narrow boosts).
if selected e38_headroom_reference; then
    echo "::group::e38_headroom_reference"
    if python3 -I ci/acoustic_reference_lab/e38_headroom_reference.py; then
        passed+=(e38_headroom_reference)
    else
        failed+=(e38_headroom_reference)
    fi
    echo "::endgroup::"
fi

# E38 S1: moving-microphone spatial average (still and moving mic, multiroom) against the seats' power mean at the eight rates.
if selected e38_movingmic_reference; then
    echo "::group::e38_movingmic_reference"
    if python3 -I ci/acoustic_reference_lab/e38_movingmic_reference.py; then
        passed+=(e38_movingmic_reference)
    else
        failed+=(e38_movingmic_reference)
    fi
    echo "::endgroup::"
fi

# E38 S4: timing-only room correction (multiroom, Music 50 ms): all-pass within 0.25 dB, excess group delay falls, at the eight rates.
if selected e38_timingonly_reference; then
    echo "::group::e38_timingonly_reference"
    if python3 -I ci/acoustic_reference_lab/e38_timingonly_reference.py; then
        passed+=(e38_timingonly_reference)
    else
        failed+=(e38_timingonly_reference)
    fi
    echo "::endgroup::"
fi

# E38 S8: crossover phase modes (stereo plus sub, LR24 80 Hz): flat sum, latency and peak, phase removed, at the eight rates.
if selected e38_xoverphase_reference; then
    echo "::group::e38_xoverphase_reference"
    if python3 -I ci/acoustic_reference_lab/e38_xoverphase_reference.py; then
        passed+=(e38_xoverphase_reference)
    else
        failed+=(e38_xoverphase_reference)
    fi
    echo "::endgroup::"
fi

# E38 S18: HPR dynamics restore (Attacks, Contrast S-curve, ceiling) at the eight standard rates.
if selected e38_restore_hpr_reference; then
    echo "::group::e38_restore_hpr_reference"
    if python3 -I ci/acoustic_reference_lab/e38_restore_hpr_reference.py; then
        passed+=(e38_restore_hpr_reference)
    else
        failed+=(e38_restore_hpr_reference)
    fi
    echo "::endgroup::"
fi

# E33 S27 (G52): linear-phase EQ lengths (21, 85, 170, 340 ms) against an RBJ model at the eight rates.
if selected e33_eq_linear_length_reference; then
    echo "::group::e33_eq_linear_length_reference"
    if python3 ci/acoustic_reference_lab/e33_eq_linear_length_reference.py; then
        passed+=(e33_eq_linear_length_reference)
    else
        failed+=(e33_eq_linear_length_reference)
    fi
    echo "::endgroup::"
fi

# E29 S9 (G8): room-model interpolation against the written formula (levels, spread, confidence, complex low band, refusal).
if selected e29_roommodel_interp_reference; then
    echo "::group::e29_roommodel_interp_reference"
    if python3 ci/acoustic_reference_lab/e29_roommodel_interp_reference.py; then
        passed+=(e29_roommodel_interp_reference)
    else
        failed+=(e29_roommodel_interp_reference)
    fi
    echo "::endgroup::"
fi

# E8 S16 part 5 (G17): THERMAL_LIMIT settled level and low-tone gain ripple against the one-pole mean-square model at the eight rates.
if selected e8_thermal_limit_reference; then
    echo "::group::e8_thermal_limit_reference"
    if python3 ci/acoustic_reference_lab/e8_thermal_limit_reference.py; then
        passed+=(e8_thermal_limit_reference)
    else
        failed+=(e8_thermal_limit_reference)
    fi
    echo "::endgroup::"
fi

# E37 S1, S6 (G7): clock-follower resampler flatness, image rejection and residual phase error against the written ratio
# model at the eight rates.
if selected e37_clock_resampler_reference; then
    echo "::group::e37_clock_resampler_reference"
    if python3 ci/acoustic_reference_lab/e37_clock_resampler_reference.py; then
        passed+=(e37_clock_resampler_reference)
    else
        failed+=(e37_clock_resampler_reference)
    fi
    echo "::endgroup::"
fi

# E37 S6 (G6): DLL and satellite follower lock time, step response and bypass against the written model at the eight rates.
if selected e37_clock_follower_reference; then
    echo "::group::e37_clock_follower_reference"
    if python3 ci/acoustic_reference_lab/e37_clock_follower_reference.py; then
        passed+=(e37_clock_follower_reference)
    else
        failed+=(e37_clock_follower_reference)
    fi
    echo "::endgroup::"
fi

# E39 S6a: group start offset estimate (stamp windows and least-squares fit) on the anchored satellite path at the eight rates.
if selected e39_group_offset_reference; then
    echo "::group::e39_group_offset_reference"
    if python3 ci/acoustic_reference_lab/e39_group_offset_reference.py; then
        passed+=(e39_group_offset_reference)
    else
        failed+=(e39_group_offset_reference)
    fi
    echo "::endgroup::"
fi

# E37 S4a: device-offset loopback on the anchored satellite path against the hidden-latency model at the eight rates.
if selected e37_offset_loopback_reference; then
    echo "::group::e37_offset_loopback_reference"
    if python3 ci/acoustic_reference_lab/e37_offset_loopback_reference.py; then
        passed+=(e37_offset_loopback_reference)
    else
        failed+=(e37_offset_loopback_reference)
    fi
    echo "::endgroup::"
fi

# E33 S20 part 3 (G77): per-speaker-group EQ on a 5.1 session in linear phase, against an RBJ model at the eight rates.
if selected e33_eq_groups_reference; then
    echo "::group::e33_eq_groups_reference"
    if python3 ci/acoustic_reference_lab/e33_eq_groups_reference.py; then
        passed+=(e33_eq_groups_reference)
    else
        failed+=(e33_eq_groups_reference)
    fi
    echo "::endgroup::"
fi

# E30 S4: seat level. The Setup noise's loudness, the calibrated contour source and the Meters estimate in a virtual room.
if selected e30_seat_level_reference; then
    echo "::group::e30_seat_level_reference"
    if python3 -I ci/acoustic_reference_lab/e30_seat_level_reference.py; then
        passed+=(e30_seat_level_reference)
    else
        failed+=(e30_seat_level_reference)
    fi
    echo "::endgroup::"
fi

# E30 S5: the volume glide of N-channel and binaural sessions against a straight 50 ms line, and its click against a step's.
if selected e30_volume_glide_reference; then
    echo "::group::e30_volume_glide_reference"
    if python3 ci/acoustic_reference_lab/e30_volume_glide_reference.py; then
        passed+=(e30_volume_glide_reference)
    else
        failed+=(e30_volume_glide_reference)
    fi
    echo "::endgroup::"
fi

# E31 S1: n60_graph_describe_latency per-stage frames against impulses through built graphs and the header's latency rules
# at the eight rates.
if selected e31_stage_latency_reference; then
    echo "::group::e31_stage_latency_reference"
    if python3 ci/acoustic_reference_lab/e31_stage_latency_reference.py; then
        passed+=(e31_stage_latency_reference)
    else
        failed+=(e31_stage_latency_reference)
    fi
    echo "::endgroup::"
fi

# E31 S3: the lip-sync total. An impulse through a fake transport with the production timing and a graph with the
# linear-phase EQ, an AU rack fake, a satellite alignment and a protection look-ahead arrives where the total predicts.
if selected e31_lipsync_reference; then
    echo "::group::e31_lipsync_reference"
    if python3 ci/acoustic_reference_lab/e31_lipsync_reference.py; then
        passed+=(e31_lipsync_reference)
    else
        failed+=(e31_lipsync_reference)
    fi
    echo "::endgroup::"
fi
