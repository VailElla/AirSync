import copy
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, ROOT / "tools" / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


DRIVER = load("soak_driver", "soak-driver.py")
PERFORMANCE = load("compare_dsp", "compare-dsp-performance.py")


def tick(elapsed):
    return {"elapsedSec": elapsed, "receiverDeviceID": "aabbccddeeff", "receiverName": "Selected HomePod",
            "routeConfirmation": "bonjourAndNativePicker", "telemetry": {
        "state": "active", "mode": "p1DecoupledRing", "homepodUID": "hp", "localUID": "local",
        "sampleRate": 48000, "homepodSampleRate": 48000, "homepodStreamLatencyFrames": 15600,
        "baseDelayMs": 300, "manualTrimMs": 0, "targetLocalDelayMs": 300, "activeLocalDelayMs": 300,
        "targetHomePodDelayMs": 0, "activeHomePodDelayMs": 0, "peakDBFS": -20, "ringFillMs": 25,
        "driftCorrectionPPM": 50, "tapCallbacks": 100 + elapsed * 100,
        "outputCallbacks": 100 + elapsed * 80, "nonSilentCallbacks": 99 + elapsed * 99,
        "underruns": 0, "overruns": 0, "suspectedTCCDenied": False,
        "primaryVolume": .2, "localVolume": .2, "primaryMuted": False, "localMuted": False,
    }}


def acoustic_reports(residual=1.5, reps=5):
    return [{"targetDeviceUID": "hp", "inputDeviceUID": "mic", "targetSampleRate": 48000,
             "inputSampleRate": 48000, "maxPeaks": DRIVER.PROBE_MAX_PEAKS, "minSeparationMs": 5,
             "probeOffsetMs": offset, "chirpDurationMs": 120,
             "trials": [{"trial": index + 1, "peakCount": 2, "peaksSNR": [20, 30], "peaksMagnitude": [.1, .2],
                         "peaksMsFromSubmit": [100, 100 + abs(offset + residual)]} for index in range(reps)]}
            for offset in DRIVER.OFFSETS]


