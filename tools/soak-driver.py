#!/usr/bin/env python3
"""
Reproducible real-device continuous playback soak & periodic acoustic alignment verifier
for AirSync (macOS 27.2+ Mac Built-in Speakers + HomePod).

Runs a SINGLE uninterrupted `airsync` instance for `--duration-sec` seconds while:
  - Recording structured JSONL telemetry every `--status-interval` seconds.
  - Firing periodic non-destructive `+80 ms` probe-offset acoustic checks (via SIGUSR1/SIGUSR2
    raised-cosine crossfade, ZERO engine restart, ZERO ring/ASRC perturbation).
  - Ensuring continuous low-volume audio signal if background music pauses for >25s.
  - Saving a comprehensive JSON summary report and restoring initial volume cleanly on exit.
"""

import argparse
import json
import math
import os
import signal
import statistics
import struct
import subprocess
import sys
import tempfile
import time
import wave
from datetime import datetime, timezone


def percentile(values, p):
    if not values:
        return None
    s = sorted(values)
    idx = p * (len(s) - 1)
    lo = int(math.floor(idx))
    hi = int(math.ceil(idx))
    if lo == hi:
        return s[lo]
    return s[lo] + (s[hi] - s[lo]) * (idx - lo)


def get_volume_settings():
    out = subprocess.check_output(["osascript", "-e", "get volume settings"], text=True).strip()
    vol = int(subprocess.check_output(["osascript", "-e", "output volume of (get volume settings)"], text=True).strip())
    muted = subprocess.check_output(["osascript", "-e", "output muted of (get volume settings)"], text=True).strip()
    return vol, muted, out


