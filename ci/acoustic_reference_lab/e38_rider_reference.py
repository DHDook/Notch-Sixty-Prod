#!/usr/bin/env python3
"""E38 S47 (G180, G183): the Dynamic Gain Rider heard at the output, acoustic reference lab at the eight standard rates.

Builds the production core (C++20) with e38_rider_probe.cpp. The model is the rider's written law, stepped here at 2 kHz and
independent of the core and of the device rate: a 1 s one-pole follows the limiter's own reduction r; the rider moves with its
speed's time constant (3, 10 or 30 s) towards what holds r at the target, between 0 and the maximum; the limiter gives back
with its 100 ms release what the rider takes over. A tone 9 dB over the ceiling plays for 8 s, so the model gives what the rider
holds by then. Switched off, it has to let go as held * exp(-t / speed), heard on a quiet tone the limiter leaves alone. A
rider that never starts (G183) reads 0 dB at once; one dropped within the crossfade (G180) reads 0 dB after 20 ms. No sample of
the whole run may pass the -10 dBFS ceiling, with the rider switched every 90 ms at the end.

E38 S48 (G189): the limiter switched off instead, the rider's own switch left on, has to be heard as the same release. With the
limiter switched every 90 ms, no sample may pass the ceiling while it is in, nor the input while it is out.
"""
from math import exp, log10
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
SECONDS = (3.0, 10.0, 30.0)
NEED, TARGET, MAXIMUM, CEILING, LOUD = 9.0, 2.0, 6.0, -10.0, 8.0


def require(ok, detail):
    if not ok:
        raise AssertionError("E38 gain rider reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e38-rider-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"),
               str(ROOT / "ci/acoustic_reference_lab/e38_rider_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=1800)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def held(speed):
    """What the rider holds after LOUD seconds (dB)."""
    step = 1.0 / 2000.0
    follow = rider = 0.0
    limiter = 10.0 ** (-NEED / 20.0)
    for _ in range(int(LOUD / step)):
        follow += (1.0 - exp(-step)) * (-20.0 * log10(limiter) - follow)
        wanted = min(MAXIMUM, max(0.0, rider + follow - TARGET))
        rider += (1.0 - exp(-step / SECONDS[speed])) * (wanted - rider)
        limiter += (1.0 - exp(-step / 0.1)) * (10.0 ** ((rider - NEED) / 20.0) - limiter)
    return rider


def main():
    rows = [line.split() for line in build_and_run()]
    gains = [(int(r[1]), int(r[2]), int(r[3]), float(r[4])) for r in rows if r[0] in ("gain", "limoff")]
    require(sum(r[0] == "limoff" for r in rows) * 2 == len(gains), "limiter rows missing")
    peaks = [(int(r[1]), int(r[2]), float(r[3])) for r in rows if r[0] == "peak"]
    require(len(peaks) == len(RATES) * 3 and len(gains) == len(peaks) * 78, "unexpected row count")
    holds = [held(speed) for speed in range(3)]
    require(min(holds) > 0.5, "the model does not move")
    worst = 0.0
    for rate, speed, ms, gain in gains:
        want = -holds[speed] * exp(-(ms + 10) / 1000.0 / SECONDS[speed])
        worst = max(worst, abs(gain - want))
        require(abs(gain - want) <= 0.1, "%d Hz speed %d, %d ms after the switch: %.4f dB, model %.4f dB" % (rate, speed, ms, gain, want))
    for rate, speed, peak in peaks:
        require(CEILING - 0.5 < peak <= CEILING + 0.001, "%d Hz speed %d: peak %.5f dBFS" % (rate, speed, peak))
    for name, limit in (("limin", CEILING), ("limout", -1.0)):
        found = [(r[1], r[2], float(r[3])) for r in rows if r[0] == name]
        require(len(found) == len(peaks), "%s rows missing" % name)
        for rate, speed, peak in found:
            require(peak <= limit + 0.001, "%s Hz speed %s %s: peak %.5f dBFS" % (rate, speed, name, peak))
    print("gain rider holds %s dB after 8 s and lets go within %.3f dB of its own speed, %d rates"
          % (", ".join("%.2f" % h for h in holds), worst, len(RATES)))


if __name__ == "__main__":
    main()
