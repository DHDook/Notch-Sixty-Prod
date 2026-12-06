#!/usr/bin/env python3
"""E31 S3: lip-sync total reference lab at the eight standard rates.

Builds the production core (C++20) with e31_lipsync_probe.cpp. The probe plays an impulse through a stereo graph (a
linear-phase EQ, an AU rack fake on an EXTERNAL stage, a LANE_DELAY satellite alignment on lane 0 and protection with a
look-ahead) behind a fake transport with the production timing, and prints where each lane's peak reaches the speaker.

The oracle is this file, written from the design note (E31 design note 4) and the header's latency rules, not the core:
  - Capture side (tap path): the aggregate's input buffer B plus its input latency Lc, then the bridge's steady-state
    queue, which is one output buffer B (the gate opens at 2 B and the output takes B per callback).
  - Graph: program FIR 256 + L (linear-phase EQ, group delay L), EXTERNAL its declared latency, LANE_DELAY its frames on
    its own lane, protection round(look-ahead ms x rate / 1000) at 1x. The graph total is the lane maximum.
  - Output: one I/O buffer B.
  - To the speaker: the above plus the device latency of the earliest device, since the alignment delays the faster
    device's lane to land with the slower one.
Every lane's impulse must arrive at the oracle's "to the speaker" within one frame, and the core's graph latency must
equal the oracle's lane maximum.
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
        raise AssertionError("E31 lip-sync reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e31-lipsync-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"),
               str(ROOT / "ci/acoustic_reference_lab/e31_lipsync_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def oracle(rate, B, Lc, dev, eq_l, ext, align, lookahead_ms):
    protection = round(lookahead_ms * rate / 1000.0)
    lane = [256 + eq_l + ext + protection + align, 256 + eq_l + ext + protection]
    graph = max(lane)
    capture = B + Lc
    queue = B
    output = B
    added = capture + queue + graph + output
    to_speaker = added + min(dev)
    return graph, to_speaker


def main():
    lines = build_and_run()
    errors = [line for line in lines if line.startswith("ERROR")]
    require(not errors, "probe could not build: " + "; ".join(errors))
    seen = set()
    count = 0
    for line in lines:
        parts = line.split()
        if not parts or parts[0] != "CASE":
            continue
        rate = int(parts[1])
        B, Lc, d0, d1, eq_l, ext, align, la, a0, a1, graph = (int(x) for x in parts[2:13])
        want_graph, want = oracle(rate, B, Lc, (d0, d1), eq_l, ext, align, la)
        tag = "B %d, Lc %d, EQ %d, rack %d, align %d, look-ahead %d ms at %d Hz" % (B, Lc, eq_l, ext, align, la, rate)
        require(graph == want_graph, "%s: graph latency %d, the rules give %d" % (tag, graph, want_graph))
        for lane, arrival in enumerate((a0, a1)):
            require(abs(arrival - want) <= 1, "%s: lane %d arrives at %d, to the speaker is %d" % (tag, lane, arrival, want))
        seen.add(rate)
        count += 1
    require(seen == set(RATES), "missing rates: %s" % sorted(set(RATES) - seen))
    print("e31_lipsync_reference: %d cases, eight rates, ok" % count)


if __name__ == "__main__":
    main()
