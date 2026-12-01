#!/usr/bin/env python3
"""Continuous real-device soak with acknowledged 80/120/160 ms acoustic probes.

One airsync process runs throughout. Three forward offsets estimate the signed
local-minus-HomePod delay. Competing paths require a verified reverse measurement. Missing/stale telemetry, failed
trials, route changes, counter resets and incomplete cleanup fail verification.
"""
import argparse
import hashlib
from itertools import product
import json
import math
import os
import platform
import signal
import statistics
import struct
import subprocess
import tempfile
import time
import wave
from datetime import datetime, timezone
from pathlib import Path

OFFSETS = (80.0, 120.0, 160.0)
REVERSE_OFFSET = -80.0
PROBE_MAX_PEAKS = 6
PROBE_SEPARATION_MS = 5.0
ACOUSTIC_METHOD = "multi-peak-signed-residual-v2"


class ReverseProbeRequired(ValueError):
    """Several arrival paths explain the forward probes."""

MODES = {"p1-single": "p1SingleAggregate", "p1-ring": "p1DecoupledRing", "p2": "p2MutedFanOut"}
ROUTE_SIGNATURE = ("homepodUID", "localUID", "mode", "sampleRate", "homepodSampleRate",
                   "baseDelayMs", "homepodStreamLatencyFrames")
COUNTERS = ("tapCallbacks", "outputCallbacks", "nonSilentCallbacks", "underruns", "overruns")
NUMERIC = ("sampleRate", "homepodSampleRate", "homepodStreamLatencyFrames", "baseDelayMs",
           "manualTrimMs", "targetLocalDelayMs", "activeLocalDelayMs", "targetHomePodDelayMs",
           "activeHomePodDelayMs", "peakDBFS", "ringFillMs", "driftCorrectionPPM", "primaryVolume", "localVolume")


def finite(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def percentile(values, p):
    if not values:
        return None
    ordered = sorted(values)
    position = p * (len(ordered) - 1)
    low, high = math.floor(position), math.ceil(position)
    return ordered[low] + (ordered[high] - ordered[low]) * (position - low)


def write_report(path, report):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, prefix=path.name + ".", delete=False) as stream:
        temporary = Path(stream.name)
        try:
            json.dump(report, stream, indent=2, allow_nan=False)
            stream.write("\n")
        except BaseException:
            temporary.unlink(missing_ok=True)
            raise
    os.replace(temporary, path)


def normalized_device_id(value):
    return value.strip().replace(":", "").replace("-", "").lower() if isinstance(value, str) else ""


def validate_tick(tick, expected_mode=None, expected_device_id=None):
    if not isinstance(tick, dict) or not finite(tick.get("elapsedSec")) or tick["elapsedSec"] < 0:
        raise ValueError("invalid telemetry timestamp")
    telemetry = tick.get("telemetry")
    if not isinstance(telemetry, dict):
        raise ValueError("missing telemetry object")
    if telemetry.get("state") != "active":
        raise ValueError(f"pipeline is not continuously active: {telemetry.get('state')}")
    receiver = normalized_device_id(tick.get("receiverDeviceID"))
    if not receiver or tick.get("routeConfirmation") not in ("bonjourAndNativePicker", "bonjourAndUserConfirmation", "bonjourAndNamedHALOutput", "bonjourAndSystemReceiverID"):
        raise ValueError("missing physical HomePod confirmation")
    if expected_device_id is not None and receiver != normalized_device_id(expected_device_id):
        raise ValueError("telemetry belongs to a different physical HomePod")
    for name in ("homepodUID", "localUID", "mode"):
        if not isinstance(telemetry.get(name), str) or not telemetry[name]:
            raise ValueError(f"missing telemetry identity: {name}")
    if telemetry["mode"] not in MODES.values() or (expected_mode is not None and telemetry["mode"] != MODES.get(expected_mode)):
        raise ValueError("telemetry routing mode does not match the requested mode")
    for name in COUNTERS:
        if type(telemetry.get(name)) is not int or telemetry[name] < 0:
            raise ValueError(f"missing/invalid telemetry counter: {name}")
    for name in NUMERIC:
        if not finite(telemetry.get(name)):
            raise ValueError(f"missing/non-finite telemetry field: {name}")
    if telemetry["sampleRate"] <= 0 or telemetry["homepodSampleRate"] <= 0:
        raise ValueError("invalid audio sample rate")
    if telemetry["nonSilentCallbacks"] > telemetry["tapCallbacks"]:
        raise ValueError("non-silent callbacks exceed total callbacks")
    if telemetry["underruns"] or telemetry["overruns"]:
        raise ValueError("buffer underruns/overruns")
    if telemetry.get("suspectedTCCDenied") is True:
        raise ValueError("system audio capture permission is not verified")
    for name in ("primary", "local"):
        if telemetry.get(name + "Muted") is not False or not 0 < telemetry[name + "Volume"] <= 1:
            raise ValueError("both physical outputs must be unmuted with nonzero verified hardware volume")
    signed_target = telemetry["targetLocalDelayMs"] - telemetry["targetHomePodDelayMs"]
    if abs(signed_target - telemetry["baseDelayMs"] - telemetry["manualTrimMs"]) > .5:
        raise ValueError("reported delay target differs from applied base and trim")
    return telemetry