def restore_volume_settings(vol, muted):
    try:
        if muted == "false":
            subprocess.run(["osascript", "-e", "set volume output muted false"], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            time.sleep(0.15)
            subprocess.run(["osascript", "-e", f"set volume output volume {vol}"], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        else:
            subprocess.run(["osascript", "-e", f"set volume output volume {vol}"], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            time.sleep(0.15)
            subprocess.run(["osascript", "-e", "set volume output muted true"], check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except Exception:
        pass


def generate_ambient_wav(path, duration_sec=30.0, sr=48000, amp=0.06):
    """Generates a gentle low-volume ambient triad pad WAV as fallback if music pauses."""
    n = int(duration_sec * sr)
    freqs = [220.0, 277.18, 329.63]  # A major soft triad
    with wave.open(path, "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(2)
        wf.setframerate(sr)
        chunk = 4800
        for start in range(0, n, chunk):
            end = min(n, start + chunk)
            buf = bytearray()
            for i in range(start, end):
                t = i / sr
                env = 1.0
                if i < sr * 0.5:
                    env = i / (sr * 0.5)
                elif i > n - sr * 0.5:
                    env = (n - i) / (sr * 0.5)
                v = sum(math.sin(2.0 * math.pi * f * t) for f in freqs) / len(freqs)
                s = max(-1.0, min(1.0, v * amp * env))
                iv = int(round(s * 32767.0))
                buf += struct.pack("<hh", iv, iv)
            wf.writeframes(buf)


def read_last_jsonl_tick(path):
    try:
        if not os.path.exists(path) or os.path.getsize(path) == 0:
            return None
        with open(path, "rb") as f:
            f.seek(max(0, os.path.getsize(path) - 4096))
            lines = f.read().decode("utf-8", errors="ignore").strip().splitlines()
            if lines:
                return json.loads(lines[-1])
    except Exception:
        return None
    return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["p1-single", "p1-ring", "p2"], default="p1-ring")
    ap.add_argument("--duration-sec", type=float, default=180.0)
    ap.add_argument("--probe-interval-sec", type=float, default=170.0)
    ap.add_argument("--probe-reps", type=int, default=5)
    ap.add_argument("--status-interval", type=float, default=5.0)
    ap.add_argument("--calibrate", action="store_true")
    ap.add_argument("--trim-ms", type=float, default=0.0)
    ap.add_argument("--out-json", required=True)
    ap.add_argument("--telemetry-jsonl", required=True)
    ap.add_argument("--airsync-log", default=None)
    args = ap.parse_args()

    init_vol, init_muted, init_vol_raw = get_volume_settings()
    print(f"[soak] Starting mode={args.mode} duration={args.duration_sec:.0f}s probe_interval={args.probe_interval_sec:.0f}s init_vol={init_vol_raw}", flush=True)

    log_path = args.airsync_log or (args.telemetry_jsonl + ".stdout.log")
    if os.path.exists(args.telemetry_jsonl):
        os.remove(args.telemetry_jsonl)

    ambient_wav = tempfile.mktemp(prefix="airsync-soak-ambient-", suffix=".wav")
    generate_ambient_wav(ambient_wav, duration_sec=30.0)
    ambient_proc = None

    cmd = [
        ".build/release/airsync",
        "--mode", args.mode,
        "--delay-ms", "auto",
        "--trim-ms", f"{args.trim_ms}",
        "--status-interval", f"{args.status_interval}",
        "--telemetry-jsonl", args.telemetry_jsonl,
    ]
    if args.calibrate:
        cmd.append("--calibrate")

    log_f = open(log_path, "w")
    as_proc = subprocess.Popen(cmd, stdout=log_f, stderr=subprocess.STDOUT)
    checkpoints = []
    start_iso = datetime.now(timezone.utc).isoformat()
    wall_start = None
    silent_since = None

    def stop_ambient():
        nonlocal ambient_proc
        if ambient_proc is not None and ambient_proc.poll() is None:
            ambient_proc.terminate()
            try:
                ambient_proc.wait(timeout=3)
            except Exception:
                ambient_proc.kill()
        ambient_proc = None

    try:
        # Wait for startup (+ optional calibration) to produce first active telemetry tick
        ready_deadline = time.monotonic() + (35.0 if args.calibrate else 15.0)
        while time.monotonic() < ready_deadline:
            if as_proc.poll() is not None:
                raise RuntimeError(f"airsync exited prematurely with code {as_proc.returncode}")
            tick = read_last_jsonl_tick(args.telemetry_jsonl)
            if tick and tick.get("telemetry", {}).get("state") == "active":
                break
            time.sleep(0.5)

        wall_start = time.monotonic()
        end_time = wall_start + args.duration_sec

        # Schedule checkpoints: t=2s, then every probe_interval_sec, plus a final checkpoint ~18s before end
        probe_times = [2.0]
        t_next = args.probe_interval_sec
        while t_next < args.duration_sec - 25.0:
            probe_times.append(t_next)
            t_next += args.probe_interval_sec
        if args.duration_sec >= 40.0 and (args.duration_sec - 18.0) - probe_times[-1] >= 25.0:
            probe_times.append(args.duration_sec - 18.0)
        probe_idx = 0
        print(f"[soak] Engine active! Scheduled {len(probe_times)} acoustic checkpoints at {[round(x, 1) for x in probe_times]}s", flush=True)

        while True:
            now = time.monotonic()
            elapsed = now - wall_start
            if now >= end_time:
                break
            if as_proc.poll() is not None:
                raise RuntimeError(f"airsync died mid-soak at t={elapsed:.1f}s with code {as_proc.returncode}")

            # Check if it's time for a live non-restarting acoustic probe checkpoint
            if probe_idx < len(probe_times) and elapsed >= probe_times[probe_idx]:
                cp_index = probe_idx
                probe_idx += 1
                # Pause ambient fallback if running during probe bursts so SNR is clean
                stop_ambient()
                tmp_bench = tempfile.mktemp(prefix=f"airsync-cp-{cp_index}-", suffix=".json")
                try:
                    os.kill(as_proc.pid, signal.SIGUSR1)
                    time.sleep(0.45)
                    subprocess.run(
                        [
                            ".build/release/acoustic-bench",
                            "--target", "default",
                            "--max-peaks", "2",
                            "--reps", str(args.probe_reps),
                            "--gap", "0.85",
                            "--record-sec", "1.25",
                            "--amplitude", "0.30",
                            "--probe-offset-ms", "80",
                            "--json-out", tmp_bench,
                        ],
                        check=False,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    )
                finally:
                    if as_proc.poll() is None:
                        os.kill(as_proc.pid, signal.SIGUSR2)
                    time.sleep(0.25)

                tick = read_last_jsonl_tick(args.telemetry_jsonl)
                tm = tick.get("telemetry", {}) if tick else {}
                bench_data = None
                if os.path.exists(tmp_bench):
                    try:
                        with open(tmp_bench) as bf:
                            bench_data = json.load(bf)
                    finally:
                        os.remove(tmp_bench)

                dual_deltas = []
                residuals_abs = []
                signed_errs = []
                hp_submits = []
                if bench_data:
                    for tr in bench_data.get("trials", []):
                        pks = tr.get("peaksMsFromSubmit", [])
                        if len(pks) >= 1:
                            hp_submits.append(pks[0])
                        if len(pks) >= 2:
                            d = pks[1] - pks[0]
                            dual_deltas.append(d)
                            signed_errs.append(d - 80.0)
                            residuals_abs.append(abs(d - 80.0))

                cp = {
                    "checkpointIndex": cp_index,
                    "elapsedSeconds": round(elapsed, 2),
                    "timestampISO8601": datetime.now(timezone.utc).isoformat(),
                    "homepodStreamLatencyFrames": tm.get("homepodStreamLatencyFrames"),
                    "baseDelayMs": tm.get("baseDelayMs"),
                    "ringFillMs": tm.get("ringFillMs"),
                    "driftCorrectionPPM": tm.get("driftCorrectionPPM"),
                    "underruns": tm.get("underruns"),
                    "overruns": tm.get("overruns"),
                    "tapCallbacks": tm.get("tapCallbacks"),
                    "nonSilentCallbacks": tm.get("nonSilentCallbacks"),
                    "validDualPeakTrials": len(dual_deltas),
                    "totalTrials": args.probe_reps,
                    "homepodSubmitMsList": [round(x, 3) for x in hp_submits],
                    "homepodSubmitP50Ms": round(percentile(hp_submits, 0.50), 3) if hp_submits else None,
                    "dualDeltaMsList": [round(x, 3) for x in dual_deltas],
                    "signedErrorMsList": [round(x, 3) for x in signed_errs],
                    "signedErrorP50Ms": round(percentile(signed_errs, 0.50), 3) if signed_errs else None,
                    "residualAbsP50Ms": round(percentile(residuals_abs, 0.50), 3) if residuals_abs else None,
                    "residualAbsP95Ms": round(percentile(residuals_abs, 0.95), 3) if residuals_abs else None,
                    "residualAbsMaxMs": round(max(residuals_abs), 3) if residuals_abs else None,
                }
                checkpoints.append(cp)
                print(
                    f"[soak cp#{cp_index} t={elapsed/60.0:5.2f}m] valid={len(dual_deltas)}/{args.probe_reps} "
                    f"hpP50={cp['homepodSubmitP50Ms']}ms signedErrP50={cp['signedErrorP50Ms']}ms "
                    f"|res|P50={cp['residualAbsP50Ms']}ms |res|P95={cp['residualAbsP95Ms']}ms "
                    f"ring={tm.get('ringFillMs', 0):.2f}ms drift={tm.get('driftCorrectionPPM', 0):+.2f}ppm "
                    f"ur={tm.get('underruns', 0)} or={tm.get('overruns', 0)} slat={tm.get('homepodStreamLatencyFrames')}f",
                    flush=True,
                )
                continue

            # Keep non-silent audio flowing if background music pauses for >25s
            tick = read_last_jsonl_tick(args.telemetry_jsonl)
            if tick:
                peak_db = tick.get("telemetry", {}).get("peakDBFS", -120.0)
                if peak_db < -95.0:
                    if silent_since is None:
                        silent_since = now
                    elif now - silent_since > 25.0:
                        if ambient_proc is None or ambient_proc.poll() is not None:
                            print(f"[soak t={elapsed/60.0:5.2f}m] Background audio silent >25s; playing gentle ambient track to keep soak active", flush=True)
                            ambient_proc = subprocess.Popen(["/usr/bin/afplay", ambient_wav], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                else:
                    silent_since = None

            sleep_len = min(2.0, max(0.2, end_time - time.monotonic()))
            time.sleep(sleep_len)

        # Clean shutdown of airsync
        stop_ambient()
        if as_proc.poll() is None:
            os.kill(as_proc.pid, signal.SIGINT)
            as_proc.wait(timeout=15)
        exit_code = as_proc.returncode
    finally:
        stop_ambient()
        if as_proc.poll() is None:
            try:
                os.kill(as_proc.pid, signal.SIGINT)
                as_proc.wait(timeout=10)
            except Exception:
                as_proc.kill()
        log_f.close()
        if os.path.exists(ambient_wav):
            try:
                os.remove(ambient_wav)
            except Exception:
                pass
        restore_volume_settings(init_vol, init_muted)

    # Aggregate full telemetry JSONL
    ticks = []
    if os.path.exists(args.telemetry_jsonl):
        with open(args.telemetry_jsonl) as tf:
            for line in tf:
                line = line.strip()
                if line:
                    try:
                        ticks.append(json.loads(line))
                    except Exception:
                        pass

    ring_fills = [t["telemetry"]["ringFillMs"] for t in ticks if t["telemetry"].get("ringFillMs", 0) > 0]
    drift_ppms = [t["telemetry"]["driftCorrectionPPM"] for t in ticks]
    slat_transitions = []
    prev_slat = None
    for t in ticks:
        sl = t["telemetry"].get("homepodStreamLatencyFrames")
        if prev_slat is not None and sl != prev_slat:
            slat_transitions.append({
                "elapsedSec": t.get("elapsedSec"),
                "fromFrames": prev_slat,
                "toFrames": sl,
                "newBaseDelayMs": t["telemetry"].get("baseDelayMs"),
            })
        prev_slat = sl

    all_res_abs = []
    all_signed = []
    all_hp_sub = []
    cp_times_hr = []
    cp_signed_p50 = []
    for cp in checkpoints:
        all_res_abs.extend([abs(x) for x in cp["signedErrorMsList"]])
        all_signed.extend(cp["signedErrorMsList"])
        all_hp_sub.extend(cp["homepodSubmitMsList"])
        if cp["signedErrorP50Ms"] is not None:
            cp_times_hr.append(cp["elapsedSeconds"] / 3600.0)
            cp_signed_p50.append(cp["signedErrorP50Ms"])

    # Compute linear drift slope (ms/hr) across checkpoints
    drift_slope_ms_hr = None
    if len(cp_times_hr) >= 2:
        mx = sum(cp_times_hr) / len(cp_times_hr)
        my = sum(cp_signed_p50) / len(cp_signed_p50)
        denom = sum((x - mx) ** 2 for x in cp_times_hr)
        if denom > 1e-12:
            drift_slope_ms_hr = sum((x - mx) * (y - my) for x, y in zip(cp_times_hr, cp_signed_p50)) / denom

    last_tm = ticks[-1]["telemetry"] if ticks else {}
    total_tap_cbs = last_tm.get("tapCallbacks", 0)
    total_non_silent = last_tm.get("nonSilentCallbacks", 0)

    report = {
        "evidenceTag": "REAL_DEVICE",
        "mode": args.mode,
        "startedAtISO8601": start_iso,
        "finishedAtISO8601": datetime.now(timezone.utc).isoformat(),
        "requestedDurationSec": args.duration_sec,
        "actualElapsedSec": round(time.monotonic() - wall_start, 2) if wall_start else 0.0,
        "airsyncCleanExitCode": as_proc.returncode,
        "telemetryTicksCount": len(ticks),
        "totalTapCallbacks": total_tap_cbs,
        "totalOutputCallbacks": last_tm.get("outputCallbacks", 0),
        "totalNonSilentCallbacks": total_non_silent,
        "nonSilentRatio": round(total_non_silent / total_tap_cbs, 4) if total_tap_cbs > 0 else 0.0,
        "finalUnderruns": last_tm.get("underruns", 0),
        "finalOverruns": last_tm.get("overruns", 0),
        "finalHomePodSampleRate": last_tm.get("homepodSampleRate"),
        "finalHomePodStreamLatencyFrames": last_tm.get("homepodStreamLatencyFrames"),
        "homepodStreamLatencyTransitions": slat_transitions,
        "ringFillMsStats": {
            "min": round(min(ring_fills), 3),
            "mean": round(statistics.mean(ring_fills), 3),
            "max": round(max(ring_fills), 3),
            "stdev": round(statistics.stdev(ring_fills), 4) if len(ring_fills) > 1 else 0.0,
        } if ring_fills else None,
        "driftCorrectionPPMStats": {
            "min": round(min(drift_ppms), 2),
            "mean": round(statistics.mean(drift_ppms), 2),
            "max": round(max(drift_ppms), 2),
        } if drift_ppms else None,
        "overallAcousticSummary": {
            "checkpointCount": len(checkpoints),
            "totalDualPeakTrials": len(all_res_abs),
            "homepodSubmitP50Ms": round(percentile(all_hp_sub, 0.50), 3) if all_hp_sub else None,
            "homepodSubmitP95Ms": round(percentile(all_hp_sub, 0.95), 3) if all_hp_sub else None,
            "signedErrorP50Ms": round(percentile(all_signed, 0.50), 3) if all_signed else None,
            "signedErrorMinMs": round(min(all_signed), 3) if all_signed else None,
            "signedErrorMaxMs": round(max(all_signed), 3) if all_signed else None,
            "residualAbsP50Ms": round(percentile(all_res_abs, 0.50), 3) if all_res_abs else None,
            "residualAbsP95Ms": round(percentile(all_res_abs, 0.95), 3) if all_res_abs else None,
            "residualAbsMaxMs": round(max(all_res_abs), 3) if all_res_abs else None,
            "estimatedDriftSlopeMsPerHour": round(drift_slope_ms_hr, 3) if drift_slope_ms_hr is not None else None,
        },
        "checkpoints": checkpoints,
    }

    with open(args.out_json, "w") as outf:
        json.dump(report, outf, indent=2)
    print(f"\n[soak] Saved report to {args.out_json}", flush=True)
    print(json.dumps(report["overallAcousticSummary"], indent=2), flush=True)


if __name__ == "__main__":
    main()
