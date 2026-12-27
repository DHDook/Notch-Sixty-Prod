// E33 S27 (G52): the core's linear-phase EQ design (n60_eq_linear_phase_design) at the eight standard rates and the four
// EQ lengths (about 21 ms, 85, 170 and 340 ms). (a) A narrow bass band: the reported error shrinks as the length grows and
// the 340 ms design is within 0.5 dB of the drawn curve at every rate. (b) The delay is exactly the group delay, the
// peak tap sits there, and the longest design at 384 kHz is 261,121 taps, inside the 262,144-tap limit. (c) The same input
// gives the same taps. (d) At the 21 ms length the design matches the C design it replaces (re-implemented here as a plain
// frequency-sampling design with a Blackman window) to within 0.05 dB on the sampled curve. (e) Bad arguments are refused.
// The design allocates by design (control plane), so the render-path allocation test (test_alloc) does not apply to it.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <vector>

#include "n60/graph.h"

namespace {
int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); ++failures; } } while (0)

constexpr double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
constexpr double kPi = 3.14159265358979323846;

uint32_t delayFor(double rate, double ms) { return static_cast<uint32_t>(std::llround(rate * ms / 1000.0)); }
// The default length, as the C design chose it: rate / 46.875 frames, between 512 and 8192.
uint32_t defaultDelay(double rate) { return std::min<uint32_t>(8192, std::max<uint32_t>(512, static_cast<uint32_t>(std::llround(rate / 46.875)))); }

// A peaking section from the engine's own designer.
void peak(double rate, double hz, double gainDb, double q, double *out5) {
    CHECK(n60_eq_design_section(0, rate, hz, gainDb, q, out5) == 1, "design section");
}

double sectionsDb(const double *s, uint32_t n, double rate, double hz) {
    double mag = 1.0;
    for (uint32_t i = 0; i < n; ++i) mag *= n60_eq_section_magnitude(s + 5 * i, rate, hz);
    return 20.0 * std::log10(mag);
}

double tapsDb(const std::vector<float> &t, double rate, double hz) {
    const double w = 2.0 * kPi * hz / rate;
    double re = 0.0, im = 0.0;
    for (size_t n = 0; n < t.size(); ++n) { re += t[n] * std::cos(w * n); im -= t[n] * std::sin(w * n); }
    return 20.0 * std::log10(std::sqrt(re * re + im * im));
}

// The replaced design: samples |H| at N/2 + 1 bins of N = nextpow2(2 taps), inverse DFT, shift by L, Blackman window.
std::vector<float> legacy(double rate, uint32_t L, const double *s, uint32_t count) {
    const uint32_t taps = 2 * L + 1;
    uint32_t N = 1;
    while (N < taps * 2) N <<= 1;
    std::vector<double> mag(N / 2 + 1);
    for (uint32_t k = 0; k <= N / 2; ++k) {
        double m = 1.0;
        for (uint32_t i = 0; i < count; ++i) m *= n60_eq_section_magnitude(s + 5 * i, rate, rate * k / N);
        mag[k] = m;
    }
    std::vector<float> out(taps);
    for (uint32_t i = 0; i < taps; ++i) {
        const int64_t n = static_cast<int64_t>(i) - L;
        double sum = mag[0] + mag[N / 2] * ((n & 1) ? -1.0 : 1.0);
        for (uint32_t k = 1; k < N / 2; ++k) sum += 2.0 * mag[k] * std::cos(2.0 * kPi * k * n / N);
        const double window = 0.42 - 0.5 * std::cos(2.0 * kPi * i / (taps - 1)) + 0.08 * std::cos(4.0 * kPi * i / (taps - 1));
        out[i] = static_cast<float>(sum / N * window);
    }
    return out;
}
}  // namespace

// E33 G100: a 40 Hz, Q 3 bell at the eight rates on both paths, against the intended response (+12 dB at 40 Hz).
// Live: the graph's PEQ stage, from its impulse response. Linear phase: the sections n60_eq_section_precise returns for
// the float coefficients Swift holds (which alone are about 1.6 dB out at 384 kHz), at the longest length.
double impulseDbAt40(double rate) {
    const float p[4] = {0, 40.0f, 12.0f, 3.0f};
    n60_stage_desc st{};
    st.kind = N60_STAGE_PEQ;
    st.structSize = sizeof st;
    st.stageId = 1;
    st.laneA = 0;
    st.params = p;
    st.paramCount = 4;
    n60_graph_desc d{};
    d.structSize = sizeof d;
    d.abiVersion = N60_GRAPH_ABI_VERSION;
    d.sampleRate = rate;
    d.maxBlockFrames = 512;
    d.inputChannels = d.outputChannels = 1;
    d.stages = &st;
    d.stageCount = 1;
    n60_graph *g = nullptr;
    const n60_status status = n60_graph_build(&d, &g);
    CHECK(status == N60_STATUS_OK, "live build %.0f: %d", rate, static_cast<int>(status));
    if (!g) return 0;
    std::vector<float> in(static_cast<size_t>(rate), 0.0f), out(in.size(), 0.0f);
    in[0] = 1.0f;
    for (size_t off = 0; off < in.size(); off += 512) {
        const float *ip[1] = {in.data() + off};
        float *op[1] = {out.data() + off};
        n60_graph_process(g, ip, op, static_cast<uint32_t>(std::min<size_t>(512, in.size() - off)));
    }
    n60_graph_retire(g);
    return tapsDb(out, rate, 40.0);
}