def telemetry_summary(ticks, start_elapsed, requested_duration, status_interval, final_age,
                      expected_mode=None, expected_device_id=None):
    """Validate the complete JSONL interval, not just its last cumulative counters."""
    if not ticks:
        raise ValueError("missing telemetry")
    if any(not isinstance(tick, dict) or not finite(tick.get("elapsedSec")) for tick in ticks):
        raise ValueError("malformed telemetry timestamp in the recording")
    max_gap = max(2.0, status_interval * 2.5)
    relevant = [tick for tick in ticks if finite(tick.get("elapsedSec")) and tick["elapsedSec"] >= start_elapsed]
    if len(relevant) < 2 or not finite(final_age) or not 0 <= final_age <= max_gap:
        raise ValueError("insufficient/final stale telemetry")
    previous = None
    first = None
    max_observed_gap = 0.0
    for tick in relevant:
        tm = validate_tick(tick, expected_mode, expected_device_id)
        identity = tuple(tm[key] for key in ("homepodUID", "localUID", "mode", "sampleRate", "homepodSampleRate")) + (normalized_device_id(tick["receiverDeviceID"]), tick["routeConfirmation"])
        if first is None:
            first = identity
        if identity != first:
            raise ValueError("route identity or audio format changed during soak")
        if previous is not None:
            prior_tm = previous["telemetry"]
            gap = tick["elapsedSec"] - previous["elapsedSec"]
            if not 0 < gap <= max_gap:
                raise ValueError("telemetry timestamp regression, duplicate or gap")
            max_observed_gap = max(max_observed_gap, gap)
            if any(tm[name] < prior_tm[name] for name in COUNTERS):
                raise ValueError("telemetry counters reset during soak")
            if any(tm[name] <= prior_tm[name] for name in ("tapCallbacks", "outputCallbacks")):
                raise ValueError("audio callbacks stopped advancing")
        previous = tick
    span = relevant[-1]["elapsedSec"] - relevant[0]["elapsedSec"]
    if relevant[0]["elapsedSec"] - start_elapsed > max_gap or span < requested_duration - max_gap:
        raise ValueError("telemetry does not cover the requested duration")
    initial, final = relevant[0]["telemetry"], relevant[-1]["telemetry"]
    taps = final["tapCallbacks"] - initial["tapCallbacks"]
    outputs = final["outputCallbacks"] - initial["outputCallbacks"]
    non_silent = final["nonSilentCallbacks"] - initial["nonSilentCallbacks"]
    if taps <= 0 or outputs <= 0 or not 0 <= non_silent <= taps:
        raise ValueError("missing live callback evidence")
    return {"telemetryCoverageVerified": True, "telemetryTicksCount": len(relevant),
            "telemetrySpanSec": span, "maximumTelemetryGapSec": max_observed_gap,
            "maximumAllowedTelemetryGapSec": max_gap, "finalTelemetryAgeSec": final_age,
            "totalTapCallbacks": taps, "totalOutputCallbacks": outputs,
            "totalNonSilentCallbacks": non_silent, "nonSilentRatio": non_silent / taps,
            "finalUnderruns": final["underruns"], "finalOverruns": final["overruns"],
            "homepodUID": first[0], "localUID": first[1], "telemetryMode": first[2],
            "sampleRate": first[3], "receiverDeviceID": first[5]}


def assert_probe_state(tick, trim, signed_delay, signature):
    tm = validate_tick(tick)
    if tuple(tm[key] for key in ROUTE_SIGNATURE) != tuple(signature):
        raise ValueError("route/latency changed during an acoustic checkpoint")
    target = tm["targetLocalDelayMs"] - tm["targetHomePodDelayMs"]
    actual = tm["activeLocalDelayMs"] - tm["activeHomePodDelayMs"]
    if abs(tm["manualTrimMs"] - trim) >= .01 or abs(target - signed_delay) >= .5 or abs(actual - target) >= 1:
        raise ValueError("probe offset/target/active delay changed during the acoustic recording")


def validate_probe_telemetry(checkpoint, report, ticks):
    """Re-derive every phase from the full raw stream, including intermediate samples."""
    baseline, restored = checkpoint.get("baselineTick"), checkpoint.get("restoredTick")
    if baseline not in ticks or restored not in ticks:
        raise ValueError("missing raw baseline/restoration acknowledgements")
    tm = baseline["telemetry"]
    signature = tuple(tm[key] for key in ROUTE_SIGNATURE)
    base_trim = report["trimMs"]
    signed_base = tm["baseDelayMs"] + base_trim
    assert_probe_state(baseline, base_trim, signed_base, signature)
    assert_probe_state(restored, base_trim, signed_base, signature)
    phases = checkpoint.get("probePhases")
    offsets = checkpoint["probeOffsetsMs"]
    if not isinstance(phases, list) or len(phases) != len(offsets):
        raise ValueError("missing full telemetry for each acoustic phase")
    boundary = baseline["elapsedSec"]
    previous_trim = base_trim
    windows = []
    for phase, offset in zip(phases, offsets):
        command, ack, completed = (phase.get(key) for key in ("commandAfterElapsedSec", "ackElapsedSec", "completedElapsedSec"))
        duration = phase.get("measuredDurationSec")
        if (phase.get("probeOffsetMs") != offset or any(not finite(value) for value in (command, ack, completed, duration))
                or not boundary <= command < ack < completed <= restored["elapsedSec"]
                or duration < report["probeReps"] * 1.25):
            raise ValueError("invalid/missing acoustic phase timing or offset")
        raw = [tick for tick in ticks if ack <= tick["elapsedSec"] <= completed]
        if (len(raw) < 2 or raw[0]["elapsedSec"] != ack or raw[-1]["elapsedSec"] != completed
                or raw != phase.get("rawTelemetryTicks")
                or completed - ack < duration - .01):
            raise ValueError("acoustic phase telemetry is missing, shortened or does not match the raw stream")
        for tick in raw:
            assert_probe_state(tick, base_trim + offset, signed_base + offset, signature)
        windows.append((boundary, command, ack, completed, previous_trim, base_trim + offset))
        boundary, previous_trim = completed, base_trim + offset
    if restored["elapsedSec"] <= boundary:
        raise ValueError("probe restoration was not freshly acknowledged")
    for tick in ticks:
        elapsed = tick["elapsedSec"]
        if baseline["elapsedSec"] <= elapsed <= restored["elapsedSec"]:
            if tuple(tick["telemetry"][key] for key in ROUTE_SIGNATURE) != signature:
                raise ValueError("route/latency changed within an acoustic checkpoint")
            allowed = (previous_trim, base_trim)  # final restoration transition
            for start, command, ack, completed, prior, current in windows:
                if start <= elapsed <= completed:
                    allowed = (prior,) if elapsed <= command else ((prior, current) if elapsed < ack else (current,))
                    break
            if not any(abs(tick["telemetry"]["manualTrimMs"] - trim) < .01 for trim in allowed):
                raise ValueError("unscheduled trim change within an acoustic checkpoint")
    return baseline["elapsedSec"], restored["elapsedSec"]


