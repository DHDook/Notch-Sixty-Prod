#!/usr/bin/env python3
"""E38 G165: volume 0, mute and full balance, acoustic reference lab at the eight standard rates.

Builds the production core (C++20) with e38_zero_volume_probe.cpp. The model is independent of the core: each side is the input
times a gain that moves in a straight line from the old value to the new one over 5 ms (round(0.005 fs) samples, at least 32 and
at most 4096), sample n after the edit sitting at (n + 1) of those steps, and then holds. The output must follow the model within
1e-6 of full scale; a side whose gain is 0 must be exactly 0 once settled (and from the first sample when the graph starts there);
a side that plays must reach 0.35 of the input's peak within 0.05 dB.
"""
from math import log10
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
GAINS = ((0.0, 0.0), (0.35, 0.35), (0.0, 0.0), (0.35, 0.35), (0.35, 0.0), (0.0, 0.35), (0.0, 0.0))
PEAK = 0.25


def require(ok, detail):
    if not ok:
        raise AssertionError("E38 zero-volume reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e38-zero-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"),
               str(ROOT / "ci/acoustic_reference_lab/e38_zero_volume_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=600)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def main():
    rows = [line.split() for line in build_and_run()]
    trace = [r for r in rows if r[0] == "row"]
    settled = [r for r in rows if r[0] == "settled"]
    require(len(settled) == len(RATES) * len(GAINS) and len(trace) == len(settled) * 82, "unexpected row count")
    worst = 0.0
    for r in trace:
        rate, step, n, dry = int(r[1]), int(r[2]), int(r[3]), float(r[6])
        ramp = min(max(int(0.005 * rate + 0.5), 32), 4096)
        part = min((n + 1) / ramp, 1.0)
        for side in (0, 1):
            new = GAINS[step][side]
            old = GAINS[step - 1][side] if step else new
            want, out = dry * (old + (new - old) * part), float(r[4 + side])
            worst = max(worst, abs(out - want))
            require(abs(out - want) <= 1e-6, "%d Hz step %d side %d sample %d: %.8f, model %.8f" % (rate, step, side, n, out, want))
            if step == 0:
                require(out == 0.0, "%d Hz: a start at volume 0 is not silent" % rate)
    for r in settled:
        for side in (0, 1):
            peak, gain = float(r[3 + side]), GAINS[int(r[2])][side]
            if gain == 0.0:
                require(peak == 0.0, "%s Hz step %s side %d: %.3g left at gain 0" % (r[1], r[2], side, peak))
            else:
                require(abs(20 * log10(peak / (gain * PEAK))) < 0.05, "%s Hz step %s side %d: peak %.5f" % (r[1], r[2], side, peak))
    print("volume 0, mute and full balance: exact silence, 5 ms ramps within %.2g of the model, %d rates" % (worst, len(RATES)))


if __name__ == "__main__":
    main()
