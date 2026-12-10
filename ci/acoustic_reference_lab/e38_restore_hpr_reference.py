#!/usr/bin/env python3
"""E38 S18: HPR dynamics restore (DYN_RESTORE_HPR), acoustic reference lab at the eight standard rates.

Builds the production core (C++20) with e38_restore_hpr_probe.cpp and checks, at 44.1 to 384 kHz:
  - Attacks 0 and Contrast 0 is a bit-exact delay by the reported latency;
  - Attacks +100% lifts the onset-to-sustain ratio of noise-burst hits by at least 1 dB and at most Range (6 dB), +50% by
    less than +100%, and Attacks -100% lowers it by at least 1 dB and at most Range;
  - no output sample above max(C, |r|), C = -1 dBFS, including a hot master (0.97 peak) at the widest settings, where the
    ceiling engages (the readback's ceiling cut above 0);
  - Contrast 0 leaves a 9 dB level step unchanged (RMS within 0.05 dB), Contrast 100% raises the loudness of the louder
    passage by more than 0.5 dB and at most Range.
"""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
RANGE_DB = 6.0
CEILING_SLACK = 1e-6


def require(ok, detail):
    if not ok:
        raise AssertionError("E38 HPR dynamics restore reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e38-restore-hpr-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"),
               str(ROOT / "ci/acoustic_reference_lab/e38_restore_hpr_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=1800)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def main():
    lines = build_and_run()
    exact = [l.split() for l in lines if l.startswith("exact ")]
    onset = [l.split() for l in lines if l.startswith("onset ")]
    hot = [l.split() for l in lines if l.startswith("hot ")]
    contrast = [l.split() for l in lines if l.startswith("contrast ")]
    require(len(exact) == len(RATES) and len(onset) == 3 * len(RATES) and len(hot) == len(RATES) and len(contrast) == 2 * len(RATES),
            "row counts %d %d %d %d" % (len(exact), len(onset), len(hot), len(contrast)))
    for r in exact:
        require(int(r[2]) == 0, "%s Hz: Attacks 0 / Contrast 0 differs from the delayed input in %s samples" % (r[1], r[2]))
    rises = {}
    for r in onset:
        rate, a, rise, over = float(r[1]), float(r[2]), float(r[3]), float(r[4])
        rises[(rate, a)] = rise
        print("%.0f Hz Attacks %+.1f: onset change %+.2f dB, ceiling margin %.5f" % (rate, a, rise, -over))
        require(over <= CEILING_SLACK, "%.0f Hz: a sample %.6f above max(C, |r|)" % (rate, over))
        if a == 1.0:
            require(1.0 <= rise <= RANGE_DB + 0.05, "%.0f Hz: Attacks +1 onset change %.3f outside 1..Range" % (rate, rise))
        elif a == -1.0:
            require(-(RANGE_DB + 0.05) <= rise <= -1.0, "%.0f Hz: Attacks -1 onset change %.3f outside -Range..-1" % (rate, rise))
        else:
            require(0.0 < rise < rises[(rate, 1.0)], "%.0f Hz: Attacks +0.5 onset change %.3f" % (rate, rise))
    for r in hot:
        rate, over, cut = float(r[1]), float(r[2]), float(r[3])
        print("%.0f Hz hot master: ceiling margin %.6f, ceiling cut %.2f dB" % (rate, -over, cut))
        require(over <= CEILING_SLACK, "%.0f Hz hot: a sample %.6f above max(C, |r|)" % (rate, over))
        require(cut > 0.0, "%.0f Hz hot: the ceiling never engaged" % rate)
    for r in contrast:
        rate, c, change, gc = float(r[1]), float(r[2]), float(r[3]), float(r[4])
        print("%.0f Hz Contrast %.1f: loudness change %+.2f dB, gain %.2f dB" % (rate, c, change, gc))
        if c == 0.0:
            require(abs(change) <= 0.05, "%.0f Hz: Contrast 0 changed the level by %.3f dB" % (rate, change))
        else:
            require(0.5 < change <= RANGE_DB + 0.05, "%.0f Hz: Contrast 1 loudness change %.3f" % (rate, change))
    print("E38 HPR dynamics restore reference ok: %d rates" % len(RATES))


if __name__ == "__main__":
    main()
