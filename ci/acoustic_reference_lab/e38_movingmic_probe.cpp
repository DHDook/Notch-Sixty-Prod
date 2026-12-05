// E38 S1: moving-microphone spatial average, acoustic reference-lab probe (multiroom, eight standard rates).
//
// For each rate the probe plays the periodic band pink excitation (n60_measure_movavg_excitation, the generator's
// type 6 table) through the multiroom reference room. Case "still": the mic stays at seat 0; the average must equal
// the cell power mean of the seat's |H|^2 on the sweep grid. Case "moving": the mic moves over four seats (equal dwell
// of three periods, 50 ms raised-cosine crossfades, the take starting a third of a period in); the 1/6-octave average
// must equal the power mean of the four seats. The probe prints one line per case; the Python driver holds the limits.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <vector>

#include "measure/offline_fft.hpp"
#include "n60/measure.h"

using n60::fft::offline::Cplx;

static const double kRates[] = {44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000};
static const double kPi = 3.14159265358979323846;

struct Grid {
    std::vector<double> hz;
    std::vector<long> lo, hi;
};

// The sweep grid: log-spaced points, each a cell of the bins within half a step either side.
static Grid gridOf(const n60_measure_movavg_params &p) {
    Grid g;
    const double fs = p.sample_rate, n = p.period_frames;
    const double minHz = std::max(p.grid_start_hz, fs / n), maxHz = std::min(p.grid_end_hz, 0.49 * fs);
    const double step = std::pow(maxHz / minHz, 1.0 / (p.grid_points - 1));
    for (uint32_t i = 0; i < p.grid_points; ++i) {
        const double f = minHz * std::pow(maxHz / minHz, double(i) / (p.grid_points - 1));
        g.hz.push_back(f);
        g.lo.push_back(std::max(1L, long(std::ceil(f / std::sqrt(step) * n / fs))));
        g.hi.push_back(std::min(long(n / 2), long(std::floor(f * std::sqrt(step) * n / fs))));
    }
    return g;
}

static double cell(const Grid &g, const n60_measure_movavg_params &p, uint32_t i, const std::vector<double> &power) {
    if (g.hi[i] >= g.lo[i]) {
        double s = 0;
        for (long k = g.lo[i]; k <= g.hi[i]; ++k) s += power[size_t(k)];
        return s / double(g.hi[i] - g.lo[i] + 1);
    }
    const double fb = g.hz[i] * p.period_frames / p.sample_rate;
    const long b = std::clamp(long(std::floor(fb)), 1L, long(p.period_frames / 2) - 1);
    const double t = fb - double(b);
    return (1 - t) * power[size_t(b)] + t * power[size_t(b + 1)];
}

static std::vector<float> seatIr(double rate, uint32_t seat, uint32_t seats) {
    n60_measure_multiroom_params m{};
    n60_measure_multiroom_defaults(rate, &m);
    m.seat_count = seats;
    for (uint32_t s = 0; s < seats; ++s) m.seat_delay_seconds[s] = 0.0007 * s;
    uint64_t len = 0, got = 0;
    n60_measure_multiroom_ir_length(&m, &len);
    std::vector<float> ir(len);
    if (n60_measure_multiroom_ir(&m, 0, seat, ir.data(), ir.size(), &got) != N60_MEASURE_OK) return {};
    ir.resize(got);
    return ir;
}

// Steady state through h (folded to the period) and the folded |H|^2 per bin.
static void through(const std::vector<float> &x, const std::vector<float> &ir, std::vector<double> &y,
                    std::vector<double> &power) {
    const uint32_t n = uint32_t(x.size());
    std::vector<double> xd(x.begin(), x.end()), h(n, 0.0);
    for (size_t i = 0; i < ir.size(); ++i) h[i % n] += ir[i];
    std::vector<Cplx> X, H;
    n60::fft::offline::realForward(xd.data(), n, X);
    n60::fft::offline::realForward(h.data(), n, H);
    std::vector<Cplx> Y(n / 2 + 1);
    power.assign(n / 2 + 1, 0.0);
    for (uint32_t k = 0; k <= n / 2; ++k) {
        Y[k] = {X[k].re * H[k].re - X[k].im * H[k].im, X[k].re * H[k].im + X[k].im * H[k].re};
        power[k] = H[k].re * H[k].re + H[k].im * H[k].im;
    }
    n60::fft::offline::realInverse(Y, n, y);
}

