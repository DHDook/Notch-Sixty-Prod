#!/usr/bin/env python3
"""E38 S8: crossover phase modes in BASS_MGMT, acoustic reference lab at the eight standard rates.

Builds the production core (C++20) with e38_xoverphase_probe.cpp: stereo plus sub at an 80 Hz Linkwitz-Riley 24 dB/octave
split, impulse on L, main plus sub summed, in each phase mode (0 IIR, 1 linear, 2 Full, 2 Above f). The E38 design-note
I4 acceptances: the reported latency is 0 in mode 0 and 256 + L otherwise, and the sum's impulse peak lands on it; the
acoustic sum is flat within 0.1 dB from 20 Hz to 0.45 fs in every mode (a Linkwitz-Riley pair sums to an all-pass);
linear and Full remove the IIR's phase (the sum's group delay within 0.5 ms of the latency, where mode 0 is several ms
off); Above f keeps the main branch within N60_XOVER_PHASE_ABOVE_PHASE_LIMIT_RAD of the delayed IIR below f / sqrt(2).
"""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
MODES = ((0, 0), (1, 0), (2, 0), (2, 1))  # (mode, weighting): IIR, linear, compensated Full, compensated Above f
SUM_LIMIT_DB = 0.1
GD_LIMIT_MS = 0.5
MODE0_GD_MIN_MS = 2.0   # the IIR sum's own group delay error, which the modes remove
PEAK_LIMIT_MS = 0.02


def header_macro(name):
    text = (ROOT / "core/include/n60/xover.h").read_text()
    return float(re.search(r"#define %s ([0-9.]+)" % name, text).group(1))


def require(ok, detail):
    if not ok:
        raise AssertionError("E38 crossover phase reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e38-xoverphase-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"), "-I" + str(ROOT / "core/tests"),
               str(ROOT / "ci/acoustic_reference_lab/e38_xoverphase_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=1800)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def main():
    above_limit = header_macro("N60_XOVER_PHASE_ABOVE_PHASE_LIMIT_RAD")
    rows = [line.split() for line in build_and_run() if line.startswith("case ")]
    require(len(rows) == len(RATES) * len(MODES), "expected %d rows, got %d" % (len(RATES) * len(MODES), len(rows)))
    seen = set()
    for row in rows:
        rate, mode, weighting, latency, peak = float(row[1]), int(row[2]), int(row[3]), int(row[4]), int(row[5])
        dev, gd, above, mode0_gd = float(row[6]), float(row[7]), float(row[8]), float(row[9])
        seen.add((rate, mode, weighting))
        print("%.0f Hz mode %d/%d: latency %d (%.2f ms) peak %d sum %.4f dB gd err %.3f ms above %.4f rad (IIR gd %.3f ms)" % (
            rate, mode, weighting, latency, latency * 1000.0 / rate, peak, dev, gd, above, mode0_gd))
        tag = "%.0f mode %d/%d" % (rate, mode, weighting)
        require(dev <= SUM_LIMIT_DB, "%s: sum off flat by %.4f dB" % (tag, dev))
        require(abs(peak - latency) <= PEAK_LIMIT_MS * rate / 1000.0, "%s: sum peak at %d, latency %d" % (tag, peak, latency))
        if mode == 0:
            require(latency == 0, "%s: mode 0 latency %d" % (tag, latency))
            require(gd >= MODE0_GD_MIN_MS, "%s: IIR sum group delay error only %.3f ms" % (tag, gd))
            continue
        require(latency > 256, "%s: latency %d" % (tag, latency))
        if weighting == 0:
            require(gd <= GD_LIMIT_MS, "%s: sum group delay off the latency by %.3f ms" % (tag, gd))
        else:
            require(above <= above_limit, "%s: below f/sqrt2 off the IIR by %.4f rad" % (tag, above))
    require(seen == {(float(r), m, w) for r in RATES for (m, w) in MODES}, "every rate and mode")
    print("E38 crossover phase reference ok: %d rates x %d modes" % (len(RATES), len(MODES)))


if __name__ == "__main__":
    main()
