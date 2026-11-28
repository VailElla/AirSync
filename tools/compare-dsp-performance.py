#!/usr/bin/env python3
"""Interleaved, same-host Release comparison. No audio hardware or microphone is opened."""
import argparse
import json
import math
import platform
import resource
import statistics
import subprocess
import tempfile
import time
from pathlib import Path


def percentile(values, fraction):
    ordered = sorted(values)
    position = (len(ordered) - 1) * fraction
    low = math.floor(position)
    high = math.ceil(position)
    return ordered[low] + (ordered[high] - ordered[low]) * (position - low)


def run(binary, directory, name):
    evidence = directory / f"{name}.json"
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    started = time.perf_counter()
    result = subprocess.run([str(binary), "--simulate-60m", "--json-out", str(evidence)],
                            text=True, capture_output=True, timeout=120, check=True)
    wall = time.perf_counter() - started
    after = resource.getrusage(resource.RUSAGE_CHILDREN)
    cpu = after.ru_utime + after.ru_stime - before.ru_utime - before.ru_stime
    report = json.loads(evidence.read_text())
    assert report["evidenceTag"] == "SIMULATED", report
    assert report["underruns"] == 0 and report["overruns"] == 0, report
    assert report["halDriftBypassVerified"] and report["disconnectReconnectCyclesPassed"] == 12, report
    assert math.isfinite(report["fillErrorP95Ms"]) and report["fillErrorP95Ms"] <= 5, report
    return {"wallSeconds": wall, "cpuSeconds": cpu, "simulation": report}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--runs", type=int, default=7)
    parser.add_argument("--baseline-sha", required=True)
    parser.add_argument("--candidate-sha", required=True)
    args = parser.parse_args()
    if args.runs < 5:
        parser.error("at least five measured runs per binary are required")
    samples = {"baseline": [], "candidate": []}
    binaries = {"baseline": args.baseline.resolve(), "candidate": args.candidate.resolve()}
    with tempfile.TemporaryDirectory(prefix="airsync-perf-") as temporary:
        directory = Path(temporary)
        for name, binary in binaries.items():
            run(binary, directory, f"warmup-{name}")
        for index in range(args.runs):
            # Alternate the first runner to reduce warm-cache and host-load bias.
            order = ("baseline", "candidate") if index % 2 == 0 else ("candidate", "baseline")
            for name in order:
                samples[name].append(run(binaries[name], directory, f"{name}-{index}"))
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
    # CI noise is explicit; this is a regression guard, not proof of hardware realtime deadlines.
    cpu_ok = metrics["cpuSeconds"]["pairedMedianRatio"] <= 1.10
    wall_ok = metrics["wallSeconds"]["pairedMedianRatio"] <= 1.15
    reference = samples["baseline"][0]["simulation"]
    accuracy_ok = all(trial["simulation"]["fillErrorP95Ms"] <= reference["fillErrorP95Ms"] + .001
                      for trial in samples["candidate"])
    report = {
        "evidenceTag": "SIMULATED", "environment": platform.platform(),
        "baselineSHA": args.baseline_sha, "candidateSHA": args.candidate_sha,
        "measuredRunsPerBinary": args.runs, "warmupRunsPerBinary": 1,
        "metrics": metrics, "samples": samples,
        "limits": {"cpuMedianRatio": 1.10, "wallMedianRatio": 1.15, "fillP95DeltaMs": .001},
        "passed": cpu_ok and wall_ok and accuracy_ok,
        "notMeasured": ["HomePod acoustic synchronization", "live HAL/AX route-switch latency",
                        "hardware callback deadlines", "power usage", "physical sleep/reconnect"],
    }
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps({key: value for key, value in report.items() if key != "samples"}, indent=2))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