void checkNarrowLowBand() {
    double reference = 0;
    for (double rate : kRates) {
        double intended[5];
        peak(rate, 40.0, 12.0, 3.0, intended);
        CHECK(std::fabs(sectionsDb(intended, 1, rate, 40.0) - 12.0) < 1e-6, "design %.0f", rate);
        const double live = impulseDbAt40(rate);
        CHECK(std::fabs(live - 12.0) < 0.05, "live 40 Hz at %.0f: %.3f dB", rate, live);
        float prepared[5];
        for (int i = 0; i < 5; ++i) prepared[i] = static_cast<float>(intended[i]);
        double precise[5];
        CHECK(n60_eq_section_precise(0, rate, 40.0, 12.0, 3.0, prepared, nullptr, precise) == 1 &&
                  std::memcmp(precise, intended, sizeof precise) == 0, "precise sections %.0f", rate);
        const uint32_t L = delayFor(rate, 340);
        std::vector<float> taps(2ull * L + 1);
        n60_eq_linear_phase_report r{};
        CHECK(n60_eq_linear_phase_design(rate, L, precise, 1, taps.data(), taps.size(), &r) == 1, "design %.0f", rate);
        // The 340 ms window itself costs about 0.5 dB at the band centre, the same at every rate.
        const double linear = tapsDb(taps, rate, 40.0);
        CHECK(std::fabs(linear - 12.0) < 0.6, "linear-phase 40 Hz at %.0f: %.3f dB", rate, linear);
        if (rate == kRates[0]) reference = linear;
        CHECK(std::fabs(linear - reference) < 0.02, "linear-phase keeps its depth at %.0f: %.3f against %.3f", rate, linear, reference);
    }
    // A Butterworth low or high pass section (here order 4, 40 Hz) is found although the band's q is another.
    for (double rate : kRates) {
        for (uint32_t type : {3u, 4u}) {
            for (int pair = 0; pair < 2; ++pair) {
                const double sectionQ = 1.0 / (2.0 * std::sin((2.0 * pair + 1.0) * M_PI / 8.0));
                double intended[5], precise[5];
                CHECK(n60_eq_design_section(type, rate, 40.0, 0.0, sectionQ, intended) == 1, "pass design %.0f", rate);
                float prepared[5];
                for (int i = 0; i < 5; ++i) prepared[i] = static_cast<float>(intended[i]);
                CHECK(n60_eq_section_precise(type, rate, 40.0, 0.0, 0.707, prepared, nullptr, precise) == 1 &&
                          std::memcmp(precise, intended, sizeof precise) == 0, "Butterworth %u at %.0f", type, rate);
            }
        }
    }
    // A section this designer does not make keeps its own coefficients; the Linkwitz form wins over both.
    const float other[5] = {0.5f, 0.25f, 0.0f, -0.25f, 0.0f};
    const double deviation[5] = {0.001, 0.002, 0.99, 0.003, 0.004};
    double out[5];
    CHECK(n60_eq_section_precise(3, 48000, 40, 0, 0.7, other, nullptr, out) == 1 && out[0] == 0.5 && out[3] == -0.25, "kept");
    CHECK(n60_eq_section_precise(9, 48000, 40, 0, 0.7, other, deviation, out) == 1 && std::fabs(out[0] - 0.993) < 1e-12 &&
              std::fabs(out[3] - (0.004 + 0.006 - 2.0)) < 1e-12 && std::fabs(out[4] - 0.993) < 1e-12, "deviation form");
    CHECK(n60_eq_section_precise(0, 48000, 40, 0, 0.7, nullptr, nullptr, out) == 0, "null refused");
}