def solve_probe_triplet(deltas, offsets=OFFSETS, max_consistency_ms=8.0):
    """Fit the arrival order of a candidate path and check it against a third offset.

    Return each offset's inferred residual independently; do not average away a bad
    measurement before computing the acoustic percentile.
    """
    if len(deltas) != 3 or len(offsets) != 3 or any(not finite(x) or x <= 0 for x in deltas):
        raise ValueError("three finite positive dual-peak gaps are required")
    if any(not finite(x) for x in offsets) or not (offsets[1] - offsets[0] > 10 and offsets[2] - offsets[1] > 10):
        raise ValueError("probe offsets must be ordered and separated")
    d1, d2, d3 = deltas
    step = offsets[1] - offsets[0]
    error, a, b = min((abs(b * d2 - a * d1 - step), a, b)
                      for a, b in ((1, 1), (-1, -1), (-1, 1)))
    if error > max_consistency_ms or (a == -1 and b == 1 and abs(d2 - d1) < 2):
        raise ValueError("inconsistent offset response or stationary echo alias")
    residual1, residual2 = a * d1 - offsets[0], b * d2 - offsets[1]
    estimate = (residual1 + residual2) * 0.5
    third_error = abs(d3 - abs(estimate + offsets[2]))
    if third_error > max_consistency_ms:
        raise ValueError("third probe does not confirm the measured offset response")
    c = 1 if estimate + offsets[2] >= 0 else -1
    return {"signedResidualsMs": [residual1, residual2, c * d3 - offsets[2]],
            "localAfterHomePod": [a > 0, b > 0, c > 0],
            "consistencyErrorMs": error, "thirdOffsetErrorMs": third_error}


def credible_arrivals(trial, template_frames):
    peaks, snrs, magnitudes = (trial.get(key) for key in ("peaksMsFromSubmit", "peaksSNR", "peaksMagnitude"))
    if (not isinstance(peaks, list) or not 2 <= len(peaks) <= PROBE_MAX_PEAKS
            or trial.get("peakCount") != len(peaks) or any(not finite(p) or p < 0 for p in peaks)
            or any(b <= a for a, b in zip(peaks, peaks[1:]))
            or not isinstance(snrs, list) or len(snrs) != len(peaks) or any(not finite(v) or v < 6 for v in snrs)
            or not isinstance(magnitudes, list) or len(magnitudes) != len(peaks)
            or any(not finite(v) or v <= 0 for v in magnitudes)):
        raise ValueError("incomplete or invalid acoustic peaks")
    floor = max(.00020 * math.sqrt(template_frames), .04 * max(magnitudes))
    arrivals = [p for p, magnitude in zip(peaks, magnitudes) if magnitude >= floor]
    if len(arrivals) < 2:
        raise ValueError("fewer than two audible arrivals")
    return arrivals


def solve_arrivals(arrivals, reverse_offset=None):
    # Anchor every candidate to the earliest credible arrival. Per-offset residuals
    # are kept separately so a good median cannot hide a bad acoustic trial.
    gaps = [[peak - group[0] for peak in group[1:]] for group in arrivals]
    forward = gaps[:3]

    def stationary(gap):
        return all(any(abs(gap - other) <= 3 for other in group) for group in forward)

    moving = [[gap for gap in group if not stationary(gap)] for group in forward]
    fits = []
    for path in product(*moving):
        try:
            fit = solve_probe_triplet(path)
        except ValueError:
            continue
        residuals = fit["signedResidualsMs"]
        fits.append((statistics.median(residuals), fit, path))
    if not fits:
        raise ValueError("no signed path across the three forward probes")
    if reverse_offset is not None:
        if any(not all(fit["localAfterHomePod"]) or residual + reverse_offset >= -PROBE_SEPARATION_MS
               for residual, fit, _ in fits):
            raise ValueError("reverse offset cannot reverse the arrival order for all competing paths")
        confirmed = []
        for residual, fit, path in fits:
            # The delayed local speaker must move from last to first. A reflection
            # after its direct arrival can no longer impersonate the first arrival.
            for gap in gaps[3]:
                observed = -gap - reverse_offset
                if abs(observed - residual) <= 3:
                    extended = {**fit, "signedResidualsMs": fit["signedResidualsMs"] + [observed],
                                "localAfterHomePod": fit["localAfterHomePod"] + [False]}
                    confirmed.append((residual, extended, path + (gap,)))
        fits = confirmed
        if not fits:
            raise ValueError("reverse probe did not confirm a direct arrival")
    low, high = min(x[0] for x in fits), max(x[0] for x in fits)
    crosses_limit = len({max(abs(x) for x in fit["signedResidualsMs"]) <= 5 for _, fit, _ in fits}) > 1
    if high - low > 3 or crosses_limit:
        if len(arrivals) == 3:
            raise ReverseProbeRequired("competing arrival paths require a reverse probe")
        raise ValueError("competing paths remain after the reverse probe")
    _, fit, path = min(fits, key=lambda x: max(x[1]["signedResidualsMs"]) - min(x[1]["signedResidualsMs"]))
    times = [group[0] if after else group[0] + gap
             for group, after, gap in zip(arrivals, fit["localAfterHomePod"], path)]
    return fit, times


