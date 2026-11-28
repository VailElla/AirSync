#!/usr/bin/env python3
"""Interleaved same-host Release comparison on identical legacy workloads.

The historical binary uses one-sided legacy jitter. The candidate explicitly uses
that same workload for timing; a separate bipolar run verifies corrected jitter.
No audio hardware or microphone is opened.
"""
import argparse
import hashlib
import json
import math
import os
import platform
import resource
import statistics
import subprocess
import tempfile
import time
from pathlib import Path


def finite(value):
    return isinstance(value, (float, int)) and not isinstance(value, bool) and math.isfinite(value)


def validate_simulation(report, jitter_mode, historical=False):
    expected = {"evidenceTag": "SIMULATED", "simulatedDurationSeconds": 3600,
                "sampleRate": 48000, "clockDriftPPM": 50, "targetDelayMs": 25,
                "underruns": 0, "overruns": 0, "disconnectReconnectCyclesPassed": 12}
    for key, value in expected.items():
        if key not in report or type(report[key]) is bool or report[key] != value:
            raise ValueError(f"invalid simulation workload/result {key}: {report.get(key)!r}")
    if report.get("halDriftBypassVerified") is not True:
        raise ValueError("HAL drift bypass was not verified")
    for key in ("fillErrorP50Ms", "fillErrorP95Ms", "fillErrorMaxMs", "maxAppliedPitchShiftPPM", "steadyStatePitchShiftPPM"):
        if not finite(report.get(key)):
            raise ValueError(f"missing/non-finite simulation metric: {key}")
    if not 0 <= report["fillErrorP50Ms"] <= report["fillErrorP95Ms"] <= report["fillErrorMaxMs"]:
        raise ValueError("invalid ordered fill-error statistics")
    if report["fillErrorP95Ms"] > 5 or not 0 <= report["maxAppliedPitchShiftPPM"] <= 500.001:
        raise ValueError("simulation exceeds synchronization/correction limits")
    if historical:
        if jitter_mode != "legacy":
            raise ValueError("historical binary only defines the legacy workload")
        return
    if report.get("jitterMode") != jitter_mode:
        raise ValueError("candidate did not execute the requested jitter workload")
    for prefix, bound in (("consumer", .15), ("producer", .05)):
        low, high = report.get(prefix + "JitterMinMs"), report.get(prefix + "JitterMaxMs")
        if not finite(low) or not finite(high) or not -bound - 1e-9 <= low <= high <= bound + 1e-9:
            raise ValueError("invalid measured jitter bounds")
        if low >= -.9 * bound:
            raise ValueError("jitter did not exercise its negative range")
        if jitter_mode == "legacy" and high > 1e-9:
            raise ValueError("legacy benchmark unexpectedly used positive jitter")
        if jitter_mode == "bipolar" and high <= .9 * bound:
            raise ValueError("bipolar simulation did not exercise positive jitter")


def percentile(values, fraction):
    ordered = sorted(values)
    position = (len(ordered) - 1) * fraction
    low, high = math.floor(position), math.ceil(position)
    return ordered[low] + (ordered[high] - ordered[low]) * (position - low)


def run(binary, directory, name, jitter_mode="legacy", historical=False):
    evidence = directory / f"{name}.json"
    command = [str(binary), "--simulate-60m", "--json-out", str(evidence)]
    if not historical:
        command += ["--simulation-jitter", jitter_mode]
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    started = time.perf_counter()
    subprocess.run(command, text=True, capture_output=True, timeout=120, check=True)
    wall = time.perf_counter() - started
    after = resource.getrusage(resource.RUSAGE_CHILDREN)
    cpu = after.ru_utime + after.ru_stime - before.ru_utime - before.ru_stime
    if not finite(wall) or not finite(cpu) or wall <= 0 or cpu <= 0:
        raise ValueError("missing or invalid process timing")
    report = json.loads(evidence.read_text())
    validate_simulation(report, jitter_mode, historical=historical)
    return {"wallSeconds": wall, "cpuSeconds": cpu, "simulation": report}