static std::vector<double> sixth(const std::vector<double> &hz, const std::vector<double> &power) {
    std::vector<double> out(power.size());
    for (size_t i = 0; i < power.size(); ++i) {
        double s = 0;
        int n = 0;
        for (size_t j = 0; j < power.size(); ++j)
            if (std::fabs(std::log2(hz[j] / hz[i])) <= 1.0 / 12.0) s += power[j], ++n;
        out[i] = s / n;
    }
    return out;
}

static bool inRange(const n60_measure_movavg_params &p, double f) { return f >= 30.0 && f <= 0.9 * p.high_hz; }

static int32_t run(const n60_measure_movavg_params &p, const std::vector<float> &cap, std::vector<double> &db,
                   n60_measure_movavg_status &st) {
    n60_measure_movavg *a = nullptr;
    if (n60_measure_movavg_create(&p, &a) != N60_MEASURE_OK) return -100;
    for (size_t at = 0; at < cap.size(); at += 4096)
        n60_measure_movavg_push(a, cap.data() + at, std::min<size_t>(4096, cap.size() - at), N60_MEASURE_MOVAVG_SIGNAL, 0);
    db.assign(p.grid_points, 0.0);
    const int32_t status = n60_measure_movavg_finish(a, nullptr, db.data(), nullptr, p.grid_points, &st);
    n60_measure_movavg_destroy(a);
    return status;
}

int main() {
    for (double rate : kRates) {
        n60_measure_movavg_params p{};
        n60_measure_movavg_defaults(rate, &p);
        const uint32_t n = p.period_frames;
        std::vector<float> x(n);
        if (n60_measure_movavg_excitation(&p, 1, x.data(), n) != N60_MEASURE_OK) return 2;
        const Grid g = gridOf(p);

        // Still mic at seat 0, nine periods.
        {
            std::vector<double> y, power;
            through(x, seatIr(rate, 0, 1), y, power);
            std::vector<float> cap(size_t(9) * n);
            for (size_t t = 0; t < cap.size(); ++t) cap[t] = float(y[t % n]);
            std::vector<double> db;
            n60_measure_movavg_status st{};
            const int32_t status = run(p, cap, db, st);
            double worst = 0;
            for (uint32_t i = 0; i < p.grid_points; ++i)
                if (inRange(p, g.hz[i])) worst = std::max(worst, std::fabs(db[i] - 10.0 * std::log10(cell(g, p, i, power))));
            std::printf("case still %.0f %u %d %u %.6f\n", rate, n, status, st.accepted_frames, worst);
        }

        // Moving mic over four seats.
        {
            constexpr uint32_t K = 4, dwell = 3;
            std::vector<std::vector<double>> ys(K), powers(K);
            for (uint32_t s = 0; s < K; ++s) through(x, seatIr(rate, s, K), ys[s], powers[s]);
            const uint64_t offset = n / 3, total = uint64_t(K) * dwell * n;
            const double fade = 0.05 * rate;
            auto ramp = [](double u) { return u <= 0 ? 0.0 : u >= 1 ? 1.0 : 0.5 - 0.5 * std::cos(kPi * u); };
            std::vector<float> cap(total);
            for (uint64_t t = offset; t < total + offset; ++t) {
                double v = 0;
                for (uint32_t s = 0; s < K; ++s) {
                    const double a = s == 0 ? -1e18 : double(s) * dwell * n - 0.5 * fade;
                    const double b = s + 1 == K ? 1e18 : double(s + 1) * dwell * n - 0.5 * fade;
                    const double w = ramp((double(t) - a) / fade) * (1.0 - ramp((double(t) - b) / fade));
                    v += w * ys[s][t % n];
                }
                cap[t - offset] = float(v);
            }
            std::vector<double> db;
            n60_measure_movavg_status st{};
            const int32_t status = run(p, cap, db, st);
            std::vector<double> got(p.grid_points), want(p.grid_points);
            for (uint32_t i = 0; i < p.grid_points; ++i) {
                got[i] = std::pow(10.0, db[i] / 10.0);
                double m = 0;
                for (uint32_t s = 0; s < K; ++s) m += cell(g, p, i, powers[s]);
                want[i] = m / K;
            }
            const auto gs = sixth(g.hz, got), ws = sixth(g.hz, want);
            double worst = 0;
            for (uint32_t i = 0; i < p.grid_points; ++i)
                if (inRange(p, g.hz[i])) worst = std::max(worst, std::fabs(10.0 * std::log10(gs[i] / ws[i])));
            std::printf("case moving %.0f %u %d %u %.6f\n", rate, n, status, st.accepted_frames, worst);
        }
    }
    return 0;
}
