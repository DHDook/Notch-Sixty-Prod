#!/usr/bin/env python3
"""E31 S1: per-stage latency reference lab at the eight standard rates.

Builds the production core (C++20) with e31_stage_latency_probe.cpp. For each latency-bearing stage kind the probe prints
the frames n60_graph_describe_latency reports for the stage, the delay an impulse takes through the built graph (its peak,
or for the minimum-phase multiband crossover its onset), the described maximum and n60_graph_latency_frames.

The oracle is this file: each kind's delay is written here from the text of n60/graph.h, not from the core's code.
  - Program FIR (and the FIR family, linear-phase EQ): 256-frame partitions, so 256 plus the declared group delay.
  - Two-band room FIR: 4 * 18 * (D - 1) + 256 * D plus the declared group delay.
  - Denoiser: the FFT size, 1024, 2048 or 4096 for quality 0, 1, 2.
  - Compressor [14], expander [13] and multiband look-ahead: the look-ahead frames.
  - DELAY, LANE_DELAY and FRAC_DELAY (fraction 0): the frames.
  - BINAURAL: 128-frame partitions plus the responses' declared latency [9].
  - EXTERNAL: the declared capacity.
  - PROTECTION: the half-band delay (0 at 1x, 32 at 2x, 48 at 4x) plus ceil(look-ahead high samples / factor), where the
    look-ahead high samples are round(look-ahead ms x rate x factor / 1000).
Every case must report the oracle's frames, measure them through the graph, and have the described maximum equal the
graph latency.
"""
import math
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
KINDS = ("fir", "two_band", "denoiser", "compressor", "expander", "multiband", "delay", "lane_delay", "frac_delay",
         "binaural", "external", "protection", "lpeq")


def require(ok, detail):
    if not ok:
        raise AssertionError("E31 stage latency reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e31-latency-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"),
               str(ROOT / "ci/acoustic_reference_lab/e31_stage_latency_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def oracle(rate, name, a, b, c):
    if name in ("fir", "lpeq"):
        return 256 + a
    if name == "two_band":
        return 4 * 18 * (a - 1) + 256 * a + b
    if name == "denoiser":
        return 1024 << a
    if name in ("compressor", "expander", "multiband", "delay", "lane_delay", "frac_delay", "external"):
        return a
    if name == "binaural":
        return 128 + a
    if name == "protection":
        factor = c
        half_band = {1: 0, 2: 32, 4: 48}[factor]
        high = round(a / 1000.0 * rate * factor / 1000.0)
        return half_band + math.ceil(high / factor)
    raise AssertionError("unknown case " + name)


def main():
    lines = build_and_run()
    errors = [line for line in lines if line.startswith("ERROR")]
    require(not errors, "probe could not build: " + "; ".join(errors))
    seen = {}
    count = 0
    for line in lines:
        parts = line.split()
        if not parts or parts[0] != "CASE":
            continue
        rate, name = int(parts[1]), parts[2]
        a, b, c, reported, measured, described, graph = (int(x) for x in parts[3:10])
        want = oracle(rate, name, a, b, c)
        tag = "%s (%d, %d, %d) at %d Hz" % (name, a, b, c, rate)
        require(reported == want, "%s reports %d frames, the header rule gives %d" % (tag, reported, want))
        require(measured == want, "%s impulse arrives at %d, the header rule gives %d" % (tag, measured, want))
        require(described == graph, "%s described maximum %d differs from n60_graph_latency_frames %d" % (tag, described, graph))
        require(graph == want, "%s graph latency %d, the header rule gives %d" % (tag, graph, want))
        seen.setdefault(name, set()).add(rate)
        count += 1
    for name in KINDS:
        require(seen.get(name) == set(RATES), "%s missing at some rate" % name)
    print("e31_stage_latency_reference: %d cases, eight rates, ok" % count)


if __name__ == "__main__":
    main()
