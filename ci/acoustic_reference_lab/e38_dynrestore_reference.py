#!/usr/bin/env python3
"""E38 S13: dynamics restore (DYN_RESTORE), acoustic reference lab at the eight standard rates.

Builds the production core (C++20) with e38_dynrestore_probe.cpp: the slice's synthetic master (1 kHz and pink-noise
hits over a steady bed, through the core COMPRESSOR at 6:1 and PROTECTION at -1 dB) through one DYN_RESTORE stage at
default settings, Limiter absent, at Amount 0 (the all-pass reference r) and 25, 50 and 100%. The E38 design-note I7
acceptances, measured independently in double precision (ITU-R BS.1770-4 loudness, 4x true peak):
  - the peak-to-loudness ratio (true peak minus integrated loudness) rises with Amount (0 < 25 < 50 < 100%);
  - the onsets rise against the sustain by at least 2 dB at Amount 50% and 100%, never more than Range (the core
    harness's punch acceptance, repeated on this master);
  - no output sample above max(C, |r|), C = -1 dBFS, both as mastered and normalised to -0.009 dBFS, where the ceiling
    engages at every Amount and rate (the readback's ceiling peak above 0; E38 G50);
  - the readback's average lift within 0.5 dB of the measured loudness change over the last 3 s;
  - Soften (Attacks -100%) turns the onsets down by 2 dB or more and never past Range, never lifts (the readback's largest
    lift is 0), the readback's average lift is negative and within 0.5 dB of the measured loudness change; a Contrast-led
    setting (Contrast 100%, Attacks 10%) raises the loudness (by 2 dB or more) with no more than 0.5 dB rise of the onsets
    against the sustain (E38 G61);
  - the output in every 1/3-octave band wholly above 20 kHz (below fs / 2) no higher than the input + 0.5 dB.
"""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
AMOUNTS = (0, 25, 50, 100)
RANGE_DB = 6.0
ONSET_MIN_DB = 2.0
CEILING_SLACK = 1e-6
AVERAGE_LIMIT_DB = 0.5
HF_LIMIT_DB = 0.5
SOFTEN_MIN_DB = 2.0
CONTRAST_ONSET_MAX_DB = 0.5
CONTRAST_MIN_DB = 2.0


def require(ok, detail):
    if not ok:
        raise AssertionError("E38 dynamics restore reference failed: " + detail)


def core_sources():
    text = (ROOT / "core/sources.cmake").read_text()
    block = text[text.index("set(N60_CORE_SOURCES"):]
    block = block[:block.index(")")]
    return [n for n in re.findall(r"src/([A-Za-z0-9_/]+)\.cpp", block) if not n.startswith("anc/")]


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [ROOT / "core" / "src" / (name + ".cpp") for name in core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e38-dynrestore-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"), "-I" + str(ROOT / "core/tests"),
               str(ROOT / "ci/acoustic_reference_lab/e38_dynrestore_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=1800)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def main():
    lines = build_and_run()
    rows = [line.split() for line in lines if line.startswith("case ")]
    loud = [line.split() for line in lines if line.startswith("loud ")]
    require(len(rows) == len(RATES) * len(AMOUNTS), "expected %d case rows, got %d" % (len(RATES) * len(AMOUNTS), len(rows)))
    require(len(loud) == len(RATES) * 3, "expected %d loud rows, got %d" % (len(RATES) * 3, len(loud)))
    plr_prev = {}
    seen = set()
    for row in rows:
        rate, amount = float(row[1]), int(row[2])
        plr, tp, lufs, over, avg, change = (float(v) for v in row[3:9])
        hf, bands, top, onset = float(row[9]), int(row[10]), float(row[11]), float(row[12])
        seen.add((rate, amount))
        tag = "%.0f Hz %d%%" % (rate, amount)
        print("%s: PLR %.2f dB (TP %.2f dBTP, %.2f LUFS) ceiling margin %.4f avg lift %.2f vs loudness %.2f dB "
              "above 20 kHz %+.2f dB over %d bands (top octave %+.2f) onset rise %.2f dB" % (
                  tag, plr, tp, lufs, -over, avg, change, hf, bands, top, onset))
        require(over <= CEILING_SLACK, "%s: a sample %.6f above max(C, |r|)" % (tag, over))
        if amount > 0:
            require(plr > plr_prev[rate], "%s: PLR %.3f not above the previous Amount's %.3f" % (tag, plr, plr_prev[rate]))
        plr_prev[rate] = plr
        if amount == 0:
            continue
        require(abs(avg - change) <= AVERAGE_LIMIT_DB, "%s: average lift %.3f vs loudness change %.3f" % (tag, avg, change))
        if bands:
            require(hf <= HF_LIMIT_DB, "%s: above 20 kHz %+.3f dB over the input" % (tag, hf))
        require(onset <= RANGE_DB + 0.05, "%s: onset rise %.3f above Range" % (tag, onset))
        if amount >= 50:
            require(onset >= ONSET_MIN_DB, "%s: onset rise %.3f below %.1f dB" % (tag, onset, ONSET_MIN_DB))
    require(seen == {(float(r), a) for r in RATES for a in AMOUNTS}, "every rate and Amount")
    for row in loud:
        rate, amount, over, ceiling = float(row[1]), int(row[2]), float(row[3]), float(row[4])
        tag = "%.0f Hz %d%% at -0.009 dBFS" % (rate, amount)
        print("%s: ceiling margin %.6f, ceiling peak %.2f dB" % (tag, -over, ceiling))
        require(over <= CEILING_SLACK, "%s: a sample %.6f above max(C, |r|)" % (tag, over))
        require(ceiling > 0.0, "%s: the ceiling never engaged" % tag)
    modes = [line.split() for line in lines if line.startswith("mode ")]
    require(len(modes) == len(RATES) * 2, "expected %d mode rows, got %d" % (len(RATES) * 2, len(modes)))
    for row in modes:
        name, rate = row[1], float(row[2])
        over, avg, change, onset, plr, lift_max = (float(v) for v in row[3:9])
        tag = "%.0f Hz %s" % (rate, name)
        print("%s: ceiling margin %.4f avg lift %.2f vs loudness %.2f dB onset rise %.2f dB PLR %.2f lift max %.2f" % (
            tag, -over, avg, change, onset, plr, lift_max))
        require(over <= CEILING_SLACK, "%s: a sample %.6f above max(C, |r|)" % (tag, over))
        require(abs(avg - change) <= AVERAGE_LIMIT_DB, "%s: average lift %.3f vs loudness change %.3f" % (tag, avg, change))
        if name == "soften":
            require(onset <= -SOFTEN_MIN_DB and onset >= -(RANGE_DB + 0.05), "%s: onset change %.3f outside -%.1f..-Range" % (tag, onset, SOFTEN_MIN_DB))
            require(avg < 0.0 and lift_max <= 0.05, "%s: softening reported average %.3f, largest lift %.3f" % (tag, avg, lift_max))
        else:
            require(onset <= CONTRAST_ONSET_MAX_DB, "%s: onset rise %.3f above %.1f dB" % (tag, onset, CONTRAST_ONSET_MAX_DB))
            require(change >= CONTRAST_MIN_DB, "%s: loudness change %.3f below %.1f dB" % (tag, change, CONTRAST_MIN_DB))
    print("E38 dynamics restore reference ok: %d rates x %d Amounts" % (len(RATES), len(AMOUNTS)))


if __name__ == "__main__":
    main()
