#!/usr/bin/env python3
"""E39 S6a: group start offset estimate reference lab at the eight standard rates.

Builds the production clock core (C++20) with e39_group_offset_probe.cpp, which runs the production anchored n60_satellite
from two simulated device clocks (the satellite at +100 ppm and on the same clock), arms the stamp windows after lock,
and fits them with n60_clock_offset_estimate. The oracle is the written model in n60/clock.h: an anchored satellite
presents every graph frame exactly n60_satellite_latency_frames after the leader does, so with no reported device
latency the estimate equals that latency within one leader sample, and both windows hold at least the minimum stamps.
"""
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
MIN_STAMPS = 16
SOURCES = ("clock/estimator.cpp", "clock/resampler.cpp", "clock/satellite.cpp")


def require(ok, detail):
    if not ok:
        raise AssertionError("E39 group offset reference failed: " + detail)


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    with tempfile.TemporaryDirectory(prefix="n60-e39-offset-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"), "-I" + str(ROOT / "core/tests"),
               str(ROOT / "ci/acoustic_reference_lab/e39_group_offset_probe.cpp")]
        cmd += [str(ROOT / "core/src" / s) for s in SOURCES] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=1800)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return [line.split() for line in run.stdout.splitlines()]


def main():
    rows = build_and_run()
    require(len(rows) == 2 * len(RATES), "expected %d cases, got %d" % (2 * len(RATES), len(rows)))
    for row in rows:
        rate, mbuf, sbuf, ppm, status = float(row[0]), row[1], row[2], row[3], int(row[4])
        leader, member = int(row[5]), int(row[6])
        estimate, reported = float(row[7]), float(row[8])
        tag = "%.0f Hz %s/%s frames %s ppm" % (rate, mbuf, sbuf, ppm)
        require(status == 0, "%s: status %d" % (tag, status))
        require(leader >= MIN_STAMPS and member >= MIN_STAMPS, "%s: stamps %d and %d" % (tag, leader, member))
        require(abs(estimate - reported) <= 1.0 / rate,
                "%s: estimate %.6f s against reported %.6f s (%.2f samples)" % (tag, estimate, reported, (estimate - reported) * rate))
        print("%s: estimate %.6f s, reported %.6f s" % (tag, estimate, reported))
    print("E39 group offset reference passed at %d rates" % len(RATES))


if __name__ == "__main__":
    main()