def analyze_checkpoint(bench_reports, reps, expected_homepod_uid):
    if len(bench_reports) not in (3, 4) or reps < 1:
        raise ValueError("all three probe reports and at least one trial are required")
    identity = None
    offsets = list(OFFSETS)
    reverse_offset = None
    if len(bench_reports) == 4:
        reverse_offset = bench_reports[-1].get("probeOffsetMs")
        if not finite(reverse_offset) or not REVERSE_OFFSET <= reverse_offset < 0:
            raise ValueError("invalid reverse probe offset")
        offsets.append(reverse_offset)
    captures = []
    for offset, report in zip(offsets, bench_reports):
        if (report.get("probeOffsetMs") != offset or report.get("maxPeaks") != PROBE_MAX_PEAKS
                or report.get("minSeparationMs") != PROBE_SEPARATION_MS or report.get("chirpDurationMs") != 120):
            raise ValueError("probe does not contain multi-peak capture evidence for the expected offset")
        current = tuple(report.get(key) for key in ("targetDeviceUID", "inputDeviceUID", "targetSampleRate", "inputSampleRate"))
        if current[0] != expected_homepod_uid or not isinstance(current[1], str) or not current[1]:
            raise ValueError("acoustic probe used a different receiver or unknown microphone")
        if any(not finite(value) or value <= 0 for value in current[2:]):
            raise ValueError("acoustic probe has invalid sample rates")
        if identity is not None and identity != current:
            raise ValueError("acoustic device combination changed between offsets")
        identity = current
        trials = report.get("trials")
        if not isinstance(trials, list) or len(trials) != reps:
            raise ValueError("incomplete acoustic trials")
        if [trial.get("trial") for trial in trials] != list(range(1, reps + 1)):
            raise ValueError("duplicate or missing acoustic trial identities")
        captures.append([credible_arrivals(trial, current[3] * .12) for trial in trials])
    residuals, homepod_submits, solved_trials = [], [], []
    for arrivals in zip(*captures):
        solved, times = solve_arrivals(arrivals, reverse_offset)
        residuals.extend(solved["signedResidualsMs"])
        homepod_submits.extend(times)
        solved_trials.append(solved)
    return {"acousticMethod": ACOUSTIC_METHOD, "probeOffsetsMs": list(offsets),
            "validDualPeakTrials": reps * len(offsets), "totalTrials": reps * len(offsets),
            "signedErrorMsList": residuals, "signedErrorP50Ms": percentile(residuals, .5),
            "residualAbsP95Ms": percentile([abs(value) for value in residuals], .95),
            "residualAbsMaxMs": max(abs(value) for value in residuals),
            "homepodSubmitMsList": homepod_submits, "solvedTrials": solved_trials,
            "rawProbeReports": bench_reports}


def validation_failures(report):
    failures = []
    if report.get("airsyncCleanExitCode") != 0:
        failures.append("airsync did not exit cleanly")
    elapsed, requested = report.get("actualElapsedSec"), report.get("requestedDurationSec")
    if not finite(elapsed) or not finite(requested) or requested <= 0 or elapsed < requested:
        failures.append("requested duration was not completed")
    if report.get("telemetryCoverageVerified") is not True:
        failures.append("continuous fresh telemetry coverage was not verified")
    ticks = report.get("rawTelemetryTicks")
    try:
        if (not isinstance(ticks, list) or not ticks or report.get("mode") not in MODES
                or not normalized_device_id(report.get("requestedReceiverDeviceID"))
                or not finite(report.get("trimMs")) or not finite(report.get("telemetryStartElapsedSec"))
                or not finite(report.get("statusIntervalSec")) or not .05 <= report["statusIntervalSec"] <= 10
                or not finite(requested) or requested <= 0):
            raise ValueError("raw interval metadata is missing or invalid")
        verified_telemetry = telemetry_summary(ticks, report["telemetryStartElapsedSec"], requested,
                                               report["statusIntervalSec"], report.get("finalTelemetryAgeSec"),
                                               report["mode"], report["requestedReceiverDeviceID"])
        if any(report.get(key) != value for key, value in verified_telemetry.items()):
            raise ValueError("stored telemetry summary does not match the complete raw interval")
    except (ValueError, TypeError, KeyError) as error:
        failures.append(f"unverified raw telemetry: {error}")
        ticks = []
    if not finite(report.get("totalTapCallbacks")) or report["totalTapCallbacks"] <= 0 \
            or not finite(report.get("totalOutputCallbacks")) or report["totalOutputCallbacks"] <= 0:
        failures.append("insufficient telemetry")
    ratio = report.get("nonSilentRatio")
    if not finite(ratio) or not .9 <= ratio <= 1:
        failures.append("less than 90% of callbacks contained audio")
    if type(report.get("finalUnderruns")) is not int or report["finalUnderruns"] != 0 \
            or type(report.get("finalOverruns")) is not int or report["finalOverruns"] != 0:
        failures.append("buffer underruns/overruns or missing counters")
    checkpoints = report.get("checkpoints", [])
    expected = report.get("expectedProbeCheckpoints")
    if type(expected) is not int or expected < 2 or len(checkpoints) != expected:
        failures.append("missing acoustic checkpoints")
    all_residuals = []
    checkpoint_windows = []
    for checkpoint in checkpoints:
        count = checkpoint.get("validDualPeakTrials")
        if (checkpoint.get("acousticMethod") != ACOUSTIC_METHOD
                or not isinstance(checkpoint.get("probeOffsetsMs"), list)
                or len(checkpoint["probeOffsetsMs"]) not in (3, 4)
                or type(count) is not int or count < 3 or count != checkpoint.get("totalTrials")):
            failures.append("incomplete acoustic trials")
            break
        try:
            if type(report.get("probeReps")) is not int or count != report["probeReps"] * len(checkpoint["probeOffsetsMs"]):
                raise ValueError("acoustic trials do not match the requested repetitions")
            verified = analyze_checkpoint(checkpoint.get("rawProbeReports", []), report["probeReps"], report.get("homepodUID"))
            if (checkpoint["probeOffsetsMs"] != verified["probeOffsetsMs"]
                    or checkpoint.get("signedErrorMsList") != verified["signedErrorMsList"]
                    or checkpoint.get("homepodSubmitMsList") != verified["homepodSubmitMsList"]):
                raise ValueError("stored residuals do not match raw acoustic evidence")
            checkpoint_windows.append(validate_probe_telemetry(checkpoint, report, ticks))
            all_residuals.extend(verified["signedErrorMsList"])
        except (ValueError, TypeError, KeyError) as error:
            failures.append(f"unverified acoustic evidence: {error}")
            break
    if checkpoint_windows:
        if any(right[0] <= left[1] for left, right in zip(checkpoint_windows, checkpoint_windows[1:])):
            failures.append("acoustic checkpoints overlap or repeat")
        if any(not any(start <= tick["elapsedSec"] <= end for start, end in checkpoint_windows)
               and abs(tick["telemetry"]["manualTrimMs"] - report["trimMs"]) >= .01 for tick in ticks):
            failures.append("unscheduled trim outside acoustic probe windows")
        if any(not any(start <= tick["elapsedSec"] <= end for start, end in checkpoint_windows)
               and abs((tick["telemetry"]["activeLocalDelayMs"] - tick["telemetry"]["activeHomePodDelayMs"])
                       - (tick["telemetry"]["targetLocalDelayMs"] - tick["telemetry"]["targetHomePodDelayMs"])) >= 1
               for tick in ticks):
            failures.append("active delay deviated from the target outside acknowledged probe transitions")
    p95 = report.get("overallAcousticSummary", {}).get("residualAbsP95Ms")
    measured_p95 = percentile([abs(value) for value in all_residuals], .95)
    if not finite(p95) or not 0 <= p95 <= 5 or measured_p95 is None or abs(p95 - measured_p95) > 1e-6:
        failures.append("acoustic P95 is missing, invalid or above 5 ms")
    failures.extend(report.get("executionFailures", []))
    return failures


