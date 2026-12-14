/*
 * libn60core export domain (E17 S3). Offline design entries for filter exports (miniDSP biquad files) and, from v2
 * (E21 S15 part 3a, G97), the impulse-set maths of the export renderer (stop rule, path extents, length plan, trim
 * and fade, headroom). Pure C, no platform header. Control plane only; nothing here runs on a realtime thread.
 *
 * Realtime documentation (docs/REALTIME_RULES.md): not reachable from process. No locks and no hidden state (the
 * headroom scan is a caller-owned plain struct); only n60_export_headroom_add allocates (its transform buffer).
 * Deterministic (fixed summation order); valid at every sample rate to 384 kHz; mono (one path per call).
 */
#ifndef N60_EXPORT_H
#define N60_EXPORT_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define N60_EXPORT_ABI_VERSION 4u /* v4 (E21 S16): n60_export_pcm24_tpdf; v3 (E21 S15 part 3n, G119): n60_export_section_qs, n60_export_scaled_copy; v2 (E21 S15 part 3a): impulse-set maths (n60_export_peak .. n60_export_scale); v1 (E17 S3): n60_export_peq_biquad */

uint32_t n60_export_abi_version(void);

/* One PEQ section (graph PEQ types 0..8 and the matched types, see n60_eq_design_section) designed at `sampleRate`.
 * Writes b0, b1, b2, a1, a2 (a0 = 1) in the graph's convention y[n] = b0 x[n] + b1 x[n-1] + b2 x[n-2] - a1 y[n-1]
 * - a2 y[n-2], bit-identical to what the PEQ stage runs at the same rate (it calls the same design). Returns 1, or 0
 * for an argument the stage refuses (coefficients5 is then untouched). A target that wants the opposite sign of a1
 * and a2 flips them itself; this entry never does. */
int32_t n60_export_peq_biquad(uint32_t type, double sampleRate, double hz, double gainDb, double q, double *coefficients5);

/* ---- Impulse-set maths (v2, E21 S15 part 3a, G97) ----
 * The shell renders the chain's impulse matrix by playing a unit impulse into each input of a private graph in turn and
 * recording every output (ExportImpulseRenderer). It drives the graph and keeps the running maximum of the block
 * peaks these entries return; every judgement on the samples is made here. */

#define N60_EXPORT_IMPULSE_MIN_FRAMES 4096u
#define N60_EXPORT_IMPULSE_MAX_FRAMES 1048576u
#define N60_EXPORT_IMPULSE_MIN_FIXED_FRAMES 64u
#define N60_EXPORT_TAIL_FRACTION 1e-7f /* -140 dB of the peak: the response has ended */
#define N60_EXPORT_LEAD_FRACTION 1e-5f /* -100 dB of the peak: the leading silence has ended */
#define N60_EXPORT_HEADROOM_TARGET_DB (-0.5)
#define N60_EXPORT_HEADROOM_MIN_RATE 1000.0
#define N60_EXPORT_HEADROOM_MAX_RATE 1.0e7

/* Largest |x| over `count` samples (0 for none or a null pointer). */
float n60_export_peak(const float *x, uint64_t count);

/* The render's stop rule after a block. Nothing is judged finished before `horizon` frames (every delay and FIR in the
 * chain has had time to speak). After that, a path that is still silent (path_peak 0) stops once it has rendered as
 * long as the longest earlier input (and at least N60_EXPORT_IMPULSE_MIN_FRAMES); a path that spoke stops when the
 * last block's peak is at or below N60_EXPORT_TAIL_FRACTION of max(path_peak, global_peak) and at least two blocks
 * have run. Returns 1 to stop, 0 to render another block. */
int32_t n60_export_render_finished(uint64_t rendered, uint64_t horizon, uint64_t block, uint64_t longest,
                                   float path_peak, float block_peak, float global_peak);

typedef struct n60_export_path_extent {
    uint32_t silent;   /* the path's peak is at or below N60_EXPORT_TAIL_FRACTION of global_peak */
    uint32_t hasLead;  /* a sample above N60_EXPORT_LEAD_FRACTION of global_peak exists */
    uint64_t lead;     /* index of the first such sample */
    uint64_t end;      /* one past the last sample above N60_EXPORT_TAIL_FRACTION of global_peak (0 when silent) */
} n60_export_path_extent;

/* Extent of one recorded path against the peak of the whole set. Returns 1, or 0 for a null pointer. */
int32_t n60_export_path_extent_of(const float *h, uint64_t count, float global_peak, n60_export_path_extent *out);

typedef struct n60_export_set_extent {
    uint32_t audiblePaths; /* paths that were not silent */
    uint32_t hasLead;
    uint64_t lead;         /* the earliest lead over the audible paths: the common latency every path loses */
    uint64_t end;          /* one past the latest end over the audible paths */
} n60_export_set_extent;

/* Folds one path into a zero-initialised set extent (and writes its own extent to `path` when not null). The export
 * trims the common lead (0 when hasLead is 0) and sizes from end - lead. Returns 1, or 0 for a null pointer. */
int32_t n60_export_set_extent_add(n60_export_set_extent *set, const float *h, uint64_t count, float global_peak,
                                  n60_export_path_extent *path);

typedef struct n60_export_length {
    uint64_t frames;   /* the exported length */
    uint64_t needed;   /* the power of two (at least N60_EXPORT_IMPULSE_MIN_FRAMES) that holds end - lead */
    uint32_t fade;     /* 1: the response is cut, so the tail gets a fade */
    uint32_t reason;   /* 0 not cut, 1 cut to the fixed length, 2 cut to N60_EXPORT_IMPULSE_MAX_FRAMES */
} n60_export_length;

