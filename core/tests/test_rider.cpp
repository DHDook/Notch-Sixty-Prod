// E38 S47: the gain rider of the PROTECTION stage at the eight standard rates.
//   1. Every speed starts and follows the same course at every rate (G183), against an independent model of its law: a 1 s
//      follower of the limiter's reduction, then an integrator with the speed's time constant, stepped at 2 kHz.
//   2. Switched off, it lets go over its own time (G180); switched on and off quickly, no sample passes the ceiling.
//   3. The sustained reduction ahead of the rider is what the same programme reads with the rider off (G184): steady, pulsed,
//      with auto release, true-peak guard and soft clipper, across rebuilds, and with samples near the largest float.
//   4. While it lets go the graph does not idle (G180), and it idles once nothing is held.
//   5. A block without its values drops what it held for good.
//   6. The limiter switched off (E38 S48, G189): the same release over the rider's own time, then an exact bypass that idles;
//      switched on and off quickly, the limiter holds its ceiling whenever it is in, and nothing gets louder than the input.
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <functional>
#include <vector>

#include "n60/graph.h"

namespace {
int failures = 0;
#define CHECK(cond, ...) \
    do { \
        if (!(cond)) { std::fprintf(stderr, "FAIL %s:%d ", __FILE__, __LINE__); std::fprintf(stderr, __VA_ARGS__); std::fputc('\n', stderr); ++failures; } \
    } while (0)

constexpr uint32_t kBlock = 480;
constexpr double kPi = 3.14159265358979323846;
const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
const double kSeconds[] = {3, 10, 30};
double lin(double db) { return std::pow(10.0, db / 20.0); }

struct Setup {
    float ceiling = -10, attack = 1, release = 100, look = 5;
    bool guard = false, clipper = false, autoRelease = false, rider = true, limiter = true, riderBlock = true;
    float target = 2, max = 6;
    int speed = 0;
    std::vector<float> params() const {
        if (!riderBlock) return {limiter ? 1.f : 0.f, ceiling, attack, release, look, guard ? 1.f : 0.f, 1};
        return {limiter ? 1.f : 0.f, ceiling, attack, release, look, guard ? 1.f : 0.f, 1,
                clipper ? 1.f : 0.f, 6, -3, 0.5f, 0, 0, 0, rider ? 1.f : 0.f, target, max, float(speed), autoRelease ? 4.f : 0.f};
    }
};

using Signal = std::function<double(double seconds)>;

struct Rig {
    double rate;
    n60_graph *g = nullptr;
    uint64_t pos = 0;
    float peakOut = 0;
    std::vector<float> buf[2];
    n60_stage_desc st{};
    std::vector<float> p;
    Rig(double r, const Setup &s) : rate(r) {
        buf[0].resize(kBlock);
        buf[1].resize(kBlock);
        CHECK(n60_graph_build(describe(s), &g) == N60_STATUS_OK, "build at %.0f", rate);
    }
    ~Rig() { n60_graph_retire(g); }
    Rig(const Rig &) = delete;
    Rig &operator=(const Rig &) = delete;
    n60_graph_desc d{};
    const n60_graph_desc *describe(const Setup &s) {
        p = s.params();
        st = {};
        st.structSize = sizeof st;
        st.kind = N60_STAGE_PROTECTION;
        st.stageId = 20;
        st.laneA = N60_LANE_ALL;
        st.params = p.data();
        st.paramCount = uint32_t(p.size());
        d = {};
        d.structSize = sizeof d;
        d.abiVersion = N60_GRAPH_ABI_VERSION;
        d.sampleRate = rate;
        d.maxBlockFrames = kBlock;
        d.inputChannels = d.outputChannels = 2;
        d.stages = &st;
        d.stageCount = 1;
        return &d;
    }
    // The app's rebuild for such a change: the linear fade where the delays match (UnifiedGraphFadeLaw.linearAtEqualDelay)
    // and no CPU budget, which would let a busy machine refuse the change by the clock (UnifiedGraphHost.setFadeLaw).
    void publish(const Setup &s) {
        n60_rebuild_options o{};
        o.structSize = sizeof o;
        o.fadeMs = 20;
        o.cpuBudgetPercent = 0;
        o.reserved = 2;
        CHECK(n60_graph_set_rebuild_options(g, &o) == N60_STATUS_OK, "options at %.0f", rate);
        CHECK(n60_graph_publish(g, describe(s)) == N60_STATUS_OK, "publish at %.0f", rate);
    }
    // Renders up to `seconds` of absolute time; `each` sees every output sample of lane 0.
    void until(double seconds, const Signal &x, const std::function<void(double, float)> &each = {}) {
        const uint64_t end = uint64_t(std::llround(seconds * rate));
        while (pos < end) {
            const uint32_t n = uint32_t(std::min<uint64_t>(kBlock, end - pos));
            for (uint32_t i = 0; i < n; ++i) {
                buf[0][i] = float(x(double(pos + i) / rate));
                buf[1][i] = 0.5f * buf[0][i];
            }
            float *io[2] = {buf[0].data(), buf[1].data()};
            CHECK(n60_graph_process(g, io, io, n) == N60_STATUS_OK, "process");
            for (uint32_t i = 0; i < n; ++i) {
                peakOut = std::fmax(peakOut, std::fabs(buf[0][i]));
                if (each) each(double(pos + i) / rate, buf[0][i]);
            }
            pos += n;
        }
        n60_graph_collect(g);
    }
    n60_dynamics_readback read() {
        n60_dynamics_readback r{};
        r.structSize = sizeof r;
        CHECK(n60_graph_read_dynamics(g, 20, 0, &r) == N60_STATUS_OK, "read");
        return r;
    }
};

// 1. A constant level needs a constant total reduction, so limiter + rider stay close to it once the limiter is in.
void everySpeedStarts() {
    for (int speed = 0; speed < 3; ++speed) {
        for (double need : {3.0, 5.0, 9.0}) {
            const double level = lin(-10.0 + need), target = 2, max = 6, h = 1.0 / 2000.0;
            std::vector<double> model;  // the attenuation every half second
            double follow = 0, atten = 0, gain = lin(-need);  // the limiter releases (100 ms) as the rider takes over
            for (int k = 1; k <= 8000; ++k) {
                follow += (1 - std::exp(-h)) * (-20 * std::log10(gain) - follow);
                const double want = std::fmin(max, std::fmax(0.0, atten + follow - target));
                atten += (1 - std::exp(-h / kSeconds[speed])) * (want - atten);
                gain += (1 - std::exp(-h / 0.1)) * (lin(atten - need) - gain);
                if (k % 1000 == 0) model.push_back(atten);
            }
            for (double rate : kRates) {
                Setup s;
                s.speed = speed;
                Rig r(rate, s);
                for (size_t k = 0; k < model.size(); ++k) {
                    r.until(0.5 * double(k + 1), [&](double) { return level; });
                    const auto rb = r.read();
                    CHECK(std::fabs(rb.riderNowDb - model[k]) < 0.012 + 0.01 * model[k], "speed %d need %.0f %.0f Hz at %.1f s: rider %.4f, model %.4f",
                          speed, need, rate, 0.5 * double(k + 1), rb.riderNowDb, model[k]);
                    CHECK(std::fabs(rb.riderNowDb + rb.grNowDb - need) < 0.2, "speed %d %.0f Hz total %.4f", speed, rate, rb.riderNowDb + rb.grNowDb);
                }
                CHECK(r.read().riderNowDb > 0.01f, "speed %d need %.0f %.0f Hz never started", speed, need, rate);
                CHECK(r.peakOut <= float(lin(-10)) * 1.00001f, "speed %d %.0f Hz over the ceiling: %.6f", speed, rate, r.peakOut);
            }
        }
    }
    for (double rate : kRates) {  // under the target it stays exactly off
        Setup s;
        s.speed = 2;
        Rig r(rate, s);
        r.until(3, [&](double) { return lin(-10 + 1.9); });
        CHECK(r.read().riderNowDb == 0.0f && r.read().riderMaxDb == 0.0f, "%.0f Hz rider moved under its target", rate);
    }
}

// 2. Loud for a while, then a quiet level the limiter leaves alone: the output is the input less what the rider still holds.
void letsGoOverItsOwnTime() {
    for (double rate : kRates) {
        for (int speed = 0; speed < 2; ++speed) {
            Setup s;
            s.speed = speed;
            s.target = 0.5f;
            Rig r(rate, s);
            const double quiet = 0.02;
            r.until(4, [&](double) { return lin(-1); });
            const double held = r.read().riderNowDb;
            CHECK(held > 1.5, "%.0f Hz speed %d holds %.3f", rate, speed, held);
            s.rider = false;
            r.publish(s);
            double worst = 0, last = -1, step = 0;
            r.until(8, [&](double) { return quiet; }, [&](double t, float y) {
                if (t < 4.05) return;  // the look-ahead still holds the loud part
                const double gain = 20 * std::log10(std::fabs(y) / quiet);
                worst = std::fmax(worst, std::fabs(gain + held * std::exp(-(t - 4) / kSeconds[speed])));
                if (last > -1000 && t > 4.0501) step = std::fmax(step, std::fabs(gain - last));
                last = gain;
            });
            CHECK(worst < 0.05, "%.0f Hz speed %d: %.4f dB away from letting go over %.0f s", rate, speed, worst, kSeconds[speed]);
            CHECK(step < 0.002, "%.0f Hz speed %d: a step of %.4f dB", rate, speed, step);
            CHECK(std::fabs(r.read().riderNowDb - held * std::exp(-4 / kSeconds[speed])) < 0.05, "%.0f Hz speed %d reads %.4f", rate, speed, r.read().riderNowDb);
        }
        // On and off every 90 ms over loud programme: a change may land in the fade of the one before it.
        for (bool guard : {false, true}) {
            Setup s;
            s.target = 0.5f;
            s.guard = guard;
            Rig r(rate, s);
            const Signal loud = [&](double t) { return 0.9 * std::sin(2 * kPi * 997 * t) * (std::fmod(t, 0.21) < 0.13 ? 1.0 : 0.1); };
            r.until(3, loud);
            const double before = r.read().riderNowDb;
            CHECK(before > 0.5, "%.0f Hz rider %.3f before switching", rate, before);
            r.peakOut = 0;
            for (int k = 1; k <= 20; ++k) {
                s.rider = k % 2 == 0;
                r.publish(s);
                r.until(3 + 0.09 * k, loud);
            }
            // The guard limits true peaks at the oversampled rate; coming back down can add a little at a sample.
            CHECK(r.peakOut <= float(lin(-10) * (guard ? 1.012 : 1.00001)), "%.0f Hz guard %d: %.5f over %.5f while switching", rate, guard, r.peakOut, lin(-10));
            CHECK(r.read().riderNowDb > 0.3 * before, "%.0f Hz switching dropped the rider to %.3f from %.3f", rate, r.read().riderNowDb, before);
        }
    }
}

// 3. Twin graphs on one programme, rider on and off.
void readsAsWithoutTheRider() {
    struct Case { const char *name; float release, look, ceiling; bool guard, clipper, autoRelease; double on, amp, tolerance; };
    const Case cases[] = {
        {"steady", 100, 5, -10, true, false, false, 0.5, 0.85, 0.05},
        {"pulsed", 100, 5, -10, true, false, false, 0.25, 0.85, 0.15},
        {"pulsed, no guard", 100, 5, -10, false, false, false, 0.25, 0.85, 0.15},
        {"short hits, long release", 500, 10, -10, true, false, false, 0.05, 0.85, 0.15},
        {"short hits, short release", 20, 2, -10, true, false, false, 0.05, 0.85, 0.15},
        {"no look-ahead", 100, 0, -10, false, false, false, 0.25, 0.85, 0.15},
        {"auto release", 100, 5, -10, true, false, true, 0.25, 0.85, 0.15},
        {"soft clipper", 100, 5, -10, true, true, false, 0.25, 0.85, 0.35},
        {"usual ceiling", 100, 5, -1, true, false, false, 0.25, 1.6, 0.15},
    };
    for (const Case &c : cases) {
        for (double rate : kRates) {
            Setup s;
            s.release = c.release; s.look = c.look; s.ceiling = c.ceiling; s.guard = c.guard; s.clipper = c.clipper; s.autoRelease = c.autoRelease;
            s.target = 0.5f;
            Setup plain = s;
            plain.rider = false;
            Rig on(rate, s), off(rate, plain);
            const Signal x = [&](double t) { return std::fmod(t, 0.5) < c.on ? c.amp * std::sin(2 * kPi * 997 * t) : 0.0; };
            double low = 0, high = 0, most = 0;
            for (int k = 1; k <= 120; ++k) {
                on.until(0.05 * k, x);
                off.until(0.05 * k, x);
                const auto a = on.read(), b = off.read();
                most = std::fmax(most, a.riderNowDb);
                low = std::fmin(low, double(a.sustainedPreRiderDb) - b.sustainedNowDb);
                high = std::fmax(high, double(a.sustainedPreRiderDb) - b.sustainedNowDb);
                CHECK(a.sustainedPreRiderDb >= a.sustainedNowDb && b.sustainedPreRiderDb == b.sustainedNowDb, "%s order", c.name);
                if (k == 70) {  // an unrelated rebuild carries it over
                    on.publish(s);
                    off.publish(plain);
                }
            }
            CHECK(most > 0.3, "%s %.0f Hz: the rider took %.3f only", c.name, rate, most);
            CHECK(low > -0.03 && high < c.tolerance, "%s %.0f Hz: rider on reads %.4f to %.4f dB from rider off", c.name, rate, low, high);
        }
    }
    for (bool clipper : {false, true}) {  // stays finite, and recovers
        Setup s;
        s.target = 0.5f;
        s.clipper = clipper;
        s.guard = true;
        Rig r(48000, s);
        const Signal tone = [](double t) { return 0.85 * std::sin(2 * kPi * 997 * t); };
        r.until(2, tone);
        r.until(2.01, [](double) { return 3.0e38; });
        const auto hit = r.read();
        CHECK(std::isfinite(hit.sustainedPreRiderDb), "huge samples read %g", hit.sustainedPreRiderDb);
        r.until(14, tone);
        CHECK(std::fabs(r.read().sustainedPreRiderDb - (r.read().sustainedNowDb + r.read().riderNowDb)) < 0.3 || clipper,
              "after huge samples %.3f, limiter %.3f, rider %.3f", r.read().sustainedPreRiderDb, r.read().sustainedNowDb, r.read().riderNowDb);
    }
}

// 5. A block without the rider's values drops what it held for good: it never comes back with a later block that has them,
// neither as attenuation nor, with the rider on again, as the sustained reduction it goes by.
void droppedWithItsParameters() {
    for (double rate : kRates) for (bool on : {false, true}) {
        Setup s;
        s.target = 0.5f;
        Rig r(rate, s);
        r.until(3, [&](double) { return lin(-1); });
        CHECK(r.read().riderNowDb > 1.5f, "%.0f Hz holds %.3f", rate, r.read().riderNowDb);
        s.rider = false;
        s.riderBlock = false;
        r.publish(s);
        r.until(3.5, [&](double) { return 0.02; });
        s.riderBlock = true;
        s.rider = on;
        r.publish(s);
        double worst = 0;
        r.until(4, [&](double) { return 0.02; }, [&](double, float y) { worst = std::fmax(worst, std::fabs(20 * std::log10(std::fabs(y) / 0.02))); });
        CHECK(worst < 0.01, "%.0f Hz: %.4f dB came back", rate, worst);
        (void)r.read();
        CHECK(r.read().riderNowDb == 0.0f && r.read().riderMaxDb == 0.0f, "%.0f Hz still reads a rider", rate);
    }
}

// 4. Idle.
void doesNotIdleWhileLettingGo() {
    for (double rate : kRates) {
        Setup s;
        s.target = 0.5f;
        Rig r(rate, s);
        n60_graph_set_idle_policy(r.g, 1);
        const Signal silence = [](double) { return 0.0; };
        r.until(3, [&](double) { return lin(-1); });
        s.rider = false;
        r.publish(s);
        r.until(3.1, [&](double) { return 0.01; });
        const double held = r.read().riderNowDb;
        r.until(7, silence);
        n60_idle_status st{};
        st.structSize = sizeof st;
        CHECK(n60_graph_get_idle_status(r.g, &st) == N60_STATUS_OK && st.idle == 0 && st.blockers == N60_IDLE_BLOCK_RIDER, "%.0f Hz idle %u blockers %u while letting go", rate, st.idle, st.blockers);
        CHECK(std::fabs(r.read().riderNowDb - held * std::exp(-3.9 / 3)) < 0.02, "%.0f Hz still holds %.4f of %.4f", rate, r.read().riderNowDb, held);
        if (rate > 48000) continue;  // the rest is seconds, not frames
        r.until(60, silence);
        CHECK(n60_graph_get_idle_status(r.g, &st) == N60_STATUS_OK && st.idle == 1 && st.blockers == 0, "%.0f Hz idles once let go: %u %u", rate, st.idle, st.blockers);
        CHECK(r.read().riderNowDb == 0.0f, "%.0f Hz still holds", rate);
    }
}

// 6. The rider's own switch stays on, as in the app.
void limiterOffLetsGoOverItsOwnTime() {
    for (double rate : kRates) {
        for (int speed = 0; speed < 3; ++speed) for (bool guard : {false, true}) for (bool riderToo : {false, true}) {
            Setup s;
            s.speed = speed;
            s.target = 0.5f;
            s.guard = guard;
            Rig r(rate, s);
            const double quiet = 0.02;
            r.until(4, [&](double) { return lin(-1); });
            const double held = r.read().riderNowDb;
            CHECK(held > 0.6, "%.0f Hz speed %d holds %.3f", rate, speed, held);
            s.limiter = false;
            s.rider = !riderToo;
            r.publish(s);
            double worst = 0, last = -1000, step = 0;
            r.until(7, [&](double) { return quiet; }, [&](double t, float y) {
                if (t < 4.05) return;  // the crossfade, over the change of delay
                const double gain = 20 * std::log10(std::fabs(y) / quiet);
                worst = std::fmax(worst, std::fabs(gain + held * std::exp(-(t - 4) / kSeconds[speed])));
                if (last > -1000) step = std::fmax(step, std::fabs(gain - last));
                last = gain;
            });
            const auto rb = r.read();
            CHECK(worst < 0.05, "%.0f Hz speed %d guard %d: %.4f dB away from letting go after the limiter", rate, speed, guard, worst);
            CHECK(step < 0.002, "%.0f Hz speed %d guard %d: a step of %.4f dB", rate, speed, guard, step);
            CHECK(std::fabs(rb.riderNowDb - held * std::exp(-3 / kSeconds[speed])) < 0.05 && rb.grNowDb == 0.0f && rb.guardActive == 0,
                  "%.0f Hz speed %d reads rider %.4f, limiter %.4f, guard %u", rate, speed, rb.riderNowDb, rb.grNowDb, rb.guardActive);
        }
        // On and off every 90 ms.
        Setup s;
        s.target = 0.5f;
        Rig r(rate, s);
        const Signal loud = [&](double t) { return 0.9 * std::sin(2 * kPi * 997 * t); };
        r.until(3, loud);
        const double before = r.read().riderNowDb;
        float on = 0, off = 0;
        for (int k = 1; k <= 20; ++k) {
            s.limiter = k % 2 == 0;
            r.publish(s);
            const double from = 3 + 0.09 * (k - 1);
            float &peak = s.limiter ? on : off;
            r.until(from + 0.09, loud, [&](double t, float y) { if (t > from + 0.045) peak = std::fmax(peak, std::fabs(y)); });
        }
        n60_rebuild_status st{};
        st.structSize = sizeof st;
        CHECK(n60_graph_get_rebuild_status(r.g, &st) == N60_STATUS_OK && st.completed == 20 && st.refused == 0 && st.cancelled == 0 && st.state == 0,
              "%.0f Hz: %llu of 20 changes made, %llu refused", rate, static_cast<unsigned long long>(st.completed), static_cast<unsigned long long>(st.refused));
        CHECK(on > 0 && on <= float(lin(-10)) * 1.00001f, "%.0f Hz: %.5f over %.5f with the limiter back in", rate, on, lin(-10));
        CHECK(off <= 0.9 * lin(-0.3 * before), "%.0f Hz: %.5f with the limiter out, the rider held %.3f dB", rate, off, before);
        CHECK(r.read().riderNowDb > 0.3 * before, "%.0f Hz switching dropped the rider to %.3f from %.3f", rate, r.read().riderNowDb, before);
    }
    // Once let go: the input again, bit for bit, and idle.
    for (double rate : {44100.0, 48000.0}) {
        Setup s;
        s.target = 0.5f;
        Rig r(rate, s);
        n60_graph_set_idle_policy(r.g, 1);
        r.until(3, [&](double) { return lin(-1); });
        s.limiter = false;
        r.publish(s);
        const Signal tone = [](double t) { return 0.3 * std::sin(2 * kPi * 440 * t); };
        r.until(60, tone);
        bool exact = true;
        r.until(61, tone, [&](double t, float y) { exact = exact && y == float(tone(t)); });
        CHECK(exact && r.read().riderNowDb == 0.0f, "%.0f Hz is not a bypass once the rider let go", rate);
        r.until(240, [](double) { return 0.0; });  // with the rider's switch on, the tail covers a full hold
        n60_idle_status st{};
        st.structSize = sizeof st;
        CHECK(n60_graph_get_idle_status(r.g, &st) == N60_STATUS_OK && st.idle == 1, "%.0f Hz does not idle: blockers %u, silent %u of %u", rate, st.blockers, st.silentFrames, st.holdFrames);
    }
}
}  // namespace

int main() {
    everySpeedStarts();
    letsGoOverItsOwnTime();
    readsAsWithoutTheRider();
    droppedWithItsParameters();
    doesNotIdleWhileLettingGo();
    limiterOffLetsGoOverItsOwnTime();
    if (failures == 0) std::puts("n60core rider: ok");
    return failures == 0 ? 0 : 1;
}
