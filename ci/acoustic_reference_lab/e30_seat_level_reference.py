#!/usr/bin/env python3
"""E30 S4: seat level, acoustic reference lab at the eight standard rates.

Builds the production core (C++20) with e30_seat_level_probe.cpp and checks it against an independent model:
the Setup noise's loudness is the integral of the analogue-prototype K-weighting (ITU-R BS.1770-4) over a 1/f power
density between fourth-order edges; the stage's estimate is the true seat level of a -20 LUFS programme in a room that
adds 101.5 dB; the shelves follow the per-phon slopes the stage documents; and the Meters estimate is the output
loudness plus the room gain plus the device volume. Limits: 0.1 dB (0.15 dB for the noise, whose model ignores the
bilinear transform's bending of the K-weighting near 2 kHz at 44.1 kHz).
"""
from math import exp, log, log10, pi
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
ROOM, REFERENCE, MAX_BOOST, MAX_CUT = 101.5, 80.0, 12.0, 3.0


def require(ok, detail):
    if not ok:
        raise AssertionError("E30 seat level reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e30-seat-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"),
               str(ROOT / "ci/acoustic_reference_lab/e30_seat_level_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=1800)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def k_weighting_power(f):
    """|H|^2 of the analogue shelf and high-pass whose bilinear transform at 48 kHz is the standard's filter."""
    vh = 10 ** (3.999843853973347 / 20)
    vb = vh ** 0.4996667741545416
    s = 1j * f / 1681.974450955533
    shelf = (vh * s * s + vb / 0.7071752369554196 * s + 1) / (s * s + s / 0.7071752369554196 + 1)
    s = 1j * f / 38.13547087602444
    high_pass = s * s / (s * s + s / 0.5003270373238773 + 1)
    return abs(shelf * high_pass) ** 2


def noise_lufs(rate, low, high, level_db, channels):
    steps = 20000
    top = log(rate / 2)
    plain = weighted = 0.0
    for i in range(steps):
        f = exp((i + 0.5) * top / steps)
        density = 1 / ((1 + (10 / f) ** 4) * (1 + (low / f) ** 8) * (1 + (f / high) ** 8))  # f * 1/f
        plain += density
        weighted += density * k_weighting_power(f)
    return -0.691 + 10 * log10(channels * 10 ** (level_db / 10) * weighted / plain)


def shelves(phons):
    deficit = REFERENCE - phons
    if deficit >= 0:
        return min(MAX_BOOST, 0.25 * deficit), min(MAX_BOOST, 0.125 * deficit)
    return -min(MAX_CUT, 0.15 * -deficit), -min(MAX_CUT, 0.075 * -deficit)


def main():
    rows = [line.split() for line in build_and_run()]
    kinds = {k: [r for r in rows if r[0] == k] for k in ("noise", "seat", "read")}
    require(len(kinds["noise"]) == len(RATES) and len(kinds["seat"]) == len(kinds["read"]) == len(RATES) * 8, "unexpected row count")
    worst = {"noise": 0.0, "seat": 0.0, "read": 0.0}
    for r in kinds["noise"]:
        want = noise_lufs(int(r[1]), 500.0, 2000.0, -30.0, 2)
        err = max(abs(float(r[2]) - want), abs(float(r[3]) - want))
        worst["noise"] = max(worst["noise"], err)
        require(err <= 0.15, "%s Hz: meter %s, closed form %s, model %.3f" % (r[1], r[2], r[3], want))
    for r in kinds["seat"]:
        master, device = float(r[2]), float(r[3])
        truth = -20.0 + ROOM + device + master  # what a -20 LUFS programme gives at the seat now
        low, high = shelves(truth)
        err = max(abs(float(r[4]) - truth), abs(float(r[5]) - low), abs(float(r[6]) - high))
        worst["seat"] = max(worst["seat"], err)
        require(err <= 0.1, "%s Hz master %.0f device %.0f: %s, truth %.2f / %.2f / %.2f" % (r[1], master, device, r[4:7], truth, low, high))
    for r in kinds["read"]:
        truth = float(r[4]) + ROOM + float(r[3])
        err = abs(float(r[5]) - truth)
        worst["read"] = max(worst["read"], err)
        require(err <= 0.1, "%s Hz: estimate %s, truth %.3f" % (r[1], r[5], truth))
    print("seat level: noise loudness within %.3f dB, contour estimate within %.3f dB, Meters estimate within %.3f dB at %d rates"
          % (worst["noise"], worst["seat"], worst["read"], len(RATES)))


if __name__ == "__main__":
    main()