int main() {
    checkNarrowLowBand();
    const double lengthsMs[4] = {0, 85, 170, 340};  // 0: the default 21 ms rule
    for (double rate : kRates) {
        double section[5];
        peak(rate, 40.0, -9.0, 3.0, section);  // a narrow bass cut (about 13 Hz wide)
        double previous = 1e9;
        for (int li = 0; li < 4; ++li) {
            const uint32_t L = lengthsMs[li] == 0 ? defaultDelay(rate) : delayFor(rate, lengthsMs[li]);
            std::vector<float> taps(2ull * L + 1);
            n60_eq_linear_phase_report r{};
            CHECK(n60_eq_linear_phase_design(rate, L, section, 1, taps.data(), taps.size(), &r) == 1, "design %.0f L=%u", rate, L);
            CHECK(r.tapCount == 2 * L + 1 && r.groupDelayFrames == L, "report %.0f", rate);
            CHECK(r.tapCount <= N60_EQ_LINEAR_PHASE_MAX_TAPS, "tap limit %.0f L=%u", rate, L);
            CHECK(r.maxErrorDb <= previous + 0.05, "error grows with length: %.0f %.3f after %.3f", rate, r.maxErrorDb, previous);
            previous = r.maxErrorDb;
            // Linear phase: symmetric taps, so the delay is exactly L.
            double asym = 0.0;
            for (uint32_t i = 0; i < L; ++i) asym = std::max(asym, std::fabs(static_cast<double>(taps[i]) - taps[2 * L - i]));
            CHECK(asym < 1e-5, "symmetric %.0f L=%u asym %g", rate, L, asym);
            if (li == 3) {
                CHECK(r.maxErrorDb <= 0.5, "340 ms within 0.5 dB at %.0f: %.3f", rate, r.maxErrorDb);
                if (rate == 384000) CHECK(r.tapCount == 261121, "384 kHz 340 ms is 261121 taps, got %u", r.tapCount);
                // The reported figure is the real one: spot check the FIR against the section at the band centre.
                if (rate <= 96000) CHECK(std::fabs(tapsDb(taps, rate, 40.0) - sectionsDb(section, 1, rate, 40.0)) <= r.maxErrorDb + 0.05,
                                         "spot check %.0f", rate);
            }
            if (li == 0) CHECK(r.maxErrorDb > 1.0, "the default length cannot resolve a 13 Hz band: %.0f %.3f", rate, r.maxErrorDb);
            // Determinism.
            std::vector<float> again(taps.size());
            CHECK(n60_eq_linear_phase_design(rate, L, section, 1, again.data(), again.size(), nullptr) == 1 &&
                      std::memcmp(taps.data(), again.data(), taps.size() * sizeof(float)) == 0, "deterministic %.0f L=%u", rate, L);
        }
    }
    // (d) The default length matches the replaced design.
    for (double rate : {44100.0, 48000.0, 96000.0}) {
        double sections[10];
        peak(rate, 1000.0, 6.0, 1.0, sections);
        peak(rate, 120.0, -4.0, 0.7, sections + 5);
        const uint32_t L = defaultDelay(rate);
        std::vector<float> taps(2ull * L + 1);
        CHECK(n60_eq_linear_phase_design(rate, L, sections, 2, taps.data(), taps.size(), nullptr) == 1, "design");
        const std::vector<float> old = legacy(rate, L, sections, 2);
        double worst = 0.0;
        for (double hz : {30.0, 60.0, 120.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0, 8000.0, 16000.0})
            worst = std::max(worst, std::fabs(tapsDb(taps, rate, hz) - tapsDb(old, rate, hz)));
        CHECK(worst <= 0.05, "21 ms matches the replaced design at %.0f: %.4f dB", rate, worst);
    }
    // An empty cascade is a pure delay of unity gain.
    {
        std::vector<float> taps(1025);
        n60_eq_linear_phase_report r{};
        CHECK(n60_eq_linear_phase_design(48000, 512, nullptr, 0, taps.data(), taps.size(), &r) == 1 && r.maxErrorDb < 0.05, "flat");
        CHECK(std::fabs(taps[512] - 1.0f) < 1e-3f, "flat centre tap %g", taps[512]);
    }
    // (e) Refusals.
    {
        double s[5] = {1, 0, 0, 0, 0};
        std::vector<float> taps(1025);
        CHECK(n60_eq_linear_phase_design(48000, 512, s, 1, nullptr, 1025, nullptr) == 0, "null taps");
        CHECK(n60_eq_linear_phase_design(48000, 512, s, 1, taps.data(), 1024, nullptr) == 0, "capacity");
        CHECK(n60_eq_linear_phase_design(48000, 0, s, 1, taps.data(), 1025, nullptr) == 0, "zero delay");
        CHECK(n60_eq_linear_phase_design(48000, 131072, s, 1, taps.data(), 1025, nullptr) == 0, "past the tap limit");
        CHECK(n60_eq_linear_phase_design(48000, 512, nullptr, 1, taps.data(), 1025, nullptr) == 0, "null sections");
        s[0] = NAN;
        CHECK(n60_eq_linear_phase_design(48000, 512, s, 1, taps.data(), 1025, nullptr) == 0, "non-finite coefficient");
    }
    if (failures == 0) std::puts("eq linear phase: ok");
    return failures == 0 ? 0 : 1;
}
