#!/usr/bin/env python3
"""E35 S3 part 4 (G5): the measured-mode crosstalk canceller against an independent evaluation of its written formula,
at the eight standard rates.

Builds the production core (C++20) with e35_xtc_measured_probe.cpp, which designs the measured-mode canceller from
four time-domain responses laid out as the app's in-ear measurement cuts them (one time base, 2 ms pre-roll, 50 ms,
capture level 0.01) and prints the filters. The oracle recomputes, from first principles and without the core's code:

- the free-field plant from the geometry, H[e][s] = (r_min / r_es) exp(-j w (r_es - r_min) / c), ears 0.175 m apart;
- the common delay left in the measured plant after the core's onset cut, D = pre-roll - onset frames, so the realised
  filters, with their modelling delay and D removed, must equal the constant-beta Kirkeby inverse
  C = (H^H H + beta I)^-1 H^H at 25 frequencies from 300 Hz to 12 kHz (the level calibration removes the capture level);
- the separation at the ears from the realised filters against that of the ideal inverse, and that it is at least 12 dB;
- that beta is the default constant, the level calibration is the inverse of the capture level, and the headroom figure
  is at least sqrt 2 / (2 sqrt beta).
"""
import cmath
import math
from pathlib import Path
import shutil
import subprocess
import tempfile

from e35_xtc_reference import BETA, RATES, core_sources, dtft, ideal, plant, require, separation

ROOT = Path(__file__).resolve().parents[2]
LEVEL = 0.01


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e35-xtcm-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"),
               str(ROOT / "ci/acoustic_reference_lab/e35_xtc_measured_probe.cpp")] + [str(s) for s in sources] + [
                   "-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def parse(lines):
    blocks = []
    i = 0
    while i < len(lines):
        f = lines[i].split()
        require(f[0] == "RATE", "unexpected line " + lines[i][:40])
        rate, taps, latency, onset = float(f[1]), int(f[2]), int(f[3]), int(f[4])
        preroll, beta, scale, predicted, headroom = (float(x) for x in f[5:10])
        rows = [tuple(float(x) for x in line.split()) for line in lines[i + 1:i + 1 + taps]]
        blocks.append(dict(rate=rate, taps=taps, latency=latency, onset=onset, preroll=preroll, beta=beta, scale=scale,
                           predicted=predicted, headroom=headroom, filters=[[r[k] for r in rows] for k in range(4)]))
        i += 1 + taps
    return blocks


def main():
    blocks = parse(build_and_run())
    require(len(blocks) == len(RATES), "expected %d rates, got %d" % (len(RATES), len(blocks)))
    freqs = [300.0 * (40.0 ** (k / 24.0)) for k in range(25)]
    bound = 20.0 * math.log10(math.sqrt(2.0) / (2.0 * math.sqrt(BETA)))
    seps = []
    for b, fs in zip(blocks, RATES):
        require(b["rate"] == fs, "rate order")
        require(b["latency"] == b["taps"] // 2, "latency is not tap_count / 2")
        require(b["beta"] == BETA, "beta %.6g is not the constant %.6g" % (b["beta"], BETA))
        require(abs(b["scale"] * LEVEL - 1.0) < 0.01, "level calibration %.6g is not 1 / %.2g" % (b["scale"], LEVEL))
        require(b["headroom"] >= bound, "headroom %.3f below the bound %.3f" % (b["headroom"], bound))
        require(0 < b["onset"] < b["preroll"], "onset %d outside the pre-roll %.0f" % (b["onset"], b["preroll"]))
        delay = b["preroll"] - b["onset"]
        hs, real, ideals = [], [], []
        worst = 0.0
        for f in freqs:
            w = 2.0 * math.pi * f
            h = plant(w)
            ci = ideal(h, BETA)
            undelay = cmath.exp(1j * w * (b["latency"] - delay) / fs)
            cr = [[dtft(b["filters"][s * 2 + j], w / fs) * undelay for j in range(2)] for s in range(2)]
            norm = math.sqrt(sum(abs(ci[s][j]) ** 2 for s in range(2) for j in range(2)))
            err = math.sqrt(sum(abs(cr[s][j] - ci[s][j]) ** 2 for s in range(2) for j in range(2))) / norm
            worst = max(worst, err)
            hs.append(h)
            real.append(cr)
            ideals.append(ci)
        require(worst < 0.01, "%.0f Hz: realised filters differ from the formula by %.3f%%" % (fs, 100.0 * worst))
        s_real = separation(hs, real)
        s_ideal = separation(hs, ideals)
        require(abs(s_real - s_ideal) < 0.5, "%.0f Hz: separation %.2f dB, ideal %.2f dB" % (fs, s_real, s_ideal))
        require(s_real >= 12.0, "%.0f Hz: separation %.2f dB below 12 dB" % (fs, s_real))
        seps.append(s_real)
        print("e35 xtc measured %6.0f Hz: taps %5d, onset %5d, formula error %.4f%%, separation %.2f dB (ideal %.2f), "
              "headroom %.2f dB" % (fs, b["taps"], b["onset"], 100.0 * worst, s_real, s_ideal, b["headroom"]))
    require(max(seps) - min(seps) < 0.5, "separation differs across rates by %.2f dB" % (max(seps) - min(seps)))
    print("e35 xtc measured reference ok")


if __name__ == "__main__":
    main()
