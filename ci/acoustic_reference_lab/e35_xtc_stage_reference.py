#!/usr/bin/env python3
"""E35 S2: the graph's CROSSTALK stage against an independent evaluation of the canceller formula, at the eight standard
rates.

Builds the production core (C++20) with e35_xtc_stage_probe.cpp, which designs the model-mode canceller for speakers at
+-30 degrees and 2 m (default beta 0.05) and prints the impulse responses of the graph stage (an impulse on each input)
at strength 1 and at strength 0.5. The oracle reuses the S1 oracle's first-principles maths (e35_xtc_reference.py: the
free-field plant and the constant-beta Kirkeby inverse C = (H^H H + beta I)^-1 H^H, no core code) and checks:

- the stage's responses (DTFT, latency 256 + m removed) against the ideal inverse at 25 frequencies from 300 Hz to 12 kHz,
  within 1 % at strength 1 and against 0.5 I + 0.5 C at strength 0.5 (the mix with the delayed input);
- nothing comes out in the stage's first partition of 256 frames (the filters' own pre-response around m follows it);
- the separation at the ears H C through the stage is at least 12 dB and within 0.3 dB of the ideal inverse's, and
  within 0.5 dB across the eight rates.
"""
import cmath
import math
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

LAB = Path(__file__).resolve().parent
sys.path.insert(0, str(LAB))
import e35_xtc_reference as s1  # noqa: E402

PART = 256


def require(ok, detail):
    if not ok:
        raise AssertionError("E35 crosstalk stage reference failed: " + detail)


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [s1.ROOT / "core" / "src" / (name + ".cpp") for name in s1.core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e35-xtc-stage-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(s1.ROOT / "core/include"), "-I" + str(s1.ROOT / "core/src"),
               str(LAB / "e35_xtc_stage_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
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
        rate, frames, m, strength = float(f[1]), int(f[2]), int(f[3]), float(f[4])
        rows = [tuple(float(x) for x in line.split()) for line in lines[i + 1:i + 1 + frames]]
        blocks.append(dict(rate=rate, m=m, strength=strength, ir=[[r[k] for r in rows] for k in range(4)]))
        i += 1 + frames
    return blocks


def main():
    blocks = parse(build_and_run())
    require(len(blocks) == 2 * len(s1.RATES), "expected %d blocks, got %d" % (2 * len(s1.RATES), len(blocks)))
    freqs = [300.0 * (40.0 ** (k / 24.0)) for k in range(25)]
    seps = []
    for k, fs in enumerate(s1.RATES):
        for b, strength in zip(blocks[2 * k:2 * k + 2], (1.0, 0.5)):
            require(b["rate"] == fs and b["strength"] == strength, "block order")
            latency = PART + b["m"]
            early = max(abs(v) for ir in b["ir"] for v in ir[:PART])
            require(early == 0.0, "%.0f Hz: output %.3g in the first partition of %d frames" % (fs, early, PART))
            hs, real, ideals = [], [], []
            worst = 0.0
            for f in freqs:
                w = 2.0 * math.pi * f
                h = s1.plant(w)
                ci = s1.ideal(h, s1.BETA)
                target = [[(1.0 - strength) * (1.0 if s == j else 0.0) + strength * ci[s][j] for j in range(2)]
                          for s in range(2)]
                undelay = cmath.exp(1j * w * latency / fs)
                cr = [[s1.dtft(b["ir"][s * 2 + j], w / fs) * undelay for j in range(2)] for s in range(2)]
                norm = math.sqrt(sum(abs(target[s][j]) ** 2 for s in range(2) for j in range(2)))
                err = math.sqrt(sum(abs(cr[s][j] - target[s][j]) ** 2 for s in range(2) for j in range(2))) / norm
                worst = max(worst, err)
                hs.append(h)
                real.append(cr)
                ideals.append(target)
            require(worst < 0.01, "%.0f Hz strength %.1f: the stage differs from the formula by %.3f%%" %
                    (fs, strength, 100.0 * worst))
            if strength == 1.0:
                s_real = s1.separation(hs, real)
                s_ideal = s1.separation(hs, ideals)
                require(abs(s_real - s_ideal) < 0.3, "%.0f Hz: separation %.2f dB, ideal %.2f dB" % (fs, s_real, s_ideal))
                require(s_real >= 12.0, "%.0f Hz: separation %.2f dB below 12 dB" % (fs, s_real))
                seps.append(s_real)
                print("e35 xtc stage %6.0f Hz: latency %5d, formula error %.4f%%, separation %.2f dB (ideal %.2f)" %
                      (fs, latency, 100.0 * worst, s_real, s_ideal))
            else:
                print("e35 xtc stage %6.0f Hz: strength 0.5 mix error %.4f%%" % (fs, 100.0 * worst))
    require(max(seps) - min(seps) < 0.5, "separation differs across rates by %.2f dB" % (max(seps) - min(seps)))
    print("e35 xtc stage reference ok")


if __name__ == "__main__":
    main()