class TelemetryEvidenceTests(unittest.TestCase):
    def summarize(self, ticks=None, final_age=1):
        return DRIVER.telemetry_summary(ticks or [tick(value) for value in range(0, 101, 5)], 0, 100, 5, final_age)

    def test_complete_interval_passes(self):
        result = self.summarize()
        self.assertTrue(result["telemetryCoverageVerified"])
        self.assertEqual(result["totalTapCallbacks"], 10000)
        self.assertEqual(result["totalOutputCallbacks"], 8000)

    def test_stale_or_short_telemetry_cannot_verify_long_soak(self):
        for readings in ([tick(0), tick(5)], [tick(0), tick(100)]):
            with self.assertRaises(ValueError):
                self.summarize(readings)
        with self.assertRaises(ValueError):
            self.summarize(final_age=20)

    def test_missing_counters_are_not_zero(self):
        for field in DRIVER.COUNTERS:
            readings = [tick(value) for value in range(0, 101, 5)]
            del readings[5]["telemetry"][field]
            with self.assertRaisesRegex(ValueError, "counter"):
                self.summarize(readings)

    def test_gaps_counter_resets_stopped_callbacks_and_route_changes_fail(self):
        for field, value in (("state", "fallbackLocalOnly"), ("homepodUID", "other-homepod"),
                             ("localUID", "other-speaker"), ("sampleRate", 44100),
                             ("tapCallbacks", 0), ("outputCallbacks", 0), ("underruns", 1),
                             ("suspectedTCCDenied", True)):
            readings = [tick(value) for value in range(0, 101, 5)]
            readings[5]["telemetry"][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.summarize(readings)
        readings = [tick(value) for value in range(0, 101, 5)]
        readings[5]["telemetry"]["outputCallbacks"] = readings[4]["telemetry"]["outputCallbacks"]
        with self.assertRaisesRegex(ValueError, "stopped advancing"):
            self.summarize(readings)

    def test_malformed_timestamp_is_not_silently_skipped(self):
        readings = [tick(value) for value in range(0, 101, 5)]
        readings.insert(2, {"elapsedSec": float("nan"), "telemetry": {}})
        with self.assertRaisesRegex(ValueError, "malformed"):
            self.summarize(readings)

    def test_partial_jsonl_tail_does_not_replace_last_complete_tick(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "telemetry.jsonl"
            path.write_text(json.dumps(tick(5)) + "\n{\"elapsedSec\":")
            self.assertEqual(DRIVER.read_last_jsonl_tick(path)["elapsedSec"], 5)
            path.write_text(json.dumps(tick(5)) + "\ninvalid-complete-line\n")
            with self.assertRaises(json.JSONDecodeError):
                DRIVER.read_last_jsonl_tick(path)


class AcousticEvidenceTests(unittest.TestCase):
    def test_positive_negative_and_crossing_solutions(self):
        for residual in (2.5, -2.5, -240, -105):
            solved = DRIVER.solve_probe_triplet([abs(residual + offset) for offset in DRIVER.OFFSETS])
            self.assertEqual(solved["signedResidualsMs"], [residual] * 3)

    def test_single_offset_160ms_alias_and_stationary_echo_rejected(self):
        # Single +80ms mistakenly reported both true residual=0 and residual=-160 as zero.
        self.assertEqual(abs(-160 + 80) - 80, 0)
        with self.assertRaises(ValueError):
            DRIVER.solve_probe_triplet([80, 40, 80])
        with self.assertRaises(ValueError):
            DRIVER.solve_probe_triplet([80, 80, 80])
        with self.assertRaises(ValueError):
            DRIVER.solve_probe_triplet([20, 20, 20])

    def test_third_offset_is_required_for_every_regime(self):
        with self.assertRaises(ValueError):
            DRIVER.solve_probe_triplet([80, 120, 190])
        with self.assertRaises(ValueError):
            DRIVER.solve_probe_triplet([80, 120])

    def test_complete_checkpoint_retains_all_measurements(self):
        checkpoint = DRIVER.analyze_checkpoint(acoustic_reports(), 5, "hp")
        self.assertEqual(checkpoint["totalTrials"], 15)
        self.assertEqual(checkpoint["signedErrorMsList"], [1.5] * 15)
        self.assertEqual(checkpoint["residualAbsP95Ms"], 1.5)
        self.assertEqual(len(checkpoint["rawProbeReports"]), 3)

    def test_stronger_late_reflection_needs_reverse_and_cannot_hide_12ms_error(self):
        reports = acoustic_reports(reps=2)
        for report in reports:
            for trial in report["trials"]:
                offset = report["probeOffsetMs"]
                trial.update(peakCount=3, peaksMsFromSubmit=[350, 338 + offset, 350 + offset],
                             peaksSNR=[50, 20, 40], peaksMagnitude=[1, .4, .8])
        with self.assertRaises(DRIVER.ReverseProbeRequired):
            DRIVER.analyze_checkpoint(reports, 2, "hp")
        reverse = copy.deepcopy(reports[0])
        reverse["probeOffsetMs"] = DRIVER.REVERSE_OFFSET
        for trial in reverse["trials"]:
            trial.update(peaksMsFromSubmit=[258, 270, 350], peaksMagnitude=[.4, .8, 1])
        checkpoint = DRIVER.analyze_checkpoint(reports + [reverse], 2, "hp")
        self.assertEqual(checkpoint["signedErrorMsList"], [-12] * 8)
        self.assertEqual(checkpoint["residualAbsP95Ms"], 12)
        clipped = copy.deepcopy(reverse)
        clipped["probeOffsetMs"] = -35
        for trial in clipped["trials"]:
            trial.update(peaksMsFromSubmit=[303, 315, 350])
        self.assertEqual(DRIVER.analyze_checkpoint(reports + [clipped], 2, "hp")["signedErrorMsList"], [-12] * 8)
        for trial in reverse["trials"]:
            trial.update(peakCount=4, peaksMsFromSubmit=[258, 270, 338, 350],
                         peaksMagnitude=[.4, .8, .6, 1], peaksSNR=[20, 40, 30, 50])
        with self.assertRaisesRegex(ValueError, "competing paths remain"):
            DRIVER.analyze_checkpoint(reports + [reverse], 2, "hp")

    def test_old_two_peak_capture_cannot_be_revalidated_as_direct_sound(self):
        reports = acoustic_reports()
        reports[0]["maxPeaks"] = 2
        with self.assertRaisesRegex(ValueError, "multi-peak"):
            DRIVER.analyze_checkpoint(reports, 5, "hp")

    def test_no_averaging_away_a_bad_residual(self):
        # Pair's average is +5ms, but one actual inferred arrival is +9ms.
        reports = acoustic_reports(5)
        for trial in reports[0]["trials"]:
            trial["peaksMsFromSubmit"][1] += 4
        for trial in reports[1]["trials"]:
            trial["peaksMsFromSubmit"][1] -= 4
        checkpoint = DRIVER.analyze_checkpoint(reports, 5, "hp")
        self.assertEqual(checkpoint["residualAbsP95Ms"], 9)

    def test_partial_duplicate_low_snr_or_wrong_device_trials_fail(self):
        bad_reports = []
        reports = acoustic_reports(); reports[0]["trials"].pop(); bad_reports.append(reports)
        reports = acoustic_reports(); reports[0]["trials"][1]["trial"] = 1; bad_reports.append(reports)
        reports = acoustic_reports(); reports[1]["trials"][0]["peaksSNR"][0] = 1; bad_reports.append(reports)
        reports = acoustic_reports(); reports[1]["targetDeviceUID"] = "another-homepod"; bad_reports.append(reports)
        reports = acoustic_reports(); reports[1]["inputDeviceUID"] = "another-mic"; bad_reports.append(reports)
        reports = acoustic_reports(); reports[0]["trials"][0]["peaksMsFromSubmit"][1] = float("nan"); bad_reports.append(reports)
        for reports in bad_reports:
            with self.assertRaises(ValueError):
                DRIVER.analyze_checkpoint(reports, 5, "hp")


class SoakEvidenceGateTests(unittest.TestCase):
    def report(self, reverse=False):
        ticks = [tick(value) for value in range(0, 101, 5)]
        by_time = {reading["elapsedSec"]: reading for reading in ticks}
        checkpoints = []
        offsets = [*DRIVER.OFFSETS, -35] if reverse else DRIVER.OFFSETS
        for start in (0, 55 if reverse else 60):
            phases = []
            for index, offset in enumerate(offsets):
                command, ack, completed = start + index * 10, start + index * 10 + 5, start + index * 10 + 10
                for at in (ack, completed):
                    by_time[at]["telemetry"].update({"manualTrimMs": offset, "targetLocalDelayMs": 300 + offset,
                                                   "activeLocalDelayMs": 300 + offset})
                phases.append({"probeOffsetMs": offset, "commandAfterElapsedSec": command,
                               "ackElapsedSec": ack, "completedElapsedSec": completed, "measuredDurationSec": 1.5,
                               "rawTelemetryTicks": [by_time[ack], by_time[completed]]})
            reports = acoustic_reports(reps=1)
            if reverse:
                for capture in reports:
                    trial = capture["trials"][0]
                    trial["peaksMsFromSubmit"].append(trial["peaksMsFromSubmit"][1] + 12)
                    trial.update(peakCount=3, peaksMagnitude=[1, .4, .8], peaksSNR=[50, 20, 40])
                witness = copy.deepcopy(reports[0])
                witness["probeOffsetMs"] = offsets[-1]
                witness["trials"][0]["peaksMsFromSubmit"] = [66.5, 78.5, 100]
                reports.append(witness)
            checkpoint = DRIVER.analyze_checkpoint(reports, 1, "hp")
            checkpoint.update({"baselineTick": by_time[start], "restoredTick": by_time[start + 10 * len(offsets) + 5],
                               "probePhases": phases})
            checkpoints.append(checkpoint)
        result = DRIVER.telemetry_summary(ticks, 0, 100, 5, 1, "p1-ring", "aabbccddeeff")
        result.update({"airsyncCleanExitCode": 0, "actualElapsedSec": 101, "requestedDurationSec": 100,
                       "expectedProbeCheckpoints": 2, "mode": "p1-ring", "trimMs": 0, "probeReps": 1,
                       "requestedReceiverDeviceID": "aabbccddeeff", "telemetryStartElapsedSec": 0,
                       "statusIntervalSec": 5, "rawTelemetryTicks": ticks,
                       "checkpoints": checkpoints,
                       "overallAcousticSummary": {"residualAbsP95Ms": 1.5}})
        return result

    def test_complete_measurements_pass(self):
        self.assertEqual(DRIVER.validation_failures(self.report()), [])

    def test_reverse_witness_requires_matching_raw_phase_and_rendered_delay(self):
        report = self.report(reverse=True)
        self.assertEqual(DRIVER.validation_failures(report), [])
        checkpoint = report["checkpoints"][0]
        checkpoint["probePhases"][-1]["probeOffsetMs"] = -80
        self.assertTrue(DRIVER.validation_failures(report))
        report = self.report(reverse=True)
        report["checkpoints"][0]["rawProbeReports"].pop()
        self.assertTrue(DRIVER.validation_failures(report))

    def test_empty_short_missing_or_stale_evidence_fails(self):
        self.assertTrue(DRIVER.validation_failures({}))
        for field in ("telemetryCoverageVerified", "totalOutputCallbacks", "finalUnderruns", "finalOverruns"):
            report = self.report(); del report[field]
            self.assertTrue(DRIVER.validation_failures(report))
        report = self.report(); report["actualElapsedSec"] = 10
        self.assertIn("requested duration was not completed", DRIVER.validation_failures(report))

    def test_forged_summary_or_removed_raw_trials_cannot_pass(self):
        report = self.report(); report["overallAcousticSummary"]["residualAbsP95Ms"] = 0
        self.assertTrue(DRIVER.validation_failures(report))
        report = self.report(); del report["checkpoints"][0]["rawProbeReports"]
        self.assertTrue(DRIVER.validation_failures(report))
        report = self.report(); report["checkpoints"][0]["validDualPeakTrials"] = 0
        self.assertTrue(DRIVER.validation_failures(report))

    def test_muted_zero_volume_or_missing_hardware_state_cannot_pass(self):
        for key, value in (("primaryMuted", True), ("localMuted", True), ("primaryVolume", 0),
                           ("localVolume", 0), ("primaryVolume", float("nan"))):
            report = self.report()
            for reading in report["rawTelemetryTicks"]:
                reading["telemetry"][key] = value
            with self.subTest(key=key):
                self.assertTrue(DRIVER.validation_failures(report))
        report = self.report(); del report["rawTelemetryTicks"][5]["telemetry"]["localMuted"]
        self.assertTrue(DRIVER.validation_failures(report))

    def test_manual_and_named_receiver_proofs_must_remain_stable(self):
        for proof in ("bonjourAndUserConfirmation", "bonjourAndNamedHALOutput", "bonjourAndSystemReceiverID"):
            report = self.report()
            for reading in report["rawTelemetryTicks"]:
                reading["routeConfirmation"] = proof
            self.assertEqual(DRIVER.validation_failures(report), [])
            report["rawTelemetryTicks"][-1]["routeConfirmation"] = "bonjourAndNativePicker"
            self.assertTrue(DRIVER.validation_failures(report))

    def test_wrong_route_mode_or_physical_receiver_cannot_pass(self):
        report = self.report()
        for reading in report["rawTelemetryTicks"]:
            reading["telemetry"]["mode"] = "p2MutedFanOut"
        self.assertTrue(DRIVER.validation_failures(report))
        for key, value in (("receiverDeviceID", "other-receiver"), ("routeConfirmation", "genericHALUIDOnly")):
            report = self.report()
            for reading in report["rawTelemetryTicks"]:
                reading[key] = value
            self.assertTrue(DRIVER.validation_failures(report))

    def test_mid_phase_offset_change_and_restore_is_detected_from_raw_stream(self):
        report = self.report()
        # Insert a record between acknowledged phase endpoints. The final state is
        # restored, so checking only the initial/final acknowledgement would pass.
        middle = tick(7)
        middle["telemetry"].update({"manualTrimMs": 400, "targetLocalDelayMs": 700, "activeLocalDelayMs": 700})
        report["rawTelemetryTicks"].insert(2, middle)
        report.update(DRIVER.telemetry_summary(report["rawTelemetryTicks"], 0, 100, 5, 1))
        self.assertTrue(DRIVER.validation_failures(report))
        # Supplying the omitted intermediate tick as phase evidence still fails.
        report["checkpoints"][0]["probePhases"][0]["rawTelemetryTicks"].insert(1, middle)
        self.assertTrue(DRIVER.validation_failures(report))

    def test_unscheduled_trim_between_checkpoints_and_incomplete_phases_fail(self):
        report = self.report()
        report["rawTelemetryTicks"][9]["telemetry"].update({"manualTrimMs": 80, "targetLocalDelayMs": 380,
                                                         "activeLocalDelayMs": 380})
        self.assertTrue(DRIVER.validation_failures(report))
        report = self.report(); del report["checkpoints"][0]["probePhases"]
        self.assertTrue(DRIVER.validation_failures(report))
        report = self.report(); report["checkpoints"][0]["probePhases"][0]["measuredDurationSec"] = .1
        self.assertTrue(DRIVER.validation_failures(report))
        report = self.report(); report["probeReps"] = 5
        self.assertTrue(DRIVER.validation_failures(report))

    def test_wrong_active_delay_between_checkpoints_cannot_pass(self):
        report = self.report()
        for reading in report["rawTelemetryTicks"]:
            if reading["elapsedSec"] in (45, 50):
                reading["telemetry"]["activeLocalDelayMs"] = 700
        self.assertTrue(DRIVER.validation_failures(report))

    def test_negative_chirp_arrival_times_cannot_verify_real_acoustic_output(self):
        report = self.report()
        for checkpoint in report["checkpoints"]:
            for probe in checkpoint["rawProbeReports"]:
                for trial in probe["trials"]:
                    trial["peaksMsFromSubmit"] = [value - 1000 for value in trial["peaksMsFromSubmit"]]
        self.assertTrue(DRIVER.validation_failures(report))

    def test_watch_consumes_intermediate_ticks_and_rejects_phase_mutation(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "telemetry.jsonl"
            first, invalid, restored = tick(0), tick(1), tick(2)
            invalid["telemetry"].update({"manualTrimMs": 400, "targetLocalDelayMs": 700, "activeLocalDelayMs": 700})
            path.write_text("".join(json.dumps(reading) + "\n" for reading in (first, invalid, restored)))
            watch = DRIVER.TelemetryWatch(path, 1, "p1-ring", "AA:BB:CC:DD:EE:FF")
            watch.probe_state = (0, 300, tuple(first["telemetry"][key] for key in DRIVER.ROUTE_SIGNATURE))
            with self.assertRaisesRegex(ValueError, "offset/target/active"):
                watch.poll()

    def test_nonfinite_latency_silence_buffer_errors_and_failed_exit_fail(self):
        for value in (None, float("nan"), float("inf"), -1, 5.01):
            report = self.report(); report["overallAcousticSummary"]["residualAbsP95Ms"] = value
            self.assertTrue(DRIVER.validation_failures(report))
        for key, value in (("nonSilentRatio", 0), ("nonSilentRatio", float("nan")), ("finalUnderruns", 1),
                           ("finalOverruns", 1), ("airsyncCleanExitCode", 1), ("actualElapsedSec", float("nan"))):
            report = self.report(); report[key] = value
            self.assertTrue(DRIVER.validation_failures(report))


class PerformanceEvidenceTests(unittest.TestCase):
    def report(self, mode="legacy"):
        return {"evidenceTag": "SIMULATED", "simulatedDurationSeconds": 3600, "sampleRate": 48000,
                "clockDriftPPM": 50, "targetDelayMs": 25, "underruns": 0, "overruns": 0,
                "disconnectReconnectCyclesPassed": 12, "halDriftBypassVerified": True,
                "fillErrorP50Ms": .01, "fillErrorP95Ms": .03, "fillErrorMaxMs": .05,
                "maxAppliedPitchShiftPPM": 55, "steadyStatePitchShiftPPM": 50,
                "jitterMode": mode, "consumerJitterMinMs": -.14999, "producerJitterMinMs": -.04999,
                "consumerJitterMaxMs": -.00001 if mode == "legacy" else .14999,
                "producerJitterMaxMs": -.00001 if mode == "legacy" else .04999}

    def test_historical_and_candidate_legacy_and_separate_bipolar_workloads(self):
        historical = self.report(); del historical["jitterMode"]
        PERFORMANCE.validate_simulation(historical, "legacy", historical=True)
        PERFORMANCE.validate_simulation(self.report(), "legacy")
        PERFORMANCE.validate_simulation(self.report("bipolar"), "bipolar")

    def test_short_or_different_workload_cannot_claim_performance_improvement(self):
        for key, value in (("simulatedDurationSeconds", 60), ("sampleRate", 44100), ("clockDriftPPM", 0),
                           ("underruns", 1), ("overruns", 1), ("disconnectReconnectCyclesPassed", 0),
                           ("halDriftBypassVerified", False), ("fillErrorP95Ms", float("nan"))):
            report = self.report(); report[key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                PERFORMANCE.validate_simulation(report, "legacy")

    def test_one_sided_jitter_cannot_be_labeled_bipolar(self):
        report = self.report(); report["jitterMode"] = "bipolar"
        with self.assertRaises(ValueError):
            PERFORMANCE.validate_simulation(report, "bipolar")
        with self.assertRaises(ValueError):
            PERFORMANCE.validate_simulation(self.report("bipolar"), "legacy")

    def callback_report(self):
        return {"evidenceTag": "SIMULATED_CALLBACK", "workloadID": "p1b-callback-v1",
                "sampleRate": 48000, "clockDriftPPM": 9.18, "producerFrames": 128,
                "consumerFrames": 512, "initialDelayMs": 300, "gain": .8,
                "consumerBlocks": 60000, "consumerCallbacks": 60000,
                "scheduledProducerCallbacks": 240002, "producerCallbacks": 240002,
                "nonSilentProducerCallbacks": 240002, "underruns": 0, "overruns": 0,
                "wallSeconds": 1.0, "cpuSeconds": .99, "outputChecksum": 2.5,
                "tailRMS": .07, "maximumStereoError": 0, "finalFillMs": 25,
                "finalCorrectionPPM": 9.18}

    def test_callback_result_requires_complete_real_callback_execution(self):
        PERFORMANCE.validate_callback(self.callback_report())
        for key, value in (("consumerBlocks", 59999), ("producerCallbacks", 0),
                           ("nonSilentProducerCallbacks", 0), ("consumerCallbacks", 59999),
                           ("tailRMS", 0), ("maximumStereoError", .01), ("underruns", 1),
                           ("overruns", 1), ("outputChecksum", float("nan")), ("cpuSeconds", 0),
                           ("evidenceTag", "REAL_DEVICE"), ("gain", 0)):
            report = self.callback_report(); report[key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                PERFORMANCE.validate_callback(report)
        for key in self.callback_report():
            report = self.callback_report(); del report[key]
            with self.subTest(missing=key), self.assertRaises(ValueError):
                PERFORMANCE.validate_callback(report)

    def test_skipped_or_duplicate_callback_results_cannot_pass(self):
        line = "AIRSYNC_RT_BENCHMARK=" + json.dumps(self.callback_report())
        self.assertEqual(PERFORMANCE.parse_callback_output("Test Suite starting\n" + line + "\nTest passed\n"), self.callback_report())
        for output in ("Test skipped", line + "\n" + line, "AIRSYNC_RT_BENCHMARK={}"):
            with self.assertRaises(ValueError):
                PERFORMANCE.parse_callback_output(output)


if __name__ == "__main__":
    unittest.main()