/* Length of the exported impulses for responses spanning lead .. end. With has_fixed the user's length, clamped to
 * N60_EXPORT_IMPULSE_MIN_FIXED_FRAMES .. N60_EXPORT_IMPULSE_MAX_FRAMES, is used and cut with a fade when shorter than
 * `needed`; without, `needed` up to the maximum. Returns 1, or 0 for a null pointer. */
int32_t n60_export_plan_length(uint64_t lead, uint64_t end, int32_t has_fixed, int64_t fixed_frames,
                               n60_export_length *out);

/* One exported path: source[lead ..] copied into `frames` samples (zero filled past the source), then with `fade` a
 * half-Hann fade over the last max(8, frames / 100) frames (none when frames is not longer than that). Returns 1, or 0
 * for a null pointer. */
int32_t n60_export_trim_path(const float *source, uint64_t source_count, uint64_t lead, uint32_t fade, float *out,
                             uint64_t frames);

/* Headroom (E17 S1 design note 5): one common gain brings the highest |H(f)| over every path, 20 Hz to
 * min(20 kHz, 0.45 fs), to N60_EXPORT_HEADROOM_TARGET_DB; a quieter chain is not boosted. The scan is a plain struct
 * the caller owns: begin, add each audible path, finish. Each path is transformed at the next power of two at or above
 * `frames` (zero padded), so bins are spaced fs / that size. */
typedef struct n60_export_headroom_scan {
    double sampleRate;
    uint64_t frames;
    uint64_t size;      /* transform size */
    double bestPower;   /* |H|^2 of the best bin so far */
    uint64_t bestBin;
    uint64_t lowBin;
    uint64_t highBin;
} n60_export_headroom_scan;

typedef struct n60_export_headroom {
    double peakDb;      /* -infinity when every path was silent */
    double peakHz;
    double gainDb;      /* never positive */
    double gainLinear;
} n60_export_headroom;

/* Returns 1, or 0 for a null pointer, a rate outside N60_EXPORT_HEADROOM_MIN_RATE .. MAX_RATE (or not finite)
 * or frames outside 1 .. N60_EXPORT_IMPULSE_MAX_FRAMES. */
int32_t n60_export_headroom_begin(double sample_rate, uint64_t frames, n60_export_headroom_scan *scan);
/* `h` holds `count` samples (cut to the scan's frames). Allocates its transform buffer (the core builds without
 * exceptions, so an allocation failure terminates rather than returning). Returns 1, or 0 for a null pointer or an
 * unbegun scan. */
int32_t n60_export_headroom_add(n60_export_headroom_scan *scan, const float *h, uint64_t count);
int32_t n60_export_headroom_finish(const n60_export_headroom_scan *scan, n60_export_headroom *out);

/* 10^(db / 20). */
double n60_export_db_to_gain(double db);

/* |H(hz)| of an impulse in dB, by direct evaluation of its DTFT (small checks and tests), floored at -3000 dB. */
double n60_export_magnitude_db(const float *h, uint64_t count, double sample_rate, double hz);

/* out[i] = in[i] x (float) gain_linear; in place when out == in. Returns 1, or 0 for a null pointer. */
int32_t n60_export_scale(const float *in, uint64_t count, double gain_linear, float *out);

/* ---- Filter-file shell maths (v3, E21 S15 part 3n, G119) ---- */

/* Q of each 2nd-order section of a Butterworth (family N60_GRAPH_FILTER_BUTTERWORTH, even order 2..8) or a
 * Linkwitz-Riley (N60_GRAPH_FILTER_LINKWITZ_RILEY, order 4, 8, 12 or 16: two cascaded Butterworth of half the order,
 * that half even), the way a target that redesigns sections at its own rate describes them. Section k (1-based) of a
 * Butterworth of order n has Q = 1 / (2 cos(pi (2k - 1) / (2n))); a Linkwitz-Riley repeats the list. The all-pass sum
 * of a Linkwitz-Riley 2n (n even) is the Butterworth-n list. Writes the Qs to `q` and returns their count (at most
 * N60_EXPORT_MAX_SECTIONS), or 0 when the filter would need a first-order section, the family is another one, or
 * `q` is null or `capacity` too small. */
#define N60_EXPORT_MAX_SECTIONS 8u
uint32_t n60_export_section_qs(uint32_t family, int32_t order, double *q, uint32_t capacity);

/* Whether `path` is a scaled copy of `reference` (both `count` samples): weight k = <path, ref> / <ref, ref> (0 when
 * the reference is silent), and the path matches when it is silent or its residual energy |path - k ref|^2 is at most
 * N60_EXPORT_SCALED_COPY_TOLERANCE of its own energy. Sums run in double in index order. Writes k to `weight` (when
 * not null) and returns 1 for a match, 0 for a mismatch or a null pointer. */
#define N60_EXPORT_SCALED_COPY_TOLERANCE 1e-6
int32_t n60_export_scaled_copy(const float *reference, const float *path, uint64_t count, double *weight);

/* 24-bit PCM with TPDF dither (E21 S16, moved from WAVFileWriter). `channels` is channel_count planar buffers of `frames`
 * floats. Frame by frame, channel by channel, each sample is x * 2^23 + (u1 - u2) with u1 and u2 from one xorshift32 stream
 * (a state of 0 starts at 1; each u is float(state >> 8) / 2^24, drawn in that order), rounded half away from zero and
 * clamped to -2^23 .. 2^23 - 1, then written as three little-endian bytes: frames * channel_count * 3 bytes into `out`.
 * Deterministic for a seed. Offline only. Returns 1, or 0 for a null pointer or a zero channel count. */
int32_t n60_export_pcm24_tpdf(const float *const *channels, uint32_t channel_count, uint64_t frames, uint32_t seed, uint8_t *out);

#ifdef __cplusplus
}
#endif

#endif /* N60_EXPORT_H */
