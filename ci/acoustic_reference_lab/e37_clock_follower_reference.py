#!/usr/bin/env python3
"""E37 S6 (G6): clock-follower and DLL acoustic reference lab at the eight standard rates.

Builds the production clock core (C++20) with e37_clock_follower_probe.cpp, which drives a lone n60_clock_dll and the
production n60_satellite (DLLs, follower, resampler) from two simulated device clocks. The oracle is the written model in
n60/clock.h and the follower defaults it documents:

- DLL: a second-order loop of 0.1 Hz bandwidth (n60_clock_dll_create with 0) measures a clock at ppm exactly, and after a
  step of the clock it covers 90 % of the step within one loop period (1 / bandwidth = 10 s) but not instantly (it is a
  filter, so at least 0.05 periods). The response does not depend on the sample rate (spread under 0.1 s).
- Lock: the follower mutes until the measured ratio stays inside lockSpreadPpm (3) for lockWindowSeconds (3), so the
  first LOCKED callback comes no sooner than 3 s after start and, for clean clocks, within 3 + 2 s. The measured ratio is
  the master's rate over the satellite's, minus one: for a satellite at p ppm that is -p / (1 + p 1e-6) ppm (within
  0.05 ppm). No loss of lock and no ring overrun or underrun.
- Step: a satellite clock step of S ppm after lock is tracked without losing lock and without an xrun; the measured ratio
  settles within 1 ppm of the new model value inside 5 s, overshoots by no more than 10 % of the step, and the applied
  ratio never changes faster than slewPpmPerSecond (20 ppm/s, the documented limit).
- Bypass: two identical clocks engage the bit-exact bypass no sooner than lockWindowSeconds + bypassSettleSeconds (60 s)
  after start and within 5 s after that.
"""
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
RATES = (44100, 48000, 88200, 96000, 176400, 192000, 352800, 384000)
BANDWIDTH_HZ = 0.1
LOCK_WINDOW_S = 3.0
BYPASS_SETTLE_S = 60.0
SLEW_PPM_PER_S = 20.0
SOURCES = ("clock/estimator.cpp", "clock/resampler.cpp", "clock/satellite.cpp")


def require(ok, detail):
    if not ok:
        raise AssertionError("E37 clock follower reference failed: " + detail)


def build_and_run():
    cxx = shutil.which("clang++")
    require(cxx is not None, "clang++ not installed")
    with tempfile.TemporaryDirectory(prefix="n60-e37-follower-") as work:
        binary = Path(work) / "probe"
        cmd = [cxx, "-std=c++20", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fno-rtti",
               "-I" + str(ROOT / "core/include"), "-I" + str(ROOT / "core/src"), "-I" + str(ROOT / "core/tests"),
               str(ROOT / "ci/acoustic_reference_lab/e37_clock_follower_probe.cpp")]
        cmd += [str(ROOT / "core/src" / s) for s in SOURCES] + ["-o", str(binary)]
        run = subprocess.run(cmd, capture_output=True, text=True, timeout=900)
        require(run.returncode == 0, "build:\n" + run.stderr[-2000:])
        run = subprocess.run([str(binary)], capture_output=True, text=True, timeout=1800)
        require(run.returncode == 0, "probe exit %d" % run.returncode)
        return [line.split() for line in run.stdout.splitlines()]


def ratio_model(p):
    return -p / (1.0 + p * 1e-6)


def main():
    rows = build_and_run()
    kinds = {}
    for row in rows:
        kinds.setdefault(row[0], []).append(row)
    require(len(kinds.get("dll", [])) == 2 * len(RATES), "dll rows %d" % len(kinds.get("dll", [])))
    require(len(kinds.get("lock", [])) == 5 * len(RATES), "lock rows %d" % len(kinds.get("lock", [])))
    require(len(kinds.get("step", [])) == 2 * len(RATES), "step rows %d" % len(kinds.get("step", [])))
    require(len(kinds.get("bypass", [])) == len(RATES), "bypass rows %d" % len(kinds.get("bypass", [])))
    require({float(r[1]) for r in rows} == set(float(r) for r in RATES), "not every standard rate ran")

    period = 1.0 / BANDWIDTH_HZ
    settle_by_case = {}
    for _, rate, ppm, step, settled, final in kinds["dll"]:
        rate, ppm, step, settled, final = float(rate), float(ppm), float(step), float(settled), float(final)
        require(abs(final - (ppm + step)) < 0.01, "dll %.0f Hz %.0f ppm: final %.4f, model %.4f" % (rate, ppm, final, ppm + step))
        require(0.05 * period <= settled <= period, "dll %.0f Hz: 90 %% of the step after %.3f s (model 0.5 to 10 s)" % (rate, settled))
        settle_by_case.setdefault(ppm, []).append(settled)
    for ppm, times in settle_by_case.items():
        require(max(times) - min(times) < 0.1, "dll step response depends on the rate at %.0f ppm: %s" % (ppm, times))

    for _, rate, ppm, at, measured, losses, xruns in kinds["lock"]:
        rate, ppm, at, measured = float(rate), float(ppm), float(at), float(measured)
        require(LOCK_WINDOW_S <= at <= LOCK_WINDOW_S + 2.0, "lock %.0f Hz %.1f ppm: locked at %.3f s" % (rate, ppm, at))
        require(abs(measured - ratio_model(ppm)) < 0.05,
                "lock %.0f Hz %.1f ppm: measured %.4f, model %.4f" % (rate, ppm, measured, ratio_model(ppm)))
        require(losses == "0" and xruns == "0", "lock %.0f Hz %.1f ppm: %s losses, %s xruns" % (rate, ppm, losses, xruns))

    for _, rate, ppm, step, settle, overshoot, final, losses, xruns, slew in kinds["step"]:
        rate, ppm, step = float(rate), float(ppm), float(step)
        settle, overshoot, final, slew = float(settle), float(overshoot), float(final), float(slew)
        want = ratio_model(ppm + step)
        require(abs(final - want) < 0.05, "step %.0f Hz %+.0f ppm: final %.4f, model %.4f" % (rate, step, final, want))
        require(settle <= 5.0, "step %.0f Hz %+.0f ppm: settled within 1 ppm after %.3f s" % (rate, step, settle))
        require(overshoot <= 0.1 * abs(step), "step %.0f Hz %+.0f ppm: overshoot %.3f ppm" % (rate, step, overshoot))
        require(slew <= SLEW_PPM_PER_S * (1.0 + 1e-6), "step %.0f Hz %+.0f ppm: applied ratio slewed %.4f ppm/s" % (rate, step, slew))
        require(losses == "0" and xruns == "0", "step %.0f Hz %+.0f ppm: %s losses, %s xruns" % (rate, step, losses, xruns))

    for _, rate, at, state in kinds["bypass"]:
        rate, at = float(rate), float(at)
        earliest = LOCK_WINDOW_S + BYPASS_SETTLE_S
        require(state == "3", "bypass %.0f Hz: state %s" % (rate, state))
        require(earliest <= at <= earliest + 5.0, "bypass %.0f Hz: engaged at %.3f s" % (rate, at))

    print("E37 clock follower reference ok: %d rows" % len(rows))


if __name__ == "__main__":
    main()