def read_last_jsonl_tick(path):
    if not os.path.exists(path) or not os.path.getsize(path):
        return None
    with open(path, "rb") as stream:
        stream.seek(max(0, os.path.getsize(path) - 16384))
        lines = stream.read().splitlines(keepends=True)
    # A writer may be in the middle of its final line. Use the last complete one;
    # a malformed complete line is an error, never silently discarded.
    for line in reversed(lines):
        if line.endswith(b"\n") and line.strip():
            return json.loads(line)
    return None


class TelemetryWatch:
    def __init__(self, path, status_interval, expected_mode=None, expected_device_id=None):
        self.path = path
        self.max_age = max(2.0, status_interval * 2.5)
        self.expected_mode = expected_mode
        self.expected_device_id = expected_device_id
        self.last = None
        self.last_seen = time.monotonic()
        self.identity = None
        self.start_elapsed = 0
        self.file_offset = 0
        self.partial = b""
        self.observed = []
        self.probe_state = None

    def poll(self):
        # Consume every complete record. Reading only the tail can skip a brief
        # wrong-offset/muted/route-change tick between polling calls.
        if os.path.exists(self.path):
            if os.path.getsize(self.path) < self.file_offset:
                raise RuntimeError("live telemetry file was truncated")
            with open(self.path, "rb") as stream:
                stream.seek(self.file_offset)
                appended = stream.read()
                self.file_offset = stream.tell()
            lines = (self.partial + appended).split(b"\n")
            self.partial = lines.pop()
        else:
            lines = []
        for line in lines:
            if not line.strip():
                continue
            tick = json.loads(line)
            if not finite(tick.get("elapsedSec")):
                raise ValueError("invalid live telemetry timestamp")
            if tick["elapsedSec"] < self.start_elapsed:
                continue
            tm = validate_tick(tick, self.expected_mode, self.expected_device_id)
            identity = tuple(tm[key] for key in ("homepodUID", "localUID", "mode", "sampleRate", "homepodSampleRate")) + (normalized_device_id(tick["receiverDeviceID"]), tick["routeConfirmation"])
            if self.identity is not None and identity != self.identity:
                raise RuntimeError("live output identity changed during soak")
            self.identity = identity
            if self.last is None or tick["elapsedSec"] > self.last["elapsedSec"]:
                self.last, self.last_seen = tick, time.monotonic()
                self.observed.append(tick)
            else:
                raise RuntimeError("live telemetry timestamp regressed or repeated")
            if self.probe_state is not None:
                assert_probe_state(tick, *self.probe_state)
        if time.monotonic() - self.last_seen > self.max_age:
            raise RuntimeError("live telemetry became stale")
        return self.last

    def wait_fresh(self, process, newer_than):
        deadline = time.monotonic() + self.max_age
        while time.monotonic() < deadline:
            if process.poll() is not None:
                raise RuntimeError("airsync exited before acoustic phase completion was confirmed")
            tick = self.poll()
            if tick is not None and tick["elapsedSec"] > newer_than:
                return tick
            time.sleep(.1)
        raise RuntimeError("missing fresh telemetry after acoustic phase completion")

    def wait_for_trim(self, process, base_trim, newer_than, baseline_signed_delay, offset, timeout):
        # A reverse request uses up to 80 ms of the live route's available delay.
        # Read back its actual negative step and verify both the target and rendered delay.
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if process.poll() is not None:
                raise RuntimeError("airsync exited while applying a probe offset")
            tick = self.poll()
            if tick and tick["elapsedSec"] > newer_than:
                tm = tick["telemetry"]
                target = tm["targetLocalDelayMs"] - tm["targetHomePodDelayMs"]
                actual = tm["activeLocalDelayMs"] - tm["activeHomePodDelayMs"]
                applied = round(tm["manualTrimMs"] - base_trim, 6)
                matches = REVERSE_OFFSET <= applied < 0 if offset == REVERSE_OFFSET else abs(applied - offset) < .01
                if (matches and abs(target - baseline_signed_delay - applied) < .5
                        and abs(actual - target) < 1):
                    return tick
            time.sleep(.1)
        raise RuntimeError("probe trim was not confirmed by fresh target/active-delay telemetry")


