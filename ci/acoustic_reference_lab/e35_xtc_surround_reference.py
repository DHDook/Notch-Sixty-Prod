#!/usr/bin/env python3
"""E35 S3 part 5 (G6): surround from two speakers against an independent evaluation, at the eight standard rates.

Builds the production core (C++20) with e35_xtc_surround_probe.cpp, which renders a 7.1 programme read from a
ten-channel interleaved capture through a scrambled channel map with the capture-side virtual-speaker renderer
(n60/xtc_surround.h), in uneven call sizes, from closed-form 48-tap responses. The oracle evaluates the same closed
form itself (no core code) and checks:

- the reported latency is the BINAURAL stage's partition of 128 frames (the responses declare none) and the gain is 1
  without peak-safe;
- the render of a random programme equals the direct convolution sum over layout channels c of h[c][ear] * x[map[c]],
  delayed by 128 frames, within 1e-5 of full scale;
- surround from two speakers end to end: each rendered virtual speaker's ear signals b, sent through the constant-beta
  Kirkeby inverse C of the free-field plant H (speakers at +-30 degrees, 2 m; the S1 oracle's maths in
  e35_xtc_reference.py), arrive at the ears as H C b. The fidelity sum |b|^2 / sum |H C b - b|^2 over 25 frequencies
  from 300 Hz to 12 kHz is at least 12 dB and within 0.5 dB of the same figure for the ideal render. (The closed-form
  responses are defined in samples, so their spectra, and the fidelity, differ between rates by design.) The CROSSTALK
  stage's own match to C is the S2 lab (e35_xtc_stage_reference.py).
- the late tail (E35 S3, G18): a second renderer whose responses are 4 ms early plus a 20 ms late tail (one closed-form
  response, split there), fed a 16 kHz band-limited pulse on one channel. The ears equal the direct convolution of the
  pulse with the whole response, delayed by 128 frames, within -90 dB (error energy over signal energy; the tail runs
  through half-band decimation above 96 kHz, so the input is band-limited, as in core/tests/test_binaural_tail.cpp),
  and the early part alone is clearly worse than that (the tail is rendered, and aligned with the early part).
"""
import cmath
import math
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

LAB = Path(__file__).resolve().parent
sys.path.insert(0, str(LAB))
import e35_xtc_reference as s1  # noqa: E402

PART = 128
TAPS = 48
CAPTURE = 10
CHANNELS = 8


def require(ok, detail):
    if not ok:
        raise AssertionError("E35 surround from two speakers reference failed: " + detail)


def response(c, e, t):
    d = 2 + (3 * c + 5 * e) % 7
    if t < d:
        return 0.0
    a = 0.3 + 0.05 * ((c + 2 * e) % 5)
    return a * 0.8 ** (t - d) * math.cos(0.7 * t + 0.3 * c + 1.1 * e)


def source_for(c):
    return (3 * c) % CAPTURE


def full(c, e, t, fs):
    """G18: the whole response (early then late tail), as in the probe."""
    d = 4 + (c + 3 * e) % 5
    if t < d:
        return 0.0
    x = t / fs
    pi2 = 2.0 * math.pi
    shape = (math.cos(pi2 * 500.0 * x + c + e) + 0.6 * math.cos(pi2 * 3000.0 * x + 2.0 * c)
             + 0.3 * math.cos(pi2 * 9000.0 * x + e))
    return 0.3 * math.exp(-((t - d) / fs) / 0.006) * shape


def pulse(fs):
    """G18: Blackman-windowed sinc low-pass at 16 kHz, unity DC gain."""
    half = int(round(fs / 4000.0))
    n = 2 * half + 1
    wc = 2.0 * math.pi * 16000.0 / fs
    p = []
    for i in range(n):
        k = i - half
        sinc = wc / math.pi if k == 0 else math.sin(wc * k) / (math.pi * k)
        w = 0.42 - 0.5 * math.cos(2.0 * math.pi * i / (n - 1)) + 0.08 * math.cos(4.0 * math.pi * i / (n - 1))
        p.append(sinc * w)
    total = sum(p)
    return [v / total for v in p]


def conv(a, b):
    out = [0.0] * (len(a) + len(b) - 1)
    for i, av in enumerate(a):
        if av == 0.0:
            continue
        for j, bv in enumerate(b):
            out[i + j] += av * bv
    return out


def check_tail(b, fs):
    """G18: the late tail against the direct convolution with the whole response. Returns (err dB, early-only dB)."""
    c, early, tail, plen, frames, ears = b["tail"]
    p = pulse(fs)
    require(len(p) == plen, "%.0f Hz: pulse length %d, probe %d" % (fs, len(p), plen))
    worst = -1e9
    early_only = 1e9
    for e in range(2):
        h = [full(c, e, t, fs) for t in range(early + tail)]
        want = conv(p, h)
        want_early = conv(p, h[:early])
        got = ears[e][PART:]
        n = min(len(got), len(want))
        sig = sum(v * v for v in want[:n])
        err = sum((got[i] - want[i]) ** 2 for i in range(n))
        err_early = sum((want_early[i] - want[i]) ** 2 if i < len(want_early) else want[i] ** 2 for i in range(n))
        require(sig > 0.0, "%.0f Hz: silent tail case" % fs)
        worst = max(worst, 10.0 * math.log10(err / sig + 1e-30))
        early_only = min(early_only, 10.0 * math.log10(err_early / sig + 1e-30))
        require(all(abs(v) < 1e-6 for v in ears[e][:PART]), "%.0f Hz: output before the 128-frame latency" % fs)
    require(worst < -90.0, "%.0f Hz: late-tail render error %.1f dB (limit -90 dB)" % (fs, worst))
    require(early_only > -30.0, "%.0f Hz: the tail does not matter in this case (%.1f dB)" % (fs, early_only))
    return worst, early_only


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    sources = [s1.ROOT / "core" / "src" / (name + ".cpp") for name in s1.core_sources()]
    with tempfile.TemporaryDirectory(prefix="n60-e35-xtc-surround-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(s1.ROOT / "core/include"), "-I" + str(s1.ROOT / "core/src"),
               str(LAB / "e35_xtc_surround_probe.cpp")] + [str(s) for s in sources] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return run.stdout.splitlines()


