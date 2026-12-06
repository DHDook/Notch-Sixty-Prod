#!/usr/bin/env python3
"""E38 S4: timing-only room correction, acoustic reference lab at the eight standard rates.

Builds the production core (C++20) with e38_timingonly_probe.cpp. The room is the multiroom reference room with three
seats and two allpass sections (60 and 120 Hz) for a known excess phase. The channel is designed in
N60_CORRECT_MODE_EXCESS_PHASE_ONLY and synthesised at the Music 50 ms budget. The E38 design-note acceptances:
the design is accepted (status 0) and its declared latency is exactly round(0.05 fs); the magnitude is unchanged (the
core's all-pass deviation and the probe's independent DFT both within 0.25 dB from 20 Hz to min(20 kHz, 0.45 fs));
the main seat's RMS excess group delay from 30 to 500 Hz falls by at least 75 per cent; no seat gets worse by more than 1 ms.
"""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
SEATS = 3
ALLPASS_LIMIT_DB = 0.25
MAIN_SEAT_FACTOR = 0.25
SEAT_WORSE_LIMIT_MS = 1.0


def require(ok, detail):
    if not ok:
        raise AssertionError("E38 timing-only reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e38-timingonly-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"), "-I" + str(ROOT / "core/tests"),
               str(ROOT / "ci/acoustic_reference_lab/e38_timingonly_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=1800)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def main():
    rows = [line.split() for line in build_and_run() if line.startswith("case ")]
    require(len(rows) == len(RATES), "expected %d rows, got %d" % (len(RATES), len(rows)))
    seen = set()
    for row in rows:
        rate, status, declared = float(row[1]), int(row[2]), int(row[3])
        core_dev, probe_dev = float(row[4]), float(row[5])
        before = [float(v) for v in row[6:6 + SEATS]]
        after = [float(v) for v in row[6 + SEATS:6 + 2 * SEATS]]
        seen.add(rate)
        print("%.0f Hz: deviation core %.4f dB probe %.4f dB; excess gd ms before %s after %s" % (
            rate, core_dev, probe_dev, " ".join("%.3f" % v for v in before), " ".join("%.3f" % v for v in after)))
        require(status == 0, "%.0f: design refused (%d)" % (rate, status))
        require(declared == round(0.05 * rate), "%.0f: declared latency %d, want %d" % (rate, declared, round(0.05 * rate)))
        require(core_dev <= ALLPASS_LIMIT_DB, "%.0f: core all-pass deviation %.4f dB" % (rate, core_dev))
        require(probe_dev <= ALLPASS_LIMIT_DB, "%.0f: probe all-pass deviation %.4f dB" % (rate, probe_dev))
        require(abs(core_dev - probe_dev) < 0.05, "%.0f: core %.4f and probe %.4f dB disagree" % (rate, core_dev, probe_dev))
        require(before[0] > 1.0, "%.0f: test room main seat has %.3f ms excess group delay" % (rate, before[0]))
        require(after[0] <= MAIN_SEAT_FACTOR * before[0],
                "%.0f: main seat excess group delay %.3f -> %.3f ms" % (rate, before[0], after[0]))
        for k in range(SEATS):
            require(after[k] <= before[k] + SEAT_WORSE_LIMIT_MS,
                    "%.0f: seat %d excess group delay %.3f -> %.3f ms" % (rate, k, before[k], after[k]))
    require(seen == {float(r) for r in RATES}, "every rate")
    print("E38 timing-only reference ok: %d rates" % len(rows))


if __name__ == "__main__":
    main()
