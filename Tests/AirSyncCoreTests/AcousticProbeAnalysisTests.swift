import XCTest
@testable import AirSyncCore

final class AcousticProbeAnalysisTests: XCTestCase {
    private let offsets = [75.0, 125.0, 170.0]

    func testFaintFirstArrivalCannotBeReplacedByALouderReflection() {
        let peaks = [0.01, 0.1, 0.12].enumerated().map { i, magnitude in
            CorrelationPeak(lagSamples: Double(i * 960), lagMs: Double(i * 20), magnitude: magnitude, snr: 40)
        }
        XCTAssertThrowsError(try AcousticProbeAnalysis.candidateGaps(peaks: peaks, templateFrames: 5760)) {
            guard case AcousticCalibrationError.weakTestSound = $0 else { return XCTFail("Expected weak reference") }
        }
    }

    func testFaintRepeatedChirpsFailEvenWithHighRelativeSNR() throws {
        for rate in [16_000.0, 48_000] {
            let chirp = AcousticCorrelator.generateLogChirp(sampleRate: rate, amplitude: 0.30)
            func capture(gain: Float) throws -> [Double] {
                let gap = Int(rate * 0.075)
                var pcm = [Float](repeating: 0, count: 2 * chirp.count + gap)
                for i in chirp.indices {
                    pcm[100 + i] += chirp[i] * gain
                    pcm[100 + gap + i] += chirp[i] * gain
                }
                let peaks = AcousticCorrelator.correlate(recording: pcm, template: chirp, sampleRate: rate,
                    maxPeaks: 4, minSeparationMs: 5, minSNR: 8)
                return try AcousticProbeAnalysis.candidateGaps(peaks: peaks, templateFrames: chirp.count)
            }
            XCTAssertThrowsError(try AcousticProbeAnalysis.measure(offsetMs: 75, burstsPerOffset: 2) { _ in
                try capture(gain: 0.0005)
            }) {
                guard case AcousticCalibrationError.weakTestSound = $0 else { return XCTFail("Unexpected error \($0)") }
            }
            let measurement = try AcousticProbeAnalysis.measure(offsetMs: 75, burstsPerOffset: 2) { attempt in
                try capture(gain: attempt == 1 ? 0.0005 : 0.005)
            }
            XCTAssertEqual(measurement.attempts, 3)
            XCTAssertTrue(measurement.gaps.contains { abs($0.ms - 75) < 0.1 && $0.votes == 2 })
        }
    }

    private func probes(_ groups: [[[Double]]]) throws -> [AcousticProbeAnalysis.Probe] {
        try zip(offsets, groups).map { offset, bursts in
            try AcousticProbeAnalysis.measure(offsetMs: offset, burstsPerOffset: 2) { bursts[$0 - 1] }
        }
    }

    func testSignedDelayAcrossAllArrivalOrdersIncludingSymmetricCrossing() throws {
        for residual in [-220.0, -150, -100, -90, -25, 0, 32] {
            let groups = offsets.map { offset in
                let gap = abs(residual + offset)
                return [[gap - 0.2], [gap + 0.2]]
            }
            let fit = try AcousticProbeAnalysis.solve(probes(groups))
            XCTAssertEqual(fit.residualMs, residual, accuracy: 0.01)
            XCTAssertEqual(fit.spreadMs, 0, accuracy: 0.01)
            XCTAssertEqual(fit.evidence.map(\.supportingBursts), [2, 2, 2])
        }
    }

    func testThirdOffsetMustConfirmEvenWhenFirstTwoAgree() throws {
        let groups = [[[87.0], [87]], [[137], [137]], [[208], [208]]]
        XCTAssertThrowsError(try AcousticProbeAnalysis.solve(probes(groups)))
    }

    func testStationaryEchoPatternAndAmbiguousMovingPathsAreRejected() throws {
        let reflections = [[77.0, 127, 172], [77, 127, 172]]
        XCTAssertThrowsError(try AcousticProbeAnalysis.solve(probes([reflections, reflections, reflections])))
        let groups = offsets.map { offset in [[offset + 12, offset + 32], [offset + 12, offset + 32]] }
        XCTAssertThrowsError(try AcousticProbeAnalysis.solve(probes(groups))) {
            guard case AcousticCalibrationError.ambiguousArrivals = $0 else { return XCTFail("Expected ambiguity") }
        }
    }