def stop_process(process, first_signal=signal.SIGTERM, timeout=5):
    if process is None or process.poll() is not None:
        return
    process.send_signal(first_signal)
    try:
        process.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=5)
        raise RuntimeError("child process required forced termination")


def generate_ambient_wav(path, seconds=30, rate=48000):
    with wave.open(str(path), "wb") as stream:
        stream.setparams((2, 2, rate, 0, "NONE", "not compressed"))
        for start in range(0, seconds * rate, 4800):
            output = bytearray()
            for index in range(start, min(start + 4800, seconds * rate)):
                envelope = min(1, index / (rate * .5), (seconds * rate - index) / (rate * .5))
                sample = sum(math.sin(2 * math.pi * frequency * index / rate) for frequency in (220, 277.18, 329.63)) / 3
                value = round(sample * .06 * envelope * 32767)
                output.extend(struct.pack("<hh", value, value))
            stream.writeframes(output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=("p1-single", "p1-ring", "p2"), default="p1-ring")
    parser.add_argument("--confirm-current-homepod", action="store_true", help="I verified the currently selected physical receiver in Control Center")
    parser.add_argument("--homepod-device-id", required=True, help="selected physical HomePod Bonjour device ID (see airsync --list-homepods)")
    parser.add_argument("--homepod-uid", help="optional additional HAL UID constraint")
    parser.add_argument("--duration-sec", type=float, default=180)
    parser.add_argument("--probe-interval-sec", type=float, default=170)
    parser.add_argument("--probe-reps", type=int, default=5)
    parser.add_argument("--status-interval", type=float, default=1)
    parser.add_argument("--calibrate", action="store_true")
    parser.add_argument("--trim-ms", type=float, default=0)
    parser.add_argument("--out-json", required=True)
    parser.add_argument("--telemetry-jsonl", required=True)
    parser.add_argument("--airsync-log")
    args = parser.parse_args()
    if platform.system() != "Darwin":
        parser.error("real-device soak requires macOS")
    if not normalized_device_id(args.homepod_device_id):
        parser.error("a physical HomePod device ID is required")
    if not (finite(args.duration_sec) and 30 <= args.duration_sec <= 86400
            and finite(args.probe_interval_sec) and args.probe_interval_sec >= 10
            and 1 <= args.probe_reps <= 100 and finite(args.status_interval) and .05 <= args.status_interval <= 10
            and finite(args.trim_ms) and abs(args.trim_ms) <= 50):
        parser.error("invalid duration, probe interval/count, telemetry interval or trim")
    phase_budget = args.probe_reps * 2.1 + 1.5 + 2 * args.status_interval
    checkpoint_budget = 3 * phase_budget + 2 * args.status_interval
    if args.duration_sec < 2 * checkpoint_budget + 5 or args.probe_interval_sec < checkpoint_budget:
        parser.error(f"three-offset validation needs duration >= {2 * checkpoint_budget + 5:.0f}s and probe interval >= {checkpoint_budget:.0f}s")
    # Reserve room for a witness when the requested schedule allows it. A witness
    # on a shorter schedule can extend the recording; phases never overlap.
    checkpoint_budget = min(checkpoint_budget + phase_budget, args.probe_interval_sec, (args.duration_sec - 5) / 2)
    probe_times = [2.0]
    next_time = args.probe_interval_sec
    final_start = args.duration_sec - checkpoint_budget
    while next_time < final_start - checkpoint_budget:
        probe_times.append(next_time)
        next_time += args.probe_interval_sec
    if final_start - probe_times[-1] >= checkpoint_budget:
        probe_times.append(final_start)
    if len(probe_times) < 2:
        parser.error("at least two separated acoustic checkpoints are required")
    log_path = args.airsync_log or args.telemetry_jsonl + ".stdout.log"
    for path in (args.out_json, args.telemetry_jsonl, log_path):
        Path(path).parent.mkdir(parents=True, exist_ok=True)
    paths = [Path(path).resolve() for path in (args.out_json, args.telemetry_jsonl, log_path)]
    if len(set(paths)) != len(paths):
        parser.error("report, telemetry and log must be distinct paths")
    binaries = {name: Path(".build/release") / name for name in ("airsync", "acoustic-bench")}
    report = {"evidenceTag": "REAL_DEVICE", "validationPassed": False, "status": "RUNNING",
              "mode": args.mode, "requestedDurationSec": args.duration_sec, "actualElapsedSec": 0,
              "requestedReceiverDeviceID": normalized_device_id(args.homepod_device_id),
              "trimMs": args.trim_ms, "statusIntervalSec": args.status_interval,
              "probeReps": args.probe_reps,
              "startedAtISO8601": datetime.now(timezone.utc).isoformat(), "environment": platform.platform(),
              "sourceCommit": subprocess.check_output(["git", "rev-parse", "HEAD"], text=True, timeout=5).strip(),
              "binarySHA256": {name: hashlib.sha256(path.read_bytes()).hexdigest() for name, path in binaries.items()},
              "expectedProbeCheckpoints": len(probe_times), "checkpoints": [], "executionFailures": [],
              "validationFailures": ["verification has not completed"]}
    write_report(args.out_json, report)
    Path(args.telemetry_jsonl).unlink(missing_ok=True)
    process = ambient = None
    active_started = start_elapsed = None
    watch = TelemetryWatch(args.telemetry_jsonl, args.status_interval, args.mode, args.homepod_device_id)
    stop_requested = False

    def handle_termination(_signal, _frame):
        raise KeyboardInterrupt("soak cancelled")

    previous_term = signal.signal(signal.SIGTERM, handle_termination)
    with tempfile.TemporaryDirectory(prefix="airsync-soak-") as directory, open(log_path, "w") as log:
        ambient_wav = Path(directory) / "ambient.wav"
        try:
            generate_ambient_wav(ambient_wav)
            command = [str(binaries["airsync"]), "--mode", args.mode, "--delay-ms", "auto",
                       "--homepod-device-id", args.homepod_device_id,
                       "--trim-ms", str(args.trim_ms), "--status-interval", str(args.status_interval),
                       "--telemetry-jsonl", args.telemetry_jsonl, "--probe-offsets-ms", "80,120,160",
                       "--probe-witness-ms", str(REVERSE_OFFSET)]
            if args.confirm_current_homepod:
                command.append("--confirm-current-homepod")
            if args.calibrate:
                command.append("--calibrate")
            if args.homepod_uid:
                command += ["--homepod-uid", args.homepod_uid]
            process = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT)
            deadline = time.monotonic() + (180 if args.calibrate else 120)
            while time.monotonic() < deadline:
                if process.poll() is not None:
                    raise RuntimeError("airsync exited during startup")
                tick = read_last_jsonl_tick(args.telemetry_jsonl)
                if tick and tick.get("telemetry", {}).get("state") == "active":
                    validate_tick(tick, args.mode, args.homepod_device_id)
                    watch.start_elapsed = tick["elapsedSec"]
                    tick = watch.poll()
                    break
                time.sleep(.2)
            else:
                raise RuntimeError("no active telemetry before startup deadline")
            active_started, start_elapsed = time.monotonic(), tick["elapsedSec"]
            report["telemetryStartElapsedSec"] = start_elapsed
            end_time, probe_index, silent_since = active_started + args.duration_sec, 0, None
            print(f"[soak] active; three-offset checkpoints: {probe_times}", flush=True)
            while time.monotonic() < end_time or probe_index < len(probe_times):
                if process.poll() is not None:
                    raise RuntimeError("airsync exited before soak completion")
                tick = watch.poll()
                now = time.monotonic()
                elapsed = now - active_started
                if probe_index < len(probe_times) and elapsed >= probe_times[probe_index]:
                    stop_process(ambient)
                    ambient = None
                    before = tick["telemetry"]
                    baseline_tick = tick
                    baseline_signed = before["targetLocalDelayMs"] - before["targetHomePodDelayMs"]
                    route_signature = tuple(before[key] for key in ROUTE_SIGNATURE)
                    assert_probe_state(tick, args.trim_ms, before["baseDelayMs"] + args.trim_ms, route_signature)
                    bench_reports, probe_phases, restored = [], [], None
                    report["incompleteCheckpoint"] = {"index": probe_index, "rawProbeReports": bench_reports,
                                                      "probePhases": probe_phases}
                    checkpoint_start = elapsed
                    try:
                        for offset_index, offset in enumerate((*OFFSETS, REVERSE_OFFSET)):
                            if offset == REVERSE_OFFSET:
                                try:
                                    analyze_checkpoint(bench_reports, args.probe_reps, before["homepodUID"])
                                    break
                                except ReverseProbeRequired:
                                    print("[soak] competing forward paths; measuring reverse offset", flush=True)
                            newer_than = watch.last["elapsedSec"]
                            process.send_signal(signal.SIGUSR1)
                            ack = watch.wait_for_trim(process, args.trim_ms, newer_than, baseline_signed,
                                                      offset, timeout=max(8, args.status_interval * 4))
                            if offset == REVERSE_OFFSET:
                                offset = round(ack["telemetry"]["manualTrimMs"] - args.trim_ms, 6)
                            watch.probe_state = (args.trim_ms + offset, baseline_signed + offset, route_signature)
                            assert_probe_state(ack, *watch.probe_state)
                            probe_path = Path(directory) / f"checkpoint-{probe_index}-{offset_index}.json"
                            bench_command = [str(binaries["acoustic-bench"]), "--target", before["homepodUID"],
                                             "--max-peaks", str(PROBE_MAX_PEAKS), "--min-sep-ms", str(PROBE_SEPARATION_MS),
                                             "--reps", str(args.probe_reps), "--gap", ".85",
                                             "--record-sec", "1.25", "--amplitude", ".30", "--min-snr", "6",
                                             "--probe-offset-ms", str(offset), "--json-out", str(probe_path)]
                            child = subprocess.Popen(bench_command, stdout=log, stderr=subprocess.STDOUT)
                            phase_started = time.monotonic()
                            try:
                                bench_deadline = time.monotonic() + 30 + args.probe_reps * 3
                                while child.poll() is None:
                                    if process.poll() is not None or time.monotonic() >= bench_deadline:
                                        raise RuntimeError("acoustic probe timed out or audio engine exited")
                                    watch.poll()
                                    time.sleep(.1)
                                if probe_path.exists():
                                    bench_reports.append(json.loads(probe_path.read_text()))
                                if child.returncode != 0 or len(bench_reports) != offset_index + 1:
                                    raise RuntimeError(f"acoustic probe incomplete (exit {child.returncode})")
                                phase_duration = time.monotonic() - phase_started
                                # Include every sample during capture and a newly emitted sample
                                # after child exit, preventing a pre-recording acknowledgement from
                                # being reused as evidence of an entire stable acoustic phase.
                                watch.poll()
                                completed = watch.wait_fresh(process, watch.last["elapsedSec"])
                                probe_phases.append({"probeOffsetMs": offset, "commandAfterElapsedSec": newer_than,
                                                     "ackElapsedSec": ack["elapsedSec"],
                                                     "completedElapsedSec": completed["elapsedSec"],
                                                     "measuredDurationSec": phase_duration,
                                                     "rawTelemetryTicks": [sample for sample in watch.observed
                                                         if ack["elapsedSec"] <= sample["elapsedSec"] <= completed["elapsedSec"]]})
                            finally:
                                watch.probe_state = None
                                stop_process(child)
                            current = watch.poll()["telemetry"]
                            if tuple(current[key] for key in ROUTE_SIGNATURE) != route_signature:
                                raise RuntimeError("route latency or device combination changed during an acoustic checkpoint")
                    finally:
                        if process.poll() is None:
                            newer_than = watch.last["elapsedSec"]
                            process.send_signal(signal.SIGUSR2)
                            restored = watch.wait_for_trim(process, args.trim_ms, newer_than, baseline_signed, 0,
                                                           timeout=max(8, args.status_interval * 4))
                    checkpoint = analyze_checkpoint(bench_reports, args.probe_reps, before["homepodUID"])
                    checkpoint.update({"checkpointIndex": probe_index, "elapsedSeconds": (checkpoint_start + time.monotonic() - active_started) * .5,
                                       "startedElapsedSeconds": checkpoint_start,
                                       "finishedElapsedSeconds": time.monotonic() - active_started,
                                       "timestampISO8601": datetime.now(timezone.utc).isoformat(),
                                       "baselineTick": baseline_tick, "restoredTick": restored,
                                       "probePhases": probe_phases,
                                       "baseDelayMs": before["baseDelayMs"],
                                       "homepodStreamLatencyFrames": before["homepodStreamLatencyFrames"]})
                    report["checkpoints"].append(checkpoint)
                    del report["incompleteCheckpoint"]
                    probe_index += 1
                    print(f"[soak cp#{probe_index}] all {checkpoint['totalTrials']} trials valid; |residual| P95={checkpoint['residualAbsP95Ms']:.3f}ms", flush=True)
                    continue
                if tick["telemetry"]["peakDBFS"] < -95:
                    silent_since = now if silent_since is None else silent_since
                    if now - silent_since > 25 and (ambient is None or ambient.poll() is not None):
                        ambient = subprocess.Popen(["/usr/bin/afplay", str(ambient_wav)], stdout=log, stderr=subprocess.STDOUT)
                else:
                    silent_since = None
                time.sleep(min(.5, args.status_interval))
            report["actualElapsedSec"] = time.monotonic() - active_started
            watch.poll()
            final_age = time.monotonic() - watch.last_seen
            final_elapsed = watch.last["elapsedSec"]
            stop_process(ambient)
            ambient = None
            stop_requested = True
            stop_process(process, signal.SIGINT, timeout=15)
            with open(args.telemetry_jsonl) as source:
                ticks = [json.loads(line) for line in source if line.strip()]
            report["rawTelemetryTicks"] = [sample for sample in ticks if start_elapsed <= sample["elapsedSec"] <= final_elapsed]
            report.update(telemetry_summary(report["rawTelemetryTicks"], start_elapsed, args.duration_sec,
                                           args.status_interval, final_age, args.mode, args.homepod_device_id))
        except (Exception, KeyboardInterrupt) as error:
            report["executionFailures"].append(f"{type(error).__name__}: {error}")
            if active_started is not None:
                report["actualElapsedSec"] = time.monotonic() - active_started
        finally:
            for child, first_signal in ((ambient, signal.SIGTERM), (process, signal.SIGINT)):
                try:
                    stop_process(child, first_signal)
                except Exception as error:
                    report["executionFailures"].append(f"cleanup: {error}")
            report["airsyncCleanExitCode"] = process.returncode if process is not None else None
            if not stop_requested:
                report["executionFailures"].append("normal soak shutdown was not reached")
            signal.signal(signal.SIGTERM, previous_term)
    residuals = [value for cp in report["checkpoints"] for value in cp["signedErrorMsList"]]
    homepod_submits = [value for cp in report["checkpoints"] for value in cp["homepodSubmitMsList"]]
    pairs = [(cp["elapsedSeconds"] / 3600, cp["signedErrorP50Ms"]) for cp in report["checkpoints"]]
    drift = None
    if len(pairs) >= 2:
        xs, ys = zip(*pairs)
        x_mean, y_mean = statistics.mean(xs), statistics.mean(ys)
        denominator = sum((x - x_mean) ** 2 for x in xs)
        if denominator > 0:
            drift = sum((x - x_mean) * (y - y_mean) for x, y in pairs) / denominator
    report["overallAcousticSummary"] = {
        "method": ACOUSTIC_METHOD, "checkpointCount": len(report["checkpoints"]),
        "totalDualPeakTrials": len(residuals), "signedErrorP50Ms": percentile(residuals, .5),
        "residualAbsP50Ms": percentile([abs(value) for value in residuals], .5),
        "residualAbsP95Ms": percentile([abs(value) for value in residuals], .95),
        "residualAbsMaxMs": max((abs(value) for value in residuals), default=None),
        "homepodSubmitP50Ms": percentile(homepod_submits, .5),
        "estimatedDriftSlopeMsPerHour": drift,
        "driftEstimateIsDescriptive": True,
    }
    report["status"] = "COMPLETED"
    report["finishedAtISO8601"] = datetime.now(timezone.utc).isoformat()
    report["validationFailures"] = validation_failures(report)
    report["validationPassed"] = not report["validationFailures"]
    write_report(args.out_json, report)
    print(json.dumps({"validationPassed": report["validationPassed"], "validationFailures": report["validationFailures"],
                      "overallAcousticSummary": report["overallAcousticSummary"]}, indent=2), flush=True)
    return 0 if report["validationPassed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
