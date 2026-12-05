#!/usr/bin/env python3
"""E37 S1: clock-follower resampler acoustic reference lab at the eight standard rates.

Builds the production core (C++20) with e37_clock_resampler_probe.cpp. A sine of f Hz (2 %, 45 % and 90 % of Nyquist) is
resampled at -300, 0 and +120 ppm. The oracle is the written model (n60/clock.h): reading a band-limited signal at positions
n (1 + ppm 1e-6) gives the same sine at f (1 + ppm 1e-6) cycles per sample with unit amplitude. The kernel targets (E37 Q1)
are a passband flat to 0.01 dB up to 0.9 of the lower Nyquist and at least 120 dB of image and alias rejection; the lab
allows 5 dB of margin for table interpolation and float rounding (-115 dB).

E37 S6 (G7): the residual phase error against the ideal delay. The written model places output frame k at the read
position the ratio recurrence gives (the start lane position plus k (1 + ppm 1e-6)), with the kernel's group delay already
taken out by the ring's start fill. So the output's fitted phase must equal the phase of the continuous sine sampled at
those exact positions. A residual at -115 dB can move the fitted phase by at most about 10^(-115/20) rad (1e-4 degrees);
the lab allows 0.001 degrees and 1e-5 output samples of delay error, at every rate, ratio and tone.
"""
import math
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
PPMS = (-300.0, 0.0, 120.0)
FRACS = (0.02, 0.45, 0.9)
FLATNESS_DB = 0.01
RESIDUAL_DB = -115.0
PHASE_DEGREES = 1e-3
DELAY_SAMPLES = 1e-5


def require(ok, detail):
    if not ok:
        raise AssertionError("E37 clock resampler reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e37-clock-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"), "-I" + str(ROOT / "core/tests"),
               str(ROOT / "ci/acoustic_reference_lab/e37_clock_resampler_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def main():
    rows = [line.split() for line in build_and_run() if line.startswith("case ")]
    require(len(rows) == len(RATES) * len(PPMS) * len(FRACS), "expected %d rows, got %d" % (len(RATES) * len(PPMS) * len(FRACS), len(rows)))
    seen = set()
    for row in rows:
        rate, ppm, frac = float(row[1]), float(row[2]), float(row[3])
        amp, residual, cps = float(row[4]), float(row[5]), float(row[6])
        require(len(row) == 9, "row without the phase columns: %s" % row)
        phase_deg, delay = float(row[7]), float(row[8])
        seen.add((rate, ppm, frac))
        want_cps = frac * rate / 2.0 / rate * (1.0 + ppm * 1e-6)
        require(abs(cps - want_cps) < 1e-12, "oracle frequency %s" % row)
        flat = abs(20.0 * math.log10(amp))
        require(flat < FLATNESS_DB, "rate %.0f ppm %.0f at %.2f Nyquist: amplitude error %.4f dB" % (rate, ppm, frac, flat))
        require(residual < RESIDUAL_DB, "rate %.0f ppm %.0f at %.2f Nyquist: residual %.1f dB" % (rate, ppm, frac, residual))
        require(abs(phase_deg) < PHASE_DEGREES, "rate %.0f ppm %.0f at %.2f Nyquist: phase error %.3g degrees" % (rate, ppm, frac, phase_deg))
        require(abs(delay) < DELAY_SAMPLES, "rate %.0f ppm %.0f at %.2f Nyquist: delay error %.3g samples" % (rate, ppm, frac, delay))
        require(abs(delay - phase_deg / 360.0 / cps) <= 1e-4 * abs(delay) + 1e-12, "rate %.0f: delay and phase disagree %s" % (rate, row))
    require(len(seen) == len(rows), "duplicate cases")
    print("E37 clock resampler reference ok: %d cases" % len(rows))


if __name__ == "__main__":
    main()