    func testOneBoundedRetryAndOneVotePerBurst() throws {
        for first in [nil, [], [240.0]] as [[Double]?] {
            var calls = 0
            let probe = try AcousticProbeAnalysis.measure(offsetMs: 75, burstsPerOffset: 2) { attempt in
                calls += 1
                return attempt == 1 ? first : [87.1]
            }
            XCTAssertEqual(calls, 3)
            XCTAssertEqual(probe.gaps, [.init(ms: 87.1, votes: 2)])
        }
        XCTAssertTrue(AcousticProbeAnalysis.consensus([[87, 87.1, 87.2], []], required: 2).isEmpty)
        var calls = 0
        XCTAssertThrowsError(try AcousticProbeAnalysis.measure(offsetMs: 75, burstsPerOffset: 2) { _ in
            calls += 1
            return nil
        }) { guard case AcousticCalibrationError.systemAudioMissing = $0 else { return XCTFail("Expected missing tap signal") } }
        XCTAssertEqual(calls, 3)
        XCTAssertThrowsError(try AcousticProbeAnalysis.measure(offsetMs: 75, burstsPerOffset: 2) { attempt in
            if attempt == 2 { throw AcousticCalibrationError.cancelled }
            return []
        }) { guard case AcousticCalibrationError.cancelled = $0 else { return XCTFail("Cancellation must propagate") } }
    }

    func testReverseMeasurementSeparatesParallelPathsFromRepeatedCalibration() throws {
        let initial = try probes([
            [[74.94, 80.36], [74.93, 80.35]],
            [[124.93, 130.35], [124.93, 130.35]],
            [[169.93, 175.35], [169.93, 175.35]],
        ])
        for trueResidual in [-0.07, 5.35] {
            var checks = 0
            let fit = try AcousticProbeAnalysis.solve(initial, canMeasure: { $0 >= -100 }) { offset in
                XCTAssertLessThan(offset + 5.35, 0)
                checks += 1
                return try AcousticProbeAnalysis.measure(offsetMs: offset, burstsPerOffset: 2) { _ in
                    [5.42, abs(offset + trueResidual)]
                }
            }
            XCTAssertEqual(checks, 1)
            XCTAssertEqual(fit.residualMs, trueResidual, accuracy: 0.01)
            XCTAssertEqual(fit.evidence.count, 4)
        }
        XCTAssertThrowsError(try AcousticProbeAnalysis.solve(initial, canMeasure: { _ in true }) { offset in
            try AcousticProbeAnalysis.measure(offsetMs: offset, burstsPerOffset: 2) { _ in
                [abs(offset - 0.07), abs(offset + 5.35)]
            }
        })
        XCTAssertThrowsError(try AcousticProbeAnalysis.solve(initial, canMeasure: { $0 >= 0 }) { _ in
            XCTFail("Never apply an unrealizable reverse delay"); throw AcousticCalibrationError.invalidConfiguration
        })
    }

    func testReverseCheckCanPutAnInitiallyEarlyLocalSpeakerLast() throws {
        let initial = try probes(offsets.map { offset in
            let gaps = [abs(offset - 240), abs(offset - 247)]
            return [gaps, gaps]
        })
        let fit = try AcousticProbeAnalysis.solve(initial, canMeasure: { _ in true }) { offset in
            XCTAssertGreaterThan(offset, 247)
            return try AcousticProbeAnalysis.measure(offsetMs: offset, burstsPerOffset: 2) { _ in [offset - 247] }
        }
        XCTAssertEqual(fit.residualMs, -247, accuracy: 0.01)
    }