def parse(lines):
    rates = []
    i = 0
    while i < len(lines):
        f = lines[i].split()
        require(f[0] == "RATE", "unexpected line " + lines[i][:40])
        block = dict(rate=float(f[1]), latency=int(f[2]), gain=float(f[3]), impulses={})
        i += 1
        f = lines[i].split()
        require(f[0] == "MIX", "expected MIX")
        frames = int(f[1])
        rows = [[float(x) for x in line.split()] for line in lines[i + 1:i + 1 + frames]]
        block["capture"] = [r[:CAPTURE] for r in rows]
        block["mix"] = [r[CAPTURE:] for r in rows]
        i += 1 + frames
        while i < len(lines) and lines[i].startswith("IMPULSE"):
            f = lines[i].split()
            c, frames = int(f[1]), int(f[2])
            rows = [[float(x) for x in line.split()] for line in lines[i + 1:i + 1 + frames]]
            block["impulses"][c] = ([r[0] for r in rows], [r[1] for r in rows])
            i += 1 + frames
        if i < len(lines) and lines[i].startswith("TAIL"):
            f = lines[i].split()
            c, early, tail, plen, frames = (int(v) for v in f[1:6])
            rows = [[float(x) for x in line.split()] for line in lines[i + 1:i + 1 + frames]]
            block["tail"] = (c, early, tail, plen, frames, ([r[0] for r in rows], [r[1] for r in rows]))
            i += 1 + frames
        rates.append(block)
    return rates


def fidelity(hs, cs, bs):
    want = err = 0.0
    for h, c, b in zip(hs, cs, bs):
        feeds = [c[s][0] * b[0] + c[s][1] * b[1] for s in range(2)]
        for e in range(2):
            ear = h[e][0] * feeds[0] + h[e][1] * feeds[1]
            want += abs(b[e]) ** 2
            err += abs(ear - b[e]) ** 2
    return 10.0 * math.log10(want / err)


def main():
    blocks = parse(build_and_run())
    require(len(blocks) == len(s1.RATES), "expected %d rates, got %d" % (len(s1.RATES), len(blocks)))
    h = [[[response(c, e, t) for t in range(TAPS)] for e in range(2)] for c in range(CHANNELS)]
    freqs = [300.0 * (40.0 ** (k / 24.0)) for k in range(25)]
    fids = []
    for b, fs in zip(blocks, s1.RATES):
        require(b["rate"] == fs, "rate order")
        require(b["latency"] == PART, "%.0f Hz: latency %d, expected %d" % (fs, b["latency"], PART))
        require(abs(b["gain"] - 1.0) < 1e-9, "%.0f Hz: gain %.6f without peak-safe" % (fs, b["gain"]))

        x = b["capture"]
        worst = 0.0
        for n, got in enumerate(b["mix"]):
            for e in range(2):
                acc = 0.0
                for c in range(CHANNELS):
                    src = source_for(c)
                    for t in range(TAPS):
                        k = n - PART - t
                        if k < 0:
                            break
                        acc += h[c][e][t] * x[k][src]
                worst = max(worst, abs(got[e] - acc))
        require(worst < 1e-5, "%.0f Hz: render differs from the direct convolution by %.3g" % (fs, worst))

        hs, cs, real, ideal_b = [], [], [], []
        for f in freqs:
            w = 2.0 * math.pi * f
            hp = s1.plant(w)
            hs.append(hp)
            cs.append(s1.ideal(hp, s1.BETA))
        per_channel = []
        for c, (left, right) in sorted(b["impulses"].items()):
            got, want = [], []
            for f in freqs:
                wn = 2.0 * math.pi * f / fs
                undelay = cmath.exp(1j * wn * PART)
                got.append((s1.dtft(left, wn) * undelay, s1.dtft(right, wn) * undelay))
                want.append((s1.dtft(h[c][0], wn), s1.dtft(h[c][1], wn)))
            f_real = fidelity(hs, cs, got)
            f_ideal = fidelity(hs, cs, want)
            require(abs(f_real - f_ideal) < 0.5, "%.0f Hz channel %d: fidelity %.2f dB, ideal render %.2f dB" %
                    (fs, c, f_real, f_ideal))
            require(f_real >= 12.0, "%.0f Hz channel %d: fidelity %.2f dB below 12 dB" % (fs, c, f_real))
            per_channel.append(f_real)
        fid = min(per_channel)
        fids.append(fid)
        require("tail" in b, "%.0f Hz: no late-tail case" % fs)
        tail_err, early_only = check_tail(b, fs)
        print("e35 xtc surround %6.0f Hz: latency %d, render error %.2g, virtual-speaker fidelity at the ears %.2f dB, "
              "late tail %.1f dB (early part alone %.1f dB)" % (fs, b["latency"], worst, fid, tail_err, early_only))
    print("e35 xtc surround reference ok")


if __name__ == "__main__":
    main()
