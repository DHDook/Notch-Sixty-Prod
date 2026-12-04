#!/usr/bin/env python3
"""E37 S4a: device-offset loopback measurement on the satellite path, acoustic reference lab at the eight standard rates.

Builds the production core (C++20) with e37_offset_loopback_probe.cpp. Each output device presents its stream with a
reported latency (what Core Audio says) plus a hidden converter latency (what it does not); the satellite path adds its
own reported latency. The app's residual is the loopback-measured offset minus the reported difference, so the written
model says it equals the hidden difference (hidden satellite minus hidden master), independent of the rates, the drift
and the start phases. The lab allows one master-rate sample, the S4a acceptance (design note "Offset measurement (S4)"),
and checks the estimate accepted every case with a spread within the 0.25-frame limit.
"""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)


def require(ok, detail):
    if not ok:
        raise AssertionError("E37 offset loopback reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e37-offset-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"), "-I" + str(ROOT / "core/tests"),
               str(ROOT / "ci/acoustic_reference_lab/e37_offset_loopback_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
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
        master, capture = float(row[1]), float(row[2])
        hidden, residual, spread, status = float(row[3]), float(row[4]), float(row[5]), int(row[6])
        seen.add((master, capture))
        require(status == 0, "master %.0f input %.0f: estimate refused (%d)" % (master, capture, status))
        require(spread <= 0.25, "master %.0f input %.0f: spread %.4f frames" % (master, capture, spread))
        error = (residual - hidden) * master
        require(abs(error) < 1.0, "master %.0f input %.0f: residual %.9f s against hidden %.9f s (%.3f samples)"
                % (master, capture, residual, hidden, error))
    require({m for m, _ in seen} | {c for _, c in seen} >= set(float(r) for r in RATES), "every rate covered")
    print("E37 offset loopback reference ok: %d cases" % len(rows))


if __name__ == "__main__":
    main()