    func testDirectSoundWithReflectionAtDifferentSpeakerLevels() throws {
        let rate = 16_000.0
        let chirp = AcousticCorrelator.generateLogChirp(sampleRate: rate, durationSeconds: 0.12)
        for (hpGain, macGain): (Float, Float) in [(1.0, 0.25), (0.25, 1.0), (0.75, 0.75)] {
            func measure(_ offset: Double) throws -> AcousticProbeAnalysis.Probe {
                try AcousticProbeAnalysis.measure(offsetMs: offset, burstsPerOffset: 2) { attempt in
                    let hp = 2500 + attempt * 11
                    let mac = hp + Int(((offset + 5.35) * rate / 1000).rounded())
                    var pcm = [Float](repeating: 0, count: 9000)
                    for i in chirp.indices {
                        pcm[hp + i] += hpGain * chirp[i]
                        pcm[mac + i] += macGain * chirp[i]
                        pcm[mac + 87 + i] += macGain * 0.6 * chirp[i]
                    }
                    let peaks = AcousticCorrelator.correlate(recording: pcm, template: chirp,
                        sampleRate: rate, maxPeaks: 4, minSeparationMs: 5, minSNR: 8)
                    return try AcousticProbeAnalysis.candidateGaps(peaks: peaks, templateFrames: chirp.count)
                }
            }
            let fit = try AcousticProbeAnalysis.solve(offsets.map(measure), canMeasure: { _ in true }, confirm: measure)
            XCTAssertEqual(fit.residualMs, 5.35, accuracy: 0.2)
            XCTAssertEqual(fit.evidence.count, 4)
        }
    }

    func testWeakSpeakerBehindStrongerReflectionFromSyntheticPCM() throws {
        let rate = 16_000.0
        let chirp = AcousticCorrelator.generateLogChirp(sampleRate: rate, durationSeconds: 0.12)
        let probes = try offsets.map { offset in
            try AcousticProbeAnalysis.measure(offsetMs: offset, burstsPerOffset: 2) { attempt in
                var seed = UInt32(offset) + UInt32(attempt)
                var recording = (0..<8000).map { _ -> Float in
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    return 0.02 * (Float(seed >> 8) / 16_777_216 - 0.5)
                }
                // Shift the entire recording between bursts to model player launch jitter.
                let first = 800 + 31 * attempt
                let second = first + Int((offset + 12) * rate / 1000)
                for i in chirp.indices {
                    recording[first + i] += chirp[i]
                    recording[first + 512 + i] += 0.8 * chirp[i] // stationary 32 ms echo
                    recording[second + i] += 0.14 * chirp[i]     // weaker true speaker
                }
                let peaks = AcousticCorrelator.correlate(recording: recording, template: chirp,
                    sampleRate: rate, maxPeaks: 4, minSeparationMs: 5, minSNR: 8)
                return try AcousticProbeAnalysis.candidateGaps(peaks: peaks, templateFrames: chirp.count)
            }
        }
        let fit = try AcousticProbeAnalysis.solve(probes)
        XCTAssertEqual(fit.residualMs, 12, accuracy: 0.2)
        XCTAssertEqual(fit.evidence.map(\.attemptedBursts), [2, 2, 2])
    }

    func testProbeRequiresActualRenderedDelayNotJustNewTarget() {
        let config = DualOutputConfig(mode: .p1DecoupledRing, homepodUID: "hp", localUID: "local", initialDelayMs: 300)
        let ctx = RTContext(sampleRate: 48_000, initialLocalDelayFrames: 14_400, initialHomePodDelayFrames: 0,
                            localGain: 1, localMuted: false, useDecoupledRing: true, useP2: false)
        XCTAssertTrue(DualOutputEngine.probeDelayIsApplied(0, config: config, ctx: ctx))
        ctx.delayLineLocal.setTargetDelaySamples((300 + 75 - 25) * 48)
        XCTAssertFalse(DualOutputEngine.probeDelayIsApplied(75, config: config, ctx: ctx))
        ctx.delayLineLocal.processInterleaved(input: ctx.producerScratch, output: ctx.consumerScratch, frameCount: 1024)
        XCTAssertTrue(DualOutputEngine.probeDelayIsApplied(75, config: config, ctx: ctx))
        XCTAssertFalse(DualOutputEngine.probeDelayIsApplied(125, config: config, ctx: ctx))
    }
}
