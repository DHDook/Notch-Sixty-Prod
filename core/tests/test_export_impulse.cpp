// E21 S15 part 3a (G97): the export renderer's impulse-set maths (n60/export.h v2) at the eight standard rates. The
// headroom scan reads a known peaking filter's gain and frequency back; the stop rule, extents, length plan and fade
// follow their written rules.
#include <cmath>
#include <cstdint>
#include <algorithm>
#include <cstdio>
#include <vector>

#include "n60/export.h"

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); failures++; } } while (0)

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};

// Impulse response of one PEQ section, designed by the export domain itself, over `frames` samples.
static std::vector<float> biquadImpulse(uint32_t type, double rate, double hz, double gainDb, double q, size_t frames) {
    double c[5];
    std::vector<float> h(frames, 0.0f);
    if (n60_export_peq_biquad(type, rate, hz, gainDb, q, c) != 1) return h;
    double x1 = 0, x2 = 0, y1 = 0, y2 = 0;
    for (size_t n = 0; n < frames; ++n) {
        const double x = n == 0 ? 1.0 : 0.0;
        const double y = c[0] * x + c[1] * x1 + c[2] * x2 - c[3] * y1 - c[4] * y2;
        x2 = x1; x1 = x; y2 = y1; y1 = y;
        h[n] = float(y);
    }
    return h;
}

static n60_export_headroom headroomOf(const std::vector<std::vector<float>> &paths, double rate, uint64_t frames) {
    n60_export_headroom_scan scan{};
    n60_export_headroom out{};
    CHECK(n60_export_headroom_begin(rate, frames, &scan) == 1, "begin");
    for (const auto &p : paths) CHECK(n60_export_headroom_add(&scan, p.data(), p.size()) == 1, "add");
    CHECK(n60_export_headroom_finish(&scan, &out) == 1, "finish");
    return out;
}

static void peakAndStopRule() {
    const float x[] = {0.1f, -0.7f, 0.3f};
    CHECK(n60_export_peak(x, 3) == 0.7f && n60_export_peak(nullptr, 3) == 0.0f && n60_export_peak(x, 0) == 0.0f, "peak");
    // Before the horizon nothing stops.
    CHECK(n60_export_render_finished(4096, 8192, 1024, 0, 1.0f, 0.0f, 1.0f) == 0, "horizon");
    // A path that spoke stops when the block is at -140 dB of the reference and two blocks have run.
    CHECK(n60_export_render_finished(8192, 8192, 1024, 0, 1.0f, 1e-8f, 1.0f) == 1, "tail");
    CHECK(n60_export_render_finished(8192, 8192, 1024, 0, 1.0f, 1e-6f, 1.0f) == 0, "still ringing");
    CHECK(n60_export_render_finished(1024, 0, 1024, 0, 1.0f, 0.0f, 1.0f) == 0, "one block only");
    // The reference is the larger of this path's and earlier inputs' peaks.
    CHECK(n60_export_render_finished(8192, 0, 1024, 0, 1e-3f, 5e-8f, 1.0f) == 1, "global reference");
    CHECK(n60_export_render_finished(8192, 0, 1024, 0, 1e-3f, 5e-8f, 0.0f) == 0, "own reference");
    // A silent path runs as long as the longest earlier input, and at least the minimum.
    CHECK(n60_export_render_finished(4096, 0, 1024, 0, 0.0f, 0.0f, 1.0f) == 1, "silent minimum");
    CHECK(n60_export_render_finished(2048, 0, 1024, 0, 0.0f, 0.0f, 1.0f) == 0, "silent below minimum");
    CHECK(n60_export_render_finished(8192, 0, 1024, 16384, 0.0f, 0.0f, 1.0f) == 0, "silent below longest");
}

