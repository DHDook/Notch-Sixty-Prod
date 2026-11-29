#!/usr/bin/env python3
"""E29 S9 (G8): room-model interpolation against an independent evaluation of its written formula, at the eight standard rates.

Builds the production core (C++20) with e29_roommodel_interp_probe.cpp. Three measured neighbours hold single impulses
(gains 1, 0.8, 1.25; whole-sample delays) on a 0.5 m grid; the query sits inside the triangle at barycentric weights
0.2, 0.4, 0.4. The oracle recomputes, from first principles and without the core's code:

- crossover f_c = c / (4 d) with d = 0.5 m;
- delay tau_q = |source - query| / c;
- above f_c, each available third-octave band holds the weighted power mean sum(w g^2): level, spread (largest minus
  smallest neighbour level) and confidence 1 - spread / 8 dB;
- below f_c, the complex response exp(-j w tau_q) sum(w g exp(+j w tau_i) exp(-j w d_i / rate)) at 40, 80 and 120 Hz;
- a query 4 m away is refused as outside the trust radius at every rate.
"""
import cmath
import math
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
C = 343.0
SOURCE = (0.0, 3.0, 1.2)
POS = ((1.0, 1.0, 1.2), (1.5, 1.0, 1.2), (1.0, 1.5, 1.2))
QUERY = (1.2, 1.2, 1.2)
WEIGHTS = (0.2, 0.4, 0.4)
SPREAD_LIMIT = 8.0


def require(ok, detail):
    if not ok:
        raise AssertionError("E29 room model interpolation reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e29-interp-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"),
               str(ROOT / "ci/acoustic_reference_lab/e29_roommodel_interp_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def dist(a, b):
    return math.sqrt(sum((x - y) ** 2 for x, y in zip(a, b)))


def band_centre(k):
    return 1000.0 * 2 ** ((k - 15) / 3.0)


def parse(lines):
    """One block per rate: NB lines come first, then CASE, BAND, BIN and FAR."""
    blocks = []
    current = None
    for line in lines:
        f = line.split()
        if f[0] == "NB":
            if current is None or current["case"] is not None:
                current = {"nb": [], "case": None, "bands": [], "bins": [], "far": None}
                blocks.append(current)
            current["nb"].append((float(f[2]), int(f[3])))
        elif f[0] == "CASE":
            current["case"] = f[1:]
        elif f[0] == "BAND":
            current["bands"].append(f[1:])
        elif f[0] == "BIN":
            current["bins"].append((float(f[1]), float(f[2]), float(f[3])))
        elif f[0] == "FAR":
            current["far"] = (int(f[1]), int(f[2]))
    return blocks


def main():
    blocks = parse(build_and_run())
    require(len(blocks) == len(RATES), "expected %d cases, got %d" % (len(RATES), len(blocks)))
    fc = C / (4 * 0.5)
    tau_q = dist(SOURCE, QUERY) / C
    for rate, blk in zip(RATES, blocks):
        require(blk["case"] is not None and int(float(blk["case"][0])) == rate, "%d Hz case missing" % rate)
        status, reason, complex_valid, cross, spacing, tau = blk["case"][1:]
        require(int(status) == 0 and int(reason) == 0, "%d Hz status %s reason %s" % (rate, status, reason))
        require(int(complex_valid) == 1, "%d Hz complex blend not valid" % rate)
        require(abs(float(cross) - fc) < 0.01, "%d Hz crossover %s vs %.3f" % (rate, cross, fc))
        require(abs(float(spacing) - 0.5) < 1e-6, "%d Hz spacing %s" % (rate, spacing))
        require(abs(float(tau) - tau_q) < 1e-8, "%d Hz tau_q %s vs %.9f" % (rate, tau, tau_q))
        gains = [g for g, _ in blk["nb"]]
        delays = [d for _, d in blk["nb"]]
        level = 10 * math.log10(sum(w * g * g for w, g in zip(WEIGHTS, gains)))
        spread = 20 * math.log10(max(gains) / min(gains))
        conf = max(0.0, 1 - spread / SPREAD_LIMIT)
        ceiling = min(0.5 * rate, 20000.0)
        checked = 0
        for k, centre, lvl, spr, cf, st in blk["bands"]:
            k = int(k)
            c = band_centre(k)
            if c * 2 ** (1 / 6) > ceiling:
                require(int(st) == 2, "%d Hz band %d should be unavailable" % (rate, k))
                continue
            if c < fc * 1.5:
                continue
            require(int(st) == 0, "%d Hz band %d status %s" % (rate, k, st))
            require(abs(float(lvl) - level) < 0.02, "%d Hz band %.0f Hz level %s vs %.4f" % (rate, c, lvl, level))
            require(abs(float(spr) - spread) < 0.02, "%d Hz band %.0f Hz spread %s vs %.4f" % (rate, c, spr, spread))
            require(abs(float(cf) - conf) < 0.003, "%d Hz band %.0f Hz confidence %s vs %.4f" % (rate, c, cf, conf))
            checked += 1
        require(checked >= 8, "%d Hz only %d bands checked" % (rate, checked))
        for f_hz, re_v, im_v in blk["bins"]:
            w = 2 * math.pi * f_hz
            acc = sum(wt * g * cmath.exp(1j * w * dist(SOURCE, p) / C) * cmath.exp(-1j * w * d / rate)
                      for wt, g, p, d in zip(WEIGHTS, gains, POS, delays))
            want = cmath.exp(-1j * w * tau_q) * acc
            require(abs(complex(re_v, im_v) - want) < 2e-4,
                    "%d Hz low band at %.2f Hz: %s vs %s" % (rate, f_hz, complex(re_v, im_v), want))
        require(blk["far"] == (1, 1), "%d Hz far query %s" % (rate, blk["far"]))
        print("E29 interpolation %6d Hz: level %.3f dB, spread %.2f dB, confidence %.3f, %d bands, 3 low bins, far refused" % (
            rate, level, spread, conf, checked))
    print("E29 room model interpolation reference: PASS at %d rates" % len(RATES))


if __name__ == "__main__":
    try:
        main()
    except AssertionError as error:
        print(error, file=sys.stderr)
        sys.exit(1)