def package_root(binary):
    for directory in binary.resolve().parents:
        if (directory / "Package.swift").is_file():
            return directory
    raise ValueError(f"cannot locate Swift package for {binary}")


def validate_callback(report):
    expected = {"evidenceTag": "SIMULATED_CALLBACK", "workloadID": "p1b-callback-v1",
                "sampleRate": 48000, "clockDriftPPM": 9.18, "producerFrames": 128,
                "consumerFrames": 512, "initialDelayMs": 300, "gain": .8,
                "consumerBlocks": 60000, "consumerCallbacks": 60000,
                "scheduledProducerCallbacks": 240002, "producerCallbacks": 240002,
                "nonSilentProducerCallbacks": 240002, "underruns": 0, "overruns": 0}
    for key, value in expected.items():
        if key not in report or type(report[key]) is bool or report[key] != value:
            raise ValueError(f"invalid callback workload/result {key}: {report.get(key)!r}")
    for key in ("wallSeconds", "cpuSeconds", "outputChecksum", "tailRMS", "maximumStereoError",
                "finalFillMs", "finalCorrectionPPM"):
        if not finite(report.get(key)):
            raise ValueError(f"missing/non-finite callback metric: {key}")
    if report["wallSeconds"] <= 0 or report["cpuSeconds"] <= 0:
        raise ValueError("callback loop timing is missing or invalid")
    if not .05 < report["tailRMS"] < .09 or not 0 <= report["maximumStereoError"] <= 1e-7:
        raise ValueError("callback rendered signal is silent, corrupt or asymmetric")
    if abs(report["finalFillMs"] - 25) >= 1 or abs(report["finalCorrectionPPM"]) > 500.001:
        raise ValueError("callback synchronization is outside the requested limits")


def parse_callback_output(output):
    prefix = "AIRSYNC_RT_BENCHMARK="
    lines = [line[len(prefix):] for line in output.splitlines() if line.startswith(prefix)]
    if len(lines) != 1:
        raise ValueError("callback XCTest did not emit exactly one completed benchmark result")
    report = json.loads(lines[0])
    validate_callback(report)
    return report


def run_callback(package):
    # The measured values come from getrusage/DispatchTime *inside* the callback loop.
    # SwiftPM launch, XCTest startup, context/buffer allocation and warmup are excluded.
    result = subprocess.run(
        ["swift", "test", "--package-path", str(package), "-c", "release", "--skip-build",
         "--filter", "RTCallbackBenchmarkTests/testP1BCallbackWorkload"],
        env={**os.environ, "AIRSYNC_RUN_RT_BENCHMARK": "1"},
        text=True, capture_output=True, timeout=180, check=True)
    return parse_callback_output(result.stdout + "\n" + result.stderr)


def timing_metrics(samples):
    metrics = {}
    for metric in ("wallSeconds", "cpuSeconds"):
        base = [trial[metric] for trial in samples["baseline"]]
        candidate = [trial[metric] for trial in samples["candidate"]]
        ratios = [new / old for old, new in zip(base, candidate)]
        metrics[metric] = {
            "baselineMedian": statistics.median(base), "candidateMedian": statistics.median(candidate),
            "baselineP95": percentile(base, .95), "candidateP95": percentile(candidate, .95),
            "pairedMedianRatio": statistics.median(ratios), "pairedRatios": ratios,
        }
    return metrics