static void extentsLengthAndTrim() {
    for (double rate : kRates) {
        const size_t d = size_t(rate * 0.002);  // 2 ms of leading latency
        auto h = biquadImpulse(0, rate, 1000, 6, 1.3, 65536);
        std::vector<float> path(d + h.size(), 0.0f);
        for (size_t i = 0; i < h.size(); ++i) path[d + i] = h[i];
        const float global = n60_export_peak(path.data(), path.size());
        n60_export_path_extent e{};
        CHECK(n60_export_path_extent_of(path.data(), path.size(), global, &e) == 1 && e.silent == 0 && e.hasLead == 1 &&
              e.lead == d, "rate %g: lead %llu vs %zu", rate, (unsigned long long)e.lead, d);
        CHECK(e.end > d && e.end <= path.size() && std::fabs(path[e.end - 1]) > global * N60_EXPORT_TAIL_FRACTION,
              "rate %g: end %llu", rate, (unsigned long long)e.end);
        for (size_t i = e.end; i < path.size(); ++i) {
            if (std::fabs(path[i]) > global * N60_EXPORT_TAIL_FRACTION) { CHECK(false, "rate %g: past end", rate); break; }
        }
        // A path far below the set's peak is silent.
        std::vector<float> faint(path.size(), 0.0f);
        faint[d] = global * 1e-8f;
        CHECK(n60_export_path_extent_of(faint.data(), faint.size(), global, &e) == 1 && e.silent == 1 && e.end == 0, "rate %g: silent", rate);

        n60_export_length len{};
        CHECK(n60_export_plan_length(d, d + 5000, 0, 0, &len) == 1 && len.needed == 8192 && len.frames == 8192 &&
              len.fade == 0 && len.reason == 0, "rate %g: auto length", rate);
        CHECK(n60_export_plan_length(d, d + 10, 0, 0, &len) == 1 && len.frames == N60_EXPORT_IMPULSE_MIN_FRAMES, "rate %g: minimum", rate);
        CHECK(n60_export_plan_length(d, d + 5000, 1, 2048, &len) == 1 && len.frames == 2048 && len.fade == 1 && len.reason == 1,
              "rate %g: fixed shorter", rate);
        CHECK(n60_export_plan_length(d, d + 5000, 1, 16384, &len) == 1 && len.frames == 16384 && len.fade == 0, "rate %g: fixed longer", rate);
        CHECK(n60_export_plan_length(0, 3000000, 0, 0, &len) == 1 && len.frames == N60_EXPORT_IMPULSE_MAX_FRAMES && len.fade == 1 &&
              len.reason == 2 && len.needed == 4194304, "rate %g: too long", rate);
        CHECK(n60_export_plan_length(0, 100, 1, 3, &len) == 1 && len.frames == N60_EXPORT_IMPULSE_MIN_FIXED_FRAMES, "rate %g: fixed floor", rate);
        CHECK(n60_export_plan_length(0, 100, 1, 1LL << 40, &len) == 1 && len.frames == N60_EXPORT_IMPULSE_MAX_FRAMES, "rate %g: fixed cap", rate);

        // The set extent folds paths: the earliest lead and latest end over the audible ones; silent paths are skipped.
        n60_export_set_extent set{};
        n60_export_path_extent one{};
        std::vector<float> later(path.size() + 100, 0.0f);
        for (size_t i = 0; i < h.size(); ++i) later[d + 100 + i] = h[i];
        CHECK(n60_export_set_extent_add(&set, later.data(), later.size(), global, &one) == 1 && one.lead == d + 100, "later");
        CHECK(n60_export_set_extent_add(&set, faint.data(), faint.size(), global, nullptr) == 1, "faint");
        CHECK(n60_export_set_extent_add(&set, path.data(), path.size(), global, nullptr) == 1, "path");
        n60_export_path_extent pe{};
        n60_export_path_extent_of(path.data(), path.size(), global, &pe);
        CHECK(set.audiblePaths == 2 && set.hasLead == 1 && set.lead == d && set.end == std::max<uint64_t>(pe.end, one.end),
              "rate %g: set extent", rate);
        CHECK(n60_export_set_extent_add(nullptr, path.data(), path.size(), global, nullptr) == 0, "null set");

        // Trim: the response moves to index 0; without a fade it is copied exactly and zero filled.
        std::vector<float> out(8192);
        CHECK(n60_export_trim_path(path.data(), path.size(), d, 0, out.data(), out.size()) == 1, "trim");
        bool same = true;
        for (size_t i = 0; i < out.size(); ++i) same = same && out[i] == path[d + i];
        CHECK(same, "rate %g: trimmed copy", rate);
        std::vector<float> longer(path.size() + 100, 1.0f);
        CHECK(n60_export_trim_path(path.data(), path.size(), d, 0, longer.data(), longer.size()) == 1 &&
              longer.back() == 0.0f && longer[path.size() - d] == 0.0f, "rate %g: zero filled", rate);
        // Fade over the last max(8, 1%) frames: the last sample is zero, everything before the fade untouched.
        std::vector<float> ones(4096, 1.0f), faded(4096);
        CHECK(n60_export_trim_path(ones.data(), ones.size(), 0, 1, faded.data(), faded.size()) == 1, "fade");
        const size_t n = 40;
        CHECK(faded[4096 - n - 1] == 1.0f && faded.back() == 0.0f && faded[4096 - n] < 1.0f && faded[4096 - n] > 0.99f,
              "rate %g: fade shape", rate);
        for (size_t k = 4096 - n; k + 1 < 4096; ++k) CHECK(faded[k + 1] <= faded[k], "monotonic fade at %zu", k);
    }
    CHECK(n60_export_trim_path(nullptr, 3, 0, 0, nullptr, 0) == 0, "null trim");
}

