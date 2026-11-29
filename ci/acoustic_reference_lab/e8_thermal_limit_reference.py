#!/usr/bin/env python3
"""E8 S16 part 5 (G17): THERMAL_LIMIT acoustic reference lab at the eight standard rates.

Builds the production core (C++20) with e8_thermal_limit_probe.cpp. A steady sine 10 dB over the limit level (-20 dBFS RMS)
runs through one lane for 10 s. The oracle is the written model (n60/graph.h, "Thermal limit"): the gain is
min(1, level / rms) with rms the one-pole mean square of the input. For a sine of frequency f and time constant tau the
mean square is A^2/2 (1 - e cos(2 w t + phi)) with e = 1 / sqrt(1 + (2 w tau)^2), so

- the settled output RMS equals the level (the window average of the gain-squared input is the level squared, to the
  small ripple correlation), and
- the peak-to-peak gain ripple is 10 log10((1 + e) / (1 - e)) dB, the bound the stage may not exceed (the stage's own
  smoothing of the level may only reduce it).
"""
import math
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
LEVEL_DB = -20.0
SETTLE_TOLERANCE_DB = 0.3


def require(ok, detail):
    if not ok:
        raise AssertionError("E8 thermal limit reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e8-thermal-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"),
               str(ROOT / "ci/acoustic_reference_lab/e8_thermal_limit_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def model_ripple_db(hz, tau_ms):
    w = 2 * math.pi * hz
    e = 1.0 / math.sqrt(1.0 + (2 * w * tau_ms / 1000.0) ** 2)
    return 10 * math.log10((1 + e) / (1 - e))


def main():
    cases = {}
    for line in build_and_run():
        parts = line.split()
        if parts and parts[0] == "CASE":
            rate, hz, tau = int(parts[1]), int(parts[2]), int(parts[3])
            cases[(rate, hz, tau)] = (float(parts[4]), float(parts[5]))
    for rate in RATES:
        for hz in (20, 40, 1000):
            for tau in (100, 2000):
                require((rate, hz, tau) in cases, "missing case %d %d %d" % (rate, hz, tau))
                settled, ripple = cases[(rate, hz, tau)]
                tag = "%d Hz, %d Hz tone, tau %d ms" % (rate, hz, tau)
                require(abs(settled - LEVEL_DB) <= SETTLE_TOLERANCE_DB, "%s settles at %.3f dB, want %.1f" % (tag, settled, LEVEL_DB))
                bound = model_ripple_db(hz, tau)
                require(ripple <= bound + 0.05, "%s ripple %.4f dB exceeds the model bound %.4f dB" % (tag, ripple, bound))
    print("e8_thermal_limit_reference: %d cases, eight rates, ok" % len(cases))


if __name__ == "__main__":
    main()
