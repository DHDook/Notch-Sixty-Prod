#!/usr/bin/env python3
"""E38 S32: upward compressor, acoustic reference lab at the eight standard rates.

Builds the production core (C++20) with e38_upward_probe.cpp. Static curve: the settled gain of a 1 kHz square wave
(threshold -30 dBFS, ratio 2, knee 6 dB, max boost 10 dB, floor -60 dBFS) is within 0.1 dB of an independent model of
the upward law (Giannoulis, Massberg and Reiss 2012 mirrored; the lift is s (T - L) below the knee, capped at the
maximum boost, and pulled to 0 under the floor by the floor distance). With Mix 50 the output is the mean of dry and
processed. Step: after the level falls from -10 to -50 dBFS the lift rises along the first-order release curve
G (1 - exp(-t / 20 ms)), within 0.3 dB at every rate and Mix.
"""
from math import exp, log10
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
T, R, W, B, F, REL_MS = -30.0, 2.0, 6.0, 10.0, -60.0, 20.0


def require(ok, detail):
    if not ok:
        raise AssertionError("E38 upward compressor reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e38-upward-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"),
               str(ROOT / "ci/acoustic_reference_lab/e38_upward_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=1800)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def model_lift(level):
    s = 1.0 - 1.0 / R
    o = level - T
    if o <= -W / 2:
        u = -s * o
    elif o < W / 2:
        u = s * (o - W / 2) ** 2 / (2 * W)
    else:
        u = 0.0
    return max(0.0, min(B, u) - max(0.0, F - level))


def with_mix(gain_db, mix):
    wet = 10 ** (gain_db / 20.0)
    return 20 * log10(1.0 - mix / 100.0 + wet * mix / 100.0)


def main():
    rows = [line.split() for line in build_and_run()]
    stat = [r for r in rows if r[0] == "static"]
    step = [r for r in rows if r[0] == "step"]
    require(len(stat) == len(RATES) * 2 * 31 and len(step) == len(RATES) * 2 * 6, "unexpected row count")
    worst_static = worst_step = 0.0
    for r in stat:
        mix, level, gain = int(r[2]), int(r[3]), float(r[4])
        err = abs(gain - with_mix(model_lift(level), mix))
        worst_static = max(worst_static, err)
        require(err <= 0.1, "%s Hz mix %d level %d: gain %.3f, model %.3f" % (r[1], mix, level, gain, with_mix(model_lift(level), mix)))
    final = model_lift(-50.0)
    for r in step:
        mix, ms, gain = int(r[2]), int(r[3]), float(r[4])
        want = with_mix(final * (1.0 - exp(-ms / REL_MS)), mix)
        err = abs(gain - want)
        worst_step = max(worst_step, err)
        require(err <= 0.3, "%s Hz mix %d t %d ms: gain %.3f, model %.3f" % (r[1], mix, ms, gain, want))
    print("upward static curve within %.3f dB, release trajectory within %.3f dB at %d rates" % (worst_static, worst_step, len(RATES)))


if __name__ == "__main__":
    main()
