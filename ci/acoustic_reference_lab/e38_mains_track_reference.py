#!/usr/bin/env python3
"""E38 S49 (G191), S50 (G195): Continuous Tracking of the Mains Notch heard at the output, acoustic reference lab at the eight standard rates.

Builds the production core (C++20) with e38_mains_track_probe.cpp. A hum drifts from 50.0 to 50.4 Hz (and 60.0 to 60.4) in 20 s.
The model is the analogue peaking cut of R. Bristow-Johnson's cookbook, independent of the core: a tone at h Hz leaves a cut of
centre f, quality Q and depth 40 log10(A) dB as (A + jx) / (1/A + jx) with x = Q (h/f - f/h). Checked: the level left agrees with
that model for the notch in use (so what the app shows is what is heard); once settled the hum is at least 27 dB down, where a
notch left at the mains frequency leaves less than 18 dB; no retune clicks; and a loud bass line around the hum moves the notch nowhere.
Nor does a loud steady tone that the detector's decimation to about 1 kHz folds onto the hum (1,050 Hz reads as 50 Hz without a filter
ahead of it): the detector gives it no confidence, and when the hum returns 0.1 Hz further on the notch follows it as before.
"""
from math import log10
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
Q, A = 60.0, 10.0 ** (-30.0 / 40.0)  # the narrowest notch the app offers; the depth as an amplitude, square root


def require(ok, detail):
    if not ok:
        raise AssertionError("E38 mains tracking reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e38-mains-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"),
               str(ROOT / "ci/acoustic_reference_lab/e38_mains_track_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=1800)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def model(hum, notch):
    """Level (dB) the cut at `notch` leaves of a tone at `hum`."""
    x = Q * (hum / notch - notch / hum)
    return 10.0 * log10((A * A + x * x) / (1.0 / (A * A) + x * x))


def main():
    rows = [line.split() for line in build_and_run()]
    hum = [(int(r[1]), int(r[2]), int(r[3])) + tuple(map(float, r[4:])) for r in rows if r[0] == "hum"]
    bass = [(int(r[1]), int(r[2])) + tuple(map(float, r[3:])) for r in rows if r[0] == "bass"]
    fold = [(int(r[1]), int(r[2])) + tuple(map(float, r[3:])) for r in rows if r[0] == "fold"]
    back = [(int(r[1]), int(r[2])) + tuple(map(float, r[3:])) for r in rows if r[0] == "back"]
    steps = [(int(r[1]), int(r[2]), float(r[3])) for r in rows if r[0] == "step"]
    require(len(steps) == len(RATES) * 2 and len(hum) == len(steps) * 30
            and len(bass) == len(steps) * 6 and len(fold) == len(steps) * 6 and len(back) == len(steps), "unexpected row count")
    worst = settled = -200.0
    final = {}
    for rate, mains, second, hz, notch, level in hum:
        where = "%d Hz, %d Hz mains, second %d" % (rate, mains, second)
        if second >= 2:
            # A retune crossfades within the first half of its second; the drift itself steps by 0.02 Hz a second.
            off = abs(10 ** (level / 20) - 10 ** (model(hz, notch) / 20))
            require(off < 0.01, "%s: %.2f dB left, model %.2f dB" % (where, level, model(hz, notch)))
            require(abs(hz - notch) <= 0.2, "%s: the notch is %.3f Hz behind" % (where, hz - notch))
            worst = max(worst, level)
        if second >= 26:
            require(level < -27.0, "%s: %.2f dB left" % (where, level))
            settled = max(settled, level)
        final[rate, mains] = notch
    for mains in (50, 60):
        require(model(mains + 0.4, mains) > -18.0, "the case would not show a notch that stays")
    for rate, mains, step in steps:
        require(step < 1.05, "%d Hz, %d Hz mains: a retune clicks (%.3f)" % (rate, mains, step))
    for rate, mains, hz, notch, level in bass:
        where = "%d Hz, %d Hz mains, bass note %.2f Hz" % (rate, mains, hz)
        require(notch == final[rate, mains], "%s: moved the notch to %.4f Hz" % (where, notch))
        require(abs(level - model(hz, notch)) < 0.1, "%s: %.3f dB, model %.3f dB" % (where, level, model(hz, notch)))
    for rate, mains, hz, notch, confidence in fold:
        where = "%d Hz, %d Hz mains, tone %.2f Hz" % (rate, mains, hz)
        require(notch == final[rate, mains], "%s: moved the notch to %.4f Hz" % (where, notch))
        require(confidence < 0.01, "%s: read as hum with confidence %.3f" % (where, confidence))
    for rate, mains, notch, level in back:
        where = "%d Hz, %d Hz mains, the hum again" % (rate, mains)
        require(abs(notch - mains - 0.5) < 0.05, "%s: notch at %.4f Hz" % (where, notch))
        require(abs(level - model(mains + 0.5, notch)) < 0.5 and level < -27.0, "%s: %.2f dB left" % (where, level))
    print("a hum drifting by 0.4 Hz stays %.1f dB down, %.1f dB once settled; a bass line and tones near 1 kHz leave the notch where it is, %d rates"
          % (-worst, -settled, len(RATES)))


if __name__ == "__main__":
    main()
