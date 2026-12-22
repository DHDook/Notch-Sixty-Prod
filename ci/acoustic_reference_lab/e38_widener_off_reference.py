#!/usr/bin/env python3
"""E38 S27 part 3 (G160): stereo widener switched off, acoustic reference lab at the eight standard rates.

Builds the production core (C++20) with e38_widener_off_probe.cpp. The model is independent of the core: a steady side tone
S sin(wt) leaves the widener as Im[S e^(jwt) (H_L w_L + (1 - H_L - H_H) w_M + H_H w_H)], where H_L and H_H are the
Linkwitz-Riley 4th-order low-pass and high-pass (Linkwitz and Riley, JAES 1976: two Butterworth sections each) under the
bilinear transform with the corner prewarped, evaluated in closed form from the analogue prototype. After the switch each
width returns to 1 as w(t) = 1 + (w0 - 1) exp(-t / 5 ms). The output must follow the model within 1e-4 of full scale over the
whole glide, then equal the input bit for bit from at most 60 ms after the switch: a one-pole from |w0 - 1| = 1 is inside the
core's 1e-5 park window after 57.6 ms, and a float smoother that stalls before that is snapped.
"""
from cmath import exp as cexp
from math import exp, pi, sqrt, tan
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
TONES = (60, 400, 6000)
WIDTHS = ((0.0, 2.0, 2.0), (0.5, 1.5, 1.2))
LOW, HIGH, TAU, SIDE = 200.0, 4000.0, 0.005, 0.25


def require(ok, detail):
    if not ok:
        raise AssertionError("E38 widener-off reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e38-widener-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"),
               str(ROOT / "ci/acoustic_reference_lab/e38_widener_off_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=1800)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def linkwitz_riley(rate, hz, corner, highpass):
    """LR4 at `hz`: the squared Butterworth prototype at s = j tan(pi f / fs) / tan(pi fc / fs)."""
    s = 1j * tan(pi * hz / rate) / tan(pi * corner / rate)
    section = (s * s if highpass else 1.0) / (s * s + sqrt(2.0) * s + 1.0)
    return section * section


def main():
    rows = [line.split() for line in build_and_run()]
    parked = {(int(r[1]), int(r[2]), int(r[3])): (int(r[4]), int(r[5])) for r in rows if r[0] == "parked"}
    trace = [r for r in rows if r[0] == "row"]
    require(len(parked) == len(RATES) * len(TONES) * 2 and len(trace) == len(parked) * 401, "unexpected row count")
    worst = latest = moved = 0.0
    for r in trace:
        rate, hz, case, n, out, dry = int(r[1]), int(r[2]), int(r[3]), int(r[4]), float(r[5]), float(r[6])
        low, high = linkwitz_riley(rate, hz, LOW, False), linkwitz_riley(rate, hz, HIGH, True)
        glide = 1.0 if n < 0 else exp(-(n + 1) / (rate * TAU))
        w_low, w_mid, w_high = (1.0 + (w - 1.0) * glide for w in WIDTHS[case])
        phase = cexp(2j * pi * hz * (parked[(rate, hz, case)][1] + n) / rate)
        want = (SIDE * phase * (low * w_low + (1.0 - low - high) * w_mid + high * w_high)).imag
        worst = max(worst, abs(out - want))
        moved = max(moved, abs(out - dry))
        require(abs(out - want) <= 1e-4, "%d Hz tone %d case %d sample %d: %.6f, model %.6f" % (rate, hz, case, n, out, want))
    require(moved > 0.1, "the widener did not change the signal")
    for (rate, hz, case), (n, _) in parked.items():
        latest = max(latest, 1000.0 * n / rate)
        require(1000.0 * n / rate <= 60.0, "%d Hz tone %d case %d: still differs from the input %.1f ms after the switch"
                % (rate, hz, case, 1000.0 * n / rate))
    print("widener glides off within %.2g of the model and is bit exact %.1f ms after the switch at the latest, %d rates"
          % (worst, latest, len(RATES)))


if __name__ == "__main__":
    main()
