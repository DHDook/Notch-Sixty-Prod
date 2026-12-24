#!/usr/bin/env python3
"""E38 S42 and S45 (G167, G168, G173): the Output headroom estimate against rendered peaks, acoustic reference lab at the eight standard rates.

Builds the production core (C++20) with e38_headroom_probe.cpp.
way:    a crossover output fed by two programmes with trims g0 and g1, plus a Quiet Zone feed. Independent model, all in phase at
        the EQ's centre frequency: (0.6 g0 + 0.5 g1) x 10^((6 - 3) / 20) + 10^(-12 / 20). Estimate and render must both match it
        within 0.02 dB.
silent: a room treatment on a side with no programme of its own. The treatment's resamplers (Kaiser-windowed sinc, cutoff 0.4 of
        the low rate, one down and one up) and its filter |E| = |sin(pi f / fsLow)| are worked out here again, and the render must
        match that within 0.3 dB up to 1,050 Hz. No rendered tone may pass the estimate, and the estimate is at most the EQ's
        12 dB times the filter's highest value, 1.
narrow: a +12 dB boost of Q 4 to 20 halfway between two points of the estimate's 1/48-octave grid. The boost (RBJ peaking filter,
        worked out here) is 12 dB at its centre: estimate and render must both read that within 0.02 dB.
"""
from math import cos, log10, log2, pi, sin, sqrt
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
TRIMS = ((1.0, 1.0), (0.5, 1.0), (0.0, 0.25))
TONES = (300, 600, 900, 1050, 1200, 1350, 1600)


def require(ok, detail):
    if not ok:
        raise AssertionError("E38 headroom reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e38-headroom-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"),
               str(ROOT / "ci/acoustic_reference_lab/e38_headroom_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=600)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def db(x):
    return 20 * log10(x)


def bessel_i0(x):
    total = term = 1.0
    k = 1
    while term > 1e-16 * total:
        term *= (x / (2 * k)) ** 2
        total += term
        k += 1
    return total


def resampler_gain(hz, low_rate):
    """One pass of the treatment's resampler, as a continuous Kaiser-windowed sinc sampled 128 times per low-rate sample."""
    steps, half = 128, 5
    total = value = 0.0
    for i in range(-half * steps, half * steps + 1):
        t = i / steps
        h = (0.8 if i == 0 else sin(0.8 * pi * t) / (pi * t)) * bessel_i0(8 * sqrt(max(0.0, 1 - (t / half) ** 2)))
        total += h
        value += h * cos(2 * pi * hz / low_rate * t)
    return abs(value / total)


def peaking_gain(hz, rate, centre, gain_db, q):
    """RBJ cookbook peaking filter, |H| at hz."""
    a, w0 = 10 ** (gain_db / 40), 2 * pi * centre / rate
    alpha, z = sin(w0) / (2 * q), complex(cos(2 * pi * hz / rate), -sin(2 * pi * hz / rate))
    num = (1 + alpha * a) - 2 * cos(w0) * z + (1 - alpha * a) * z * z
    den = (1 + alpha / a) - 2 * cos(w0) * z + (1 - alpha / a) * z * z
    return abs(num / den)


def main():
    rows = [line.split() for line in build_and_run()]
    ways, silents = [r for r in rows if r[0] == "way"], [r for r in rows if r[0] == "silent"]
    require(len(ways) == len(RATES) * len(TRIMS) and len(silents) == len(RATES) * len(TONES), "unexpected row count")
    require({int(r[1]) for r in ways} == set(RATES) == {int(r[1]) for r in silents}, "a rate is missing")
    narrows = [r for r in rows if r[0] == "narrow"]
    require(len(narrows) == len(RATES) * 9 and {int(r[1]) for r in narrows} == set(RATES), "narrow rows are missing")
    require({int(r[3]) for r in narrows} == {4, 10, 20}, "a Q is missing")
    for _, rate, hz, q, estimate, rendered in narrows:
        steps = 48 * log2(float(hz) / 10)
        require(abs(steps - round(steps - 0.5) - 0.5) < 1e-3, "%s Hz is not between two grid points" % hz)
        want = db(peaking_gain(float(hz), int(rate), float(hz), 12, float(q)))
        for name, value in (("estimate", float(estimate)), ("render", float(rendered))):
            require(abs(value - want) < 0.02, "%s Hz, boost at %s Hz Q %s: %s %.3f dB, model %.3f" % (rate, hz, q, name, value, want))
    worst = 0.0
    for _, rate, case, estimate, rendered in ways:
        g0, g1 = TRIMS[int(case)]
        want = db((0.6 * g0 + 0.5 * g1) * 10 ** (3 / 20) + 10 ** (-12 / 20))
        for name, value in (("estimate", float(estimate)), ("render", float(rendered))):
            worst = max(worst, abs(value - want))
            require(abs(value - want) < 0.02, "%s Hz trims %s: %s %.3f dB, model %.3f" % (rate, (g0, g1), name, value, want))
    closest = 99.0
    for _, rate, tone, estimate, rendered in silents:
        fs, hz, estimate, rendered = int(rate), float(tone), float(estimate), float(rendered)
        low = fs / (16 if fs <= 48000 else 32 if fs <= 96000 else 64 if fs <= 192000 else 128)
        if hz <= 1050:
            want = db(peaking_gain(hz, fs, 1200, 12, 4) * resampler_gain(hz, low) ** 2 * abs(sin(pi * hz / low)))
            require(abs(rendered - want) < 0.3, "%s Hz tone %s: rendered %.3f dB, model %.3f" % (rate, tone, rendered, want))
        closest = min(closest, estimate - rendered)
        require(rendered <= estimate, "%s Hz tone %s: rendered %.3f dB passes the estimate %.3f" % (rate, tone, rendered, estimate))
        require(estimate <= 12.01, "%s Hz: the estimate %.3f dB is more than the bound" % (rate, estimate))
    print("headroom estimate: crossover output with Quiet Zone within %.2g dB of the model and the render; treatment on a silent "
          "side never above the estimate (closest %.1f dB); narrow boosts within 0.02 dB; %d rates" % (worst, closest, len(RATES)))


if __name__ == "__main__":
    main()
