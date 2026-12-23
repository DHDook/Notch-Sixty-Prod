#!/usr/bin/env python3
"""E30 S5: the volume glide of N-channel and binaural sessions, acoustic reference lab at the eight standard rates.

Builds the production core (C++20) with e30_volume_glide_probe.cpp and checks a 1 kHz tone turned down by 20 dB against an
independent model: the tone times a gain that falls in a straight line over 50 ms (limit 2e-6 of full scale). The audible
part of a gain step is the wide-band click it adds, so the level at 10,010 Hz around the change (where the two ends of the
line add up, its worst case) is compared with that of the same change made at once: a line of duration T is lower by about
pi (f - f0) T, 63 dB here; at least 55 dB is required.
"""
from math import cos, hypot, log10, pi, sin
import subprocess
import tempfile
from pathlib import Path

from e30_seat_level_reference import RATES, ROOT, core_sources


def require(ok, detail):
    if not ok:
        raise AssertionError("E30 volume glide reference failed: " + detail)


def build_and_run():
    with tempfile.TemporaryDirectory(prefix="n60-e30-glide-") as work:
        binary = Path(work) / "probe"
        cmd = ["clang++", "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"),
               str(ROOT / "ci/acoustic_reference_lab/e30_volume_glide_probe.cpp")]
        cmd += [str(ROOT / "core/src" / (name + ".cpp")) for name in core_sources()] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=600)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def level(x, rate, hz, start, count):
    """Hann-windowed amplitude at `hz`."""
    re = im = 0.0
    for i in range(count):
        v = x[start + i] * (0.5 - 0.5 * cos(2 * pi * i / count))
        re += v * cos(2 * pi * hz * i / rate)
        im += v * sin(2 * pi * hz * i / rate)
    return hypot(re, im) * 4 / count


def main():
    played = {rate: [] for rate in RATES}
    change = {}
    for line in build_and_run():
        rate, at, sample = line.split()
        played[int(rate)].append(float(sample))
        change[int(rate)] = int(at)
    worst, least = 0.0, 1e9
    for rate in RATES:
        x, at, frames = played[rate], change[rate], rate * 0.05
        require(len(x) > at + 1.5 * frames, "%d Hz: too few samples" % rate)
        tone = [0.5 * sin(2 * pi * 1000 * n / rate) for n in range(len(x))]
        law = [1 - 0.9 * min(max((n - at + 1) / frames, 0), 1) for n in range(len(x))]
        # The core counts whole frames, at most half a frame from 50 ms.
        error = max(abs(a - b * g) for a, b, g in zip(x, tone, law))
        worst = max(worst, error)
        require(error <= 2e-6 + 0.45 * 0.5 / frames, "%d Hz: %.3g off the line" % (rate, error))
        step = [b * (1 if n < at else 0.1) for n, b in enumerate(tone)]
        start, count = at - int(0.05 * rate), int(0.15 * rate)
        click = [level(s, rate, 10010, start, count) for s in (step, x)]
        below = 20 * log10(click[0] / max(click[1], 1e-12))
        least = min(least, below)
        require(below >= 55, "%d Hz: the click is only %.1f dB below a step's" % (rate, below))
    print("volume glide: within %.2g of a straight 50 ms line, click at least %.1f dB below a step's at %d rates"
          % (worst, least, len(RATES)))


if __name__ == "__main__":
    main()
