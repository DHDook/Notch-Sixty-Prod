#!/usr/bin/env python3
"""E35 S1: the crosstalk canceller designer against an independent evaluation of its written formula, at the eight
standard rates.

Builds the production core (C++20) with e35_xtc_probe.cpp, which designs the model-mode canceller for speakers at
+-30 degrees and 2 m (default beta 0.05, strength 1) and prints the four filters. The oracle recomputes, from first
principles and without the core's code:

- the free-field plant H[e][s] = (r_min / r_es) exp(-j w (r_es - r_min) / c) from the geometry (ears 0.175 m apart);
- the constant-beta Kirkeby inverse C = (H^H H + beta I)^-1 H^H at 25 frequencies from 300 Hz to 12 kHz, and checks the
  realised filters (DTFT of the printed taps, delay tap_count / 2 removed) against it;
- the separation at the ears H C (own over other ear, power sums) from the realised filters, against the separation of
  the ideal inverse, and that it is at least 12 dB;
- that beta is the options value and the headroom figure is at least sqrt 2 / (2 sqrt beta).
"""
import cmath
import math
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
C = 343.0
EAR = 0.175
BETA = 0.05


def require(ok, detail):
    if not ok:
        raise AssertionError("E35 crosstalk canceller reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e35-xtc-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"),
               str(ROOT / "ci/acoustic_reference_lab/e35_xtc_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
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
        rate, taps, latency = float(f[1]), int(f[2]), int(f[3])
        beta, scale, predicted, headroom = (float(x) for x in f[4:8])
        rows = [tuple(float(x) for x in line.split()) for line in lines[i + 1:i + 1 + taps]]
        blocks.append(dict(rate=rate, taps=taps, latency=latency, beta=beta, scale=scale, predicted=predicted,
                           headroom=headroom, filters=[[r[k] for r in rows] for k in range(4)]))
        i += 1 + taps
    return blocks


def plant(w):
    ang = math.radians(30.0)
    sx = (-2.0 * math.sin(ang), 2.0 * math.sin(ang))
    sy = (2.0 * math.cos(ang), 2.0 * math.cos(ang))
    ex = (-EAR / 2, EAR / 2)
    r = [[math.hypot(sx[s] - ex[e], sy[s]) for s in range(2)] for e in range(2)]
    rmin = min(min(row) for row in r)
    return [[(rmin / r[e][s]) * cmath.exp(-1j * w * (r[e][s] - rmin) / C) for s in range(2)] for e in range(2)]


def ideal(h, beta):
    a00 = abs(h[0][0]) ** 2 + abs(h[1][0]) ** 2 + beta
    a11 = abs(h[0][1]) ** 2 + abs(h[1][1]) ** 2 + beta
    a01 = h[0][0].conjugate() * h[0][1] + h[1][0].conjugate() * h[1][1]
    det = a00 * a11 - abs(a01) ** 2
    inv = [[a11 / det, -a01 / det], [-a01.conjugate() / det, a00 / det]]
    hh = [[h[e][s].conjugate() for e in range(2)] for s in range(2)]
    return [[inv[s][0] * hh[0][j] + inv[s][1] * hh[1][j] for j in range(2)] for s in range(2)]


def dtft(x, w_norm):
    z = cmath.exp(-1j * w_norm)
    acc = 0j
    for v in reversed(x):  # Horner: sum x[n] z^n
        acc = acc * z + v
    return acc


def separation(h, cs):
    own = other = 0.0
    for hk, ck in zip(h, cs):
        for j in range(2):
            own += abs(hk[j][0] * ck[0][j] + hk[j][1] * ck[1][j]) ** 2
            other += abs(hk[1 - j][0] * ck[0][j] + hk[1 - j][1] * ck[1][j]) ** 2
    return 10.0 * math.log10(own / other)


def main():
    blocks = parse(build_and_run())
    require(len(blocks) == len(RATES), "expected %d rates, got %d" % (len(RATES), len(blocks)))
    freqs = [300.0 * (40.0 ** (k / 24.0)) for k in range(25)]
    bound = 20.0 * math.log10(math.sqrt(2.0) / (2.0 * math.sqrt(BETA)))
    seps = []
    for b, fs in zip(blocks, RATES):
        require(b["rate"] == fs, "rate order")
        require(b["latency"] == b["taps"] // 2, "latency is not tap_count / 2")
        require(b["beta"] == BETA, "beta %.6g is not the default %.6g" % (b["beta"], BETA))
        require(abs(b["scale"] - 1.0) < 1e-9, "plant scale %.12g (symmetric model has unit ipsilateral level)" % b["scale"])
        require(b["headroom"] >= bound, "headroom %.3f below the bound %.3f" % (b["headroom"], bound))
        hs, real, ideals = [], [], []
        worst = 0.0
        for f in freqs:
            w = 2.0 * math.pi * f
            h = plant(w)
            ci = ideal(h, BETA)
            undelay = cmath.exp(1j * w * b["latency"] / fs)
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
        require(abs(s_real - s_ideal) < 0.3, "%.0f Hz: separation %.2f dB, ideal %.2f dB" % (fs, s_real, s_ideal))
        require(s_real >= 12.0, "%.0f Hz: separation %.2f dB below 12 dB" % (fs, s_real))
        seps.append(s_real)
        print("e35 xtc %6.0f Hz: taps %5d, formula error %.4f%%, separation %.2f dB (ideal %.2f), headroom %.2f dB" %
              (fs, b["taps"], 100.0 * worst, s_real, s_ideal, b["headroom"]))
    require(max(seps) - min(seps) < 0.5, "separation differs across rates by %.2f dB" % (max(seps) - min(seps)))
    print("e35 xtc reference ok")


if __name__ == "__main__":
    main()