def timing_passed(metrics):
    return (metrics["cpuSeconds"]["pairedMedianRatio"] <= 1.10
            and metrics["wallSeconds"]["pairedMedianRatio"] <= 1.15)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--runs", type=int, default=7)
    parser.add_argument("--baseline-sha", required=True)
    parser.add_argument("--candidate-sha", required=True)
    args = parser.parse_args()
    if not 7 <= args.runs <= 100:
        parser.error("seven to one hundred measured runs per binary are required")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps({"passed": False, "status": "RUNNING"}) + "\n")
    samples = {"baseline": [], "candidate": []}
    callback_samples = {"baseline": [], "candidate": []}
    binaries = {"baseline": args.baseline.resolve(), "candidate": args.candidate.resolve()}
    packages = {name: package_root(binary) for name, binary in binaries.items()}
    callback_hashes = {name: hashlib.sha256((package / "Tests/AirSyncCoreTests/RTCallbackBenchmarkTests.swift").read_bytes()).hexdigest()
                       for name, package in packages.items()}
    if len(set(callback_hashes.values())) != 1:
        raise ValueError("historical and candidate callback workloads must use the exact same XCTest file")
    with tempfile.TemporaryDirectory(prefix="airsync-perf-") as temporary:
        directory = Path(temporary)
        for name, binary in binaries.items():
            run(binary, directory, f"warmup-{name}", historical=name == "baseline")
        for index in range(args.runs):
            order = ("baseline", "candidate") if index % 2 == 0 else ("candidate", "baseline")
            for name in order:
                samples[name].append(run(binaries[name], directory, f"{name}-{index}", historical=name == "baseline"))
        # Never mix the corrected workload into the historical timing comparison.
        bipolar = run(binaries["candidate"], directory, "candidate-bipolar", jitter_mode="bipolar")
    for index in range(args.runs):
        order = ("baseline", "candidate") if index % 2 == 0 else ("candidate", "baseline")
        for name in order:
            callback_samples[name].append(run_callback(packages[name]))
    metrics = timing_metrics(samples)
    callback_metrics = timing_metrics(callback_samples)
    reference = samples["baseline"][0]["simulation"]
    accuracy_ok = all(trial["simulation"]["fillErrorP95Ms"] <= reference["fillErrorP95Ms"] + .001
                      for trial in samples["candidate"])
    callback_accuracy_ok = all(
        abs(new["outputChecksum"] - old["outputChecksum"]) <= 1e-4
        and abs(new["tailRMS"] - old["tailRMS"]) <= 1e-6
        and abs(new["finalFillMs"] - old["finalFillMs"]) <= .001
        for old, new in zip(callback_samples["baseline"], callback_samples["candidate"]))
    report = {
        "evidenceTag": "SIMULATED", "environment": platform.platform(),
        "baselineSHA": args.baseline_sha, "candidateSHA": args.candidate_sha,
        "measuredRunsPerBinary": args.runs, "warmupRunsPerBinary": 1,
        "comparisonWorkload": {"jitterMode": "legacy", "consumerJitterBoundsMs": [-.15, 0],
                               "producerJitterBoundsMs": [-.05, 0],
                               "historicalJitterLabelWasIncorrect": True},
        "metrics": metrics, "samples": samples, "separateBipolarVerification": bipolar,
        "callbackPerformance": {
            "evidenceTag": "SIMULATED_CALLBACK", "workloadID": "p1b-callback-v1",
            "sharedTestSHA256": callback_hashes["candidate"], "measuredRunsPerBinary": args.runs,
            "warmupBlocksPerRun": 4096, "metrics": callback_metrics, "samples": callback_samples,
            "timedRegion": "production P1-B producer/consumer IOProcs with preallocated stereo ABLs and synthetic host timestamps",
            "covered": ["RT active gates", "tap extraction/peak/copy", "ring reservation/write/read",
                        "PI drift controller", "cubic ASRC", "fractional delay", "gain smoothing", "output copy"],
            "sameRenderedSignal": callback_accuracy_ok,
            "passed": timing_passed(callback_metrics) and callback_accuracy_ok,
        },
        "limits": {"cpuMedianRatio": 1.10, "wallMedianRatio": 1.15, "fillP95DeltaMs": .001},
        "passed": timing_passed(metrics) and accuracy_ok and timing_passed(callback_metrics) and callback_accuracy_ok,
        "interpretation": "Passing means within the stated CI regression bounds, not proof of zero performance change.",
        "notMeasured": ["HomePod acoustic synchronization", "live HAL/AX route-switch latency",
                        "concurrent driver scheduling/real-time deadlines", "power usage", "physical sleep/reconnect"],
    }
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2, allow_nan=False) + "\n")
    print(json.dumps({key: value for key, value in report.items() if key != "samples"}, indent=2))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