static void headroomAtEightRates() {
    for (double rate : kRates) {
        const uint64_t frames = 65536;
        const double binHz = rate / double(frames);
        // +6 dB peak at 1 kHz: peak 6 dB near 1 kHz, gain -6.5 dB.
        const auto peq = biquadImpulse(0, rate, 1000, 6, 1.3, frames);
        const auto r = headroomOf({peq}, rate, frames);
        CHECK(std::fabs(r.peakDb - 6.0) < 0.05, "rate %g: peak %g dB", rate, r.peakDb);
        CHECK(std::fabs(r.peakHz - 1000) <= binHz, "rate %g: at %g Hz", rate, r.peakHz);
        CHECK(std::fabs(r.gainDb + 6.5) < 0.05 && std::fabs(r.gainLinear - std::pow(10, r.gainDb / 20)) < 1e-12,
              "rate %g: gain %g", rate, r.gainDb);
        // The loudest path over the set decides; a quiet chain is not boosted.
        auto quiet = biquadImpulse(0, rate, 3000, -10, 1, frames);
        for (auto &v : quiet) v *= 0.5f;  // a cut, 6 dB down overall: its peak is -6 dB
        const auto both = headroomOf({quiet, peq}, rate, frames);
        CHECK(both.peakDb == r.peakDb && both.peakHz == r.peakHz, "rate %g: loudest path decides", rate);
        const auto q = headroomOf({quiet}, rate, frames);
        CHECK(q.gainDb == 0.0 && std::fabs(q.peakDb + 6.0206) < 0.05, "rate %g: no boost (%g dB, peak %g)", rate, q.gainDb, q.peakDb);
        // A peak above 20 kHz is outside the band (where the rate allows it): only its skirt below 20 kHz counts.
        if (rate >= 88200) {
            const auto ultra = biquadImpulse(0, rate, 30000, 12, 2, frames);
            const auto u = headroomOf({ultra}, rate, frames);
            CHECK(u.peakDb < 6.0 && u.peakHz <= 20000.0 && u.peakHz > 20000.0 - binHz, "rate %g: 30 kHz peak ignored (%g dB at %g Hz)", rate, u.peakDb, u.peakHz);
        }
        // The DTFT magnitude agrees with the scan at the found bin.
        const double direct = n60_export_magnitude_db(peq.data(), peq.size(), rate, r.peakHz);
        CHECK(std::fabs(direct - r.peakDb) < 1e-6, "rate %g: direct %g vs %g", rate, direct, r.peakDb);
        // Scaling by the gain brings the peak to the target.
        std::vector<float> scaled(peq.size());
        CHECK(n60_export_scale(peq.data(), peq.size(), r.gainLinear, scaled.data()) == 1, "scale");
        const auto s = headroomOf({scaled}, rate, frames);
        CHECK(std::fabs(s.peakDb - N60_EXPORT_HEADROOM_TARGET_DB) < 0.01, "rate %g: scaled peak %g", rate, s.peakDb);
    }
    // Nothing audible: -infinity, no gain. A non-power-of-two length is padded to the next power of two.
    const auto none = headroomOf({}, 48000, 4096);
    CHECK(std::isinf(none.peakDb) && none.peakDb < 0 && none.gainDb == 0 && none.gainLinear == 1, "silent set");
    n60_export_headroom_scan scan{};
    CHECK(n60_export_headroom_begin(48000, 5000, &scan) == 1 && scan.size == 8192, "padded size");
    for (double rate : kRates) {
        // A length that is not a power of two is zero padded: the level and frequency still read back.
        const auto peq = biquadImpulse(0, rate, 1000, 6, 1.3, 5000);
        const auto r = headroomOf({peq}, rate, 5000);
        const double padBinHz = rate / 8192.0;
        CHECK(std::fabs(r.peakDb - 6.0) < 0.2 && std::fabs(r.peakHz - 1000) <= padBinHz, "rate %g: 5000 frames %g dB at %g Hz",
              rate, r.peakDb, r.peakHz);
    }
    // Spans beyond any render are clamped, never looped on.
    n60_export_length huge{};
    CHECK(n60_export_plan_length(0, UINT64_MAX, 0, 0, &huge) == 1 && huge.frames == N60_EXPORT_IMPULSE_MAX_FRAMES &&
          huge.reason == 2, "huge span");
    CHECK(n60_export_render_finished(UINT64_MAX, 0, UINT64_MAX, 0, 1.0f, 0.0f, 1.0f) == 0, "huge block does not wrap");
    CHECK(n60_export_headroom_begin(0, 5000, &scan) == 0 && n60_export_headroom_begin(48000, 0, &scan) == 0 &&
          n60_export_headroom_begin(48000, N60_EXPORT_IMPULSE_MAX_FRAMES + 1, &scan) == 0, "begin refusals");
    CHECK(n60_export_headroom_begin(1e-300, 5000, &scan) == 0 && n60_export_headroom_begin(1e300, 5000, &scan) == 0 &&
          n60_export_headroom_begin(NAN, 5000, &scan) == 0, "rate bounds");
    const float unit[] = {1.0f, 0, 0, 0};
    CHECK(std::fabs(n60_export_magnitude_db(unit, 4, 48000, 1234)) < 1e-12, "unit impulse 0 dB");
    const float halfUnit[] = {0.5f};
    CHECK(std::fabs(n60_export_magnitude_db(halfUnit, 1, 48000, 1234) - 20 * std::log10(0.5)) < 1e-9, "half");
    CHECK(std::fabs(n60_export_db_to_gain(-6.0) - std::pow(10, -0.3)) < 1e-15, "db to gain");
}

int main() {
    CHECK(n60_export_abi_version() == N60_EXPORT_ABI_VERSION, "version");
    peakAndStopRule();
    extentsLengthAndTrim();
    headroomAtEightRates();
    if (failures == 0) std::printf("export impulse ok\n");
    return failures ? 1 : 0;
}
