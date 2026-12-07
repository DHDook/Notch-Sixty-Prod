#!/usr/bin/env python3
"""E38 S11: suggested crossover frequency, acoustic reference lab at the eight standard rates.

Builds the production core (C++20) with e38_xoversuggest_probe.cpp. Mains/sub: the multiroom reference room with two
mains (Linkwitz-Riley 4 high-pass at 70 Hz) and a sub (Linkwitz-Riley 4 low-pass at 200 Hz) at three seats. The I5
design-note acceptances: f_m within 1/12 octave of the mains' analytic -6 dB point (70 Hz for LR4); the range is
max(f_m sqrt 2, 40) .. min(120, f_s / sqrt 2) and never above 120 Hz; every candidate's score equals the public
optimiser's to the bit; the suggestion equals the brute-force scan's pick.
Multi-way: a Butterworth 2 woofer (40 Hz .. 6 kHz) and tweeter (from 1.2 kHz). The usable bands match the analytic
6 dB points of a Butterworth 2 edge (fc * 2.98^(1/4) on a low-pass, fc / 2.98^(1/4) on a high-pass) within 1/6 octave,
and the LR4 range is one octave inside both, with the suggestion in it.
"""
from math import log2, sqrt
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
TWELFTH = 1.0 / 12.0
BW2_6DB = (10 ** 0.6 - 1) ** 0.25   # Butterworth 2: |H|^2 = 1 / (1 + x^4) is -6 dB at x = 2.98^(1/4)


def require(ok, detail):
    if not ok:
        raise AssertionError("E38 crossover suggestion reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e38-xoversuggest-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"),
               str(ROOT / "ci/acoustic_reference_lab/e38_xoversuggest_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=1800)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def octaves(a, b):
    return abs(log2(a / b))


def main():
    lines = build_and_run()
    cases = [line.split() for line in lines if line.startswith("case ")]
    ways = [line.split() for line in lines if line.startswith("way ")]
    require(len(cases) == len(RATES) and len(ways) == len(RATES), "expected %d rows each, got %d and %d" % (len(RATES), len(cases), len(ways)))
    for row in cases:
        rate, status, reason = float(row[1]), int(row[2]), int(row[3])
        f_m, f_s, low, high = (float(v) for v in row[4:8])
        count = int(row[8])
        suggested, brute, diff, lowest, highest = (float(v) for v in row[9:14])
        print("%.0f Hz: f_m %.1f f_s %.1f range %.1f..%.1f, %d candidates, suggested %.1f (brute %.1f)" % (
            rate, f_m, f_s, low, high, count, suggested, brute))
        require(status == 0 and reason == 0, "%.0f: status %d reason %d" % (rate, status, reason))
        require(octaves(f_m, 70.0) <= TWELFTH + 1e-9, "%.0f: f_m %.2f Hz, want 70 Hz within 1/12 octave" % (rate, f_m))
        # The room's modes lift the sub's 30-80 Hz median, so f_s reads under the 200 Hz corner; it must still leave
        # a range above the mains.
        require(120.0 <= f_s <= 200.0 * 2 ** TWELFTH, "%.0f: f_s %.2f Hz" % (rate, f_s))
        require(abs(low - max(f_m * sqrt(2), 40.0)) < 1e-3 and abs(high - min(120.0, f_s / sqrt(2))) < 1e-3,
                "%.0f: range %.3f..%.3f" % (rate, low, high))
        require(count > 0 and lowest >= low - 1e-9 and highest <= 120.0 + 1e-9, "%.0f: candidates %.2f..%.2f" % (rate, lowest, highest))
        require(diff == 0.0, "%.0f: candidate scores differ from the public optimiser by %g dB" % (rate, diff))
        require(suggested == brute, "%.0f: suggested %.3f, brute force %.3f" % (rate, suggested, brute))
    woofer_edge = 6000.0 * BW2_6DB
    tweeter_edge = 1200.0 / BW2_6DB
    for row in ways:
        rate, status, reason = float(row[1]), int(row[2]), int(row[3])
        woofer_high, tweeter_low, low, high, suggested = (float(v) for v in row[4:9])
        print("%.0f Hz: woofer to %.0f (analytic %.0f), tweeter from %.0f (analytic %.0f), range %.0f..%.0f, suggested %.0f" % (
            rate, woofer_high, woofer_edge, tweeter_low, tweeter_edge, low, high, suggested))
        require(status == 0 and reason == 0, "%.0f: way status %d reason %d" % (rate, status, reason))
        require(octaves(woofer_high, woofer_edge) <= 1.0 / 6.0, "%.0f: woofer usable high %.0f" % (rate, woofer_high))
        require(octaves(tweeter_low, tweeter_edge) <= 1.0 / 6.0, "%.0f: tweeter usable low %.0f" % (rate, tweeter_low))
        require(low >= 2.0 * tweeter_low * (1 - 1e-6) and high <= woofer_high / 2.0 * (1 + 1e-6), "%.0f: LR4 margin" % rate)
        require(low - 1e-9 <= suggested <= high + 1e-9, "%.0f: suggested %.0f outside the range" % (rate, suggested))
    require({float(r[1]) for r in cases} == {float(r) for r in RATES}, "every rate")
    print("E38 crossover suggestion reference ok: %d rates" % len(cases))


if __name__ == "__main__":
    main()
