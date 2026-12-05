#!/usr/bin/env python3
"""E38 S1: moving-microphone spatial average, acoustic reference lab at the eight standard rates.

Builds the production core (C++20) with e38_movingmic_probe.cpp. The excitation is the periodic band pink the
generator plays (type 6), the room is the multiroom reference room. A still microphone at one seat must read that
seat's |H|^2 cell power mean on the sweep grid within 0.1 dB (30 Hz to 0.9 x the band top); a microphone moved over four
seats (equal dwell, 50 ms crossfades, frames straddling the moves) must read the four seats' power mean within 0.5 dB at
1/6 octave. These are the E38 design-note acceptances. The driver also checks the period rule independently: the
smallest power of two of at least one second at the rate.
"""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
LIMITS = {"still": 0.1, "moving": 0.5}
FRAMES = {"still": 9, "moving": 12}


def require(ok, detail):
    if not ok:
        raise AssertionError("E38 moving-mic reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def period_for(rate):
    n = 1
    while n < rate:
        n *= 2
    return min(max(n, 1 << 15), 1 << 20)


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e38-movingmic-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"), "-I" + str(ROOT / "core/tests"),
               str(ROOT / "ci/acoustic_reference_lab/e38_movingmic_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def main():
    rows = [line.split() for line in build_and_run() if line.startswith("case ")]
    require(len(rows) == 2 * len(RATES), "expected %d rows, got %d" % (2 * len(RATES), len(rows)))
    seen = set()
    for row in rows:
        kind, rate, period, status, accepted, worst = row[1], float(row[2]), int(row[3]), int(row[4]), int(row[5]), float(row[6])
        seen.add((kind, rate))
        require(period == period_for(rate), "%s %.0f: period %d, want %d" % (kind, rate, period, period_for(rate)))
        require(status == 0, "%s %.0f: finish refused (%d)" % (kind, rate, status))
        require(accepted == FRAMES[kind], "%s %.0f: %d frames accepted, want %d" % (kind, rate, accepted, FRAMES[kind]))
        require(worst < LIMITS[kind], "%s %.0f: worst %.4f dB (limit %.2f)" % (kind, rate, worst, LIMITS[kind]))
    require(seen == {(k, float(r)) for k in LIMITS for r in RATES}, "every case at every rate")
    print("E38 moving-mic reference ok: %d cases" % len(rows))


if __name__ == "__main__":
    main()
