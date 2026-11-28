import CoreAudio
import XCTest
@testable import AirSyncCore

final class DSPUnitTests: XCTestCase {

    // MARK: - SPSCRingBuffer

    func testRingBufferEmptyAndZeroLength() {
        let ring = SPSCRingBuffer(minimumCapacityFrames: 1024)
        let reader = ring.makeReader()
        XCTAssertEqual(reader.availableIntegerFrames, 0)

        var out = [Float](repeating: 1.0, count: 16)
        let read0 = out.withUnsafeMutableBufferPointer { reader.readInterleaved(into: $0.baseAddress!, frameCount: 0) }
        XCTAssertEqual(read0, 0)
        XCTAssertEqual(reader.underrunCount, 0)

        let read8 = out.withUnsafeMutableBufferPointer { reader.readInterleaved(into: $0.baseAddress!, frameCount: 8) }
        XCTAssertEqual(read8, 0)
        XCTAssertEqual(reader.underrunCount, 1)
        XCTAssertTrue(out.allSatisfy { $0 == 0.0 })
    }

    func testRingBufferWrapAroundAndIndependentReaders() {
        let ring = SPSCRingBuffer(minimumCapacityFrames: 1024)
        let rA = ring.makeReader()
        let rB = ring.makeReader()

        let block = 256
        var writeBuf = [Float](repeating: 0, count: block * 2)
        var outA = [Float](repeating: 0, count: block * 2)
        var outB = [Float](repeating: 0, count: block * 2)

        // Write and read 12 blocks (3072 frames = 3x capacity wrap-around)
        for b in 0..<12 {
            for f in 0..<block {
                let sampleIdx = Float(b * block + f)
                writeBuf[f * 2] = sampleIdx
                writeBuf[f * 2 + 1] = -sampleIdx
            }
            writeBuf.withUnsafeBufferPointer { ring.writeInterleaved(from: $0.baseAddress!, frameCount: block, channels: 2) }

            let nA = outA.withUnsafeMutableBufferPointer { rA.readInterleaved(into: $0.baseAddress!, frameCount: block) }
            XCTAssertEqual(nA, block)
            for f in 0..<block {
                let expected = Float(b * block + f)
                XCTAssertEqual(outA[f * 2], expected, accuracy: 1e-6)
                XCTAssertEqual(outA[f * 2 + 1], -expected, accuracy: 1e-6)
            }

            // Reader B trails by 1 block
            if b >= 1 {
                let nB = outB.withUnsafeMutableBufferPointer { rB.readInterleaved(into: $0.baseAddress!, frameCount: block) }
                XCTAssertEqual(nB, block)
                for f in 0..<block {
                    let expected = Float((b - 1) * block + f)
                    XCTAssertEqual(outB[f * 2], expected, accuracy: 1e-6)
                    XCTAssertEqual(outB[f * 2 + 1], -expected, accuracy: 1e-6)
                }
            }
        }
        XCTAssertEqual(rA.underrunCount, 0)
        XCTAssertEqual(rA.overrunCount, 0)
        XCTAssertEqual(rB.underrunCount, 0)
        XCTAssertEqual(rB.overrunCount, 0)
    }

    func testRingBufferOverrunRecoveryAndMonoDuplication() {
        let ring = SPSCRingBuffer(minimumCapacityFrames: 1024)
        let reader = ring.makeReader()

        // Write 1500 mono frames without reading -> forces overrun
        let mono = (0..<1500).map { Float($0) }
        mono.withUnsafeBufferPointer { ring.writeInterleaved(from: $0.baseAddress!, frameCount: 1500, channels: 1) }

        var out = [Float](repeating: 0, count: 128 * 2)
        let got = out.withUnsafeMutableBufferPointer {
            reader.readInterleaved(into: $0.baseAddress!, frameCount: 128, targetRecoverFill: 256)
        }
        XCTAssertEqual(got, 128)
        XCTAssertEqual(reader.overrunCount, 1)
        XCTAssertGreaterThan(reader.droppedFrames, 0)
        // Mono must be duplicated identically onto L and R
        for f in 0..<128 {
            XCTAssertEqual(out[f * 2], out[f * 2 + 1], accuracy: 1e-6)
        }
    }

    func testRingBufferCubicASRCSineContinuity() {
        let ring = SPSCRingBuffer(minimumCapacityFrames: 16_384)
        let sr = 48_000.0
        let freq = 440.0
        let totalIn = 8192
        var src = [Float](repeating: 0, count: totalIn * 2)
        for i in 0..<totalIn {
            let v = Float(sin(2.0 * Double.pi * freq * Double(i) / sr))
            src[i * 2] = v
            src[i * 2 + 1] = v
        }
        src.withUnsafeBufferPointer { ring.writeInterleaved(from: $0.baseAddress!, frameCount: totalIn, channels: 2) }
        let reader = ring.makeReader(initialPreFillFrames: totalIn - 4)

        let ratio = 1.0004 // +400 ppm
        var allOut: [Float] = []
        var block = [Float](repeating: 0, count: 256 * 2)
        for _ in 0..<24 {
            let n = block.withUnsafeMutableBufferPointer {
                reader.readResampledInterleaved(into: $0.baseAddress!, frameCount: 256, rateRatio: ratio)
            }
            XCTAssertEqual(n, 256)
            for f in 0..<n { allOut.append(block[f * 2]) }
        }

        // Verify no discontinuities / clicks: max sample-to-sample step for 440Hz @ 48kHz is ~2*pi*440/48000 = 0.0576
        var maxStep: Float = 0
        for i in 1..<allOut.count {
            maxStep = max(maxStep, abs(allOut[i] - allOut[i - 1]))
        }
        XCTAssertLessThan(maxStep, 0.08, "Cubic ASRC produced unexpected discontinuity: \(maxStep)")
        XCTAssertEqual(reader.underrunCount, 0)
    }

    // MARK: - FractionalDelayLine

    func testFractionalDelayLineIntegerAndSubSampleAccuracy() {
        let sr = 48_000.0
        let chirp = AcousticCorrelator.generateLogChirp(sampleRate: sr, durationSeconds: 0.06, fStart: 600, fEnd: 3600, amplitude: 0.8)
        let totalFrames = chirp.count + 4000
        var input = [Float](repeating: 0, count: totalFrames * 2)
        for i in 0..<chirp.count {
            input[i * 2] = chirp[i]
            input[i * 2 + 1] = chirp[i]
        }

        let targetDelay = 480.35 // 10.0073 ms
        let dl = FractionalDelayLine(maxDelayFrames: 48_000, initialDelaySamples: targetDelay)
        var output = [Float](repeating: 0, count: totalFrames * 2)
        input.withUnsafeBufferPointer { inPtr in
            output.withUnsafeMutableBufferPointer { outPtr in
                dl.processInterleaved(input: inPtr.baseAddress!, output: outPtr.baseAddress!, frameCount: totalFrames)
            }
        }
        let monoOut = stride(from: 0, to: output.count, by: 2).map { output[$0] }
        let peaks = AcousticCorrelator.correlate(recording: monoOut, template: chirp, sampleRate: sr, maxPeaks: 1, minSNR: 10.0)
        XCTAssertEqual(peaks.count, 1)
        XCTAssertEqual(peaks[0].lagSamples, targetDelay, accuracy: 0.15)
    }

    func testFractionalDelayLineClickFreeLargeJumpAndClamping() {
        let sr = 48_000.0
        let dl = FractionalDelayLine(maxDelayFrames: 9600, initialDelaySamples: 480.0, slewThresholdSamples: 96.0, crossfadeFrames: 960)

        // Test clamping invalid targets
        dl.setTargetDelaySamples(Double.nan)
        XCTAssertEqual(dl.targetDelaySamples, 0.0)
        dl.setTargetDelaySamples(999_999.0)
        XCTAssertEqual(dl.targetDelaySamples, 9600.0)
        dl.setTargetDelaySamples(-50.0)
        XCTAssertEqual(dl.targetDelaySamples, 0.0)

        // Reset to 480 and run continuous 220 Hz sine, then jump +2400 samples (50 ms) mid-stream
        dl.reset(toDelaySamples: 480.0)
        let block = 512
        var buf = [Float](repeating: 0, count: block * 2)
        var phase = 0.0
        let inc = 2.0 * Double.pi * 220.0 / sr
        var rendered: [Float] = []

        for b in 0..<12 {
            if b == 4 {
                dl.setTargetDelaySamples(2880.0) // 50 ms jump triggers raised-cosine crossfade
            }
            for f in 0..<block {
                let s = Float(sin(phase))
                phase += inc
                buf[f * 2] = s
                buf[f * 2 + 1] = s
            }
            // Also exercises in-place aliasing (input == output)!
            buf.withUnsafeMutableBufferPointer { ptr in
                dl.processInterleaved(input: ptr.baseAddress!, output: ptr.baseAddress!, frameCount: block)
            }
            for f in 0..<block { rendered.append(buf[f * 2]) }
        }

        // After initial 480f warmup, verify max sample-to-sample derivative never spikes during crossfade
        var maxJump: Float = 0
        for i in 520..<rendered.count {
            maxJump = max(maxJump, abs(rendered[i] - rendered[i - 1]))
        }
        // Pure 220Hz sine step is ~0.029; smooth crossfade stays well below 0.06 (a click would be > 0.5!)
        XCTAssertLessThan(maxJump, 0.08, "Crossfade jump caused audible click: maxJump=\(maxJump)")
        XCTAssertEqual(dl.activeDelaySamples, 2880.0, accuracy: 0.01)
    }

    // MARK: - GainSmoother

    func testGainSmootherFadeInAndMute() {
        let sr = 48_000.0
        let smoother = GainSmoother(initialGain: 0.0, targetGain: 1.0, rampMs: 10.0, sampleRate: sr)
        var buf = [Float](repeating: 1.0, count: 1024 * 2)
        buf.withUnsafeMutableBufferPointer { smoother.applyInterleaved(buffer: $0.baseAddress!, frameCount: 1024, channels: 2) }

        XCTAssertLessThan(buf[0], 0.01)
        XCTAssertEqual(buf[(1024 - 1) * 2], 1.0, accuracy: 1e-5)

        // Mute smoothly fades to zero
        smoother.setMuted(true)
        var buf2 = [Float](repeating: 1.0, count: 1024 * 2)
        buf2.withUnsafeMutableBufferPointer { smoother.applyInterleaved(buffer: $0.baseAddress!, frameCount: 1024, channels: 2) }
        XCTAssertEqual(buf2[(1024 - 1) * 2], 0.0, accuracy: 1e-6)
        XCTAssertEqual(smoother.activeGain, 0.0, accuracy: 1e-6)
    }

    // MARK: - ClockDriftController

    func testClockDriftHALBypassGuard() {
        let ctrl = ClockDriftController(config: DriftControllerConfig(
            sampleRate: 48_000.0,
            targetFillFrames: 1200.0,
            halDriftCorrectionActive: true
        ))
        for _ in 0..<200 {
            let ratio = ctrl.update(currentFillFrames: 3000.0, dtSeconds: 0.01067)
            XCTAssertEqual(ratio, 1.0, accuracy: 0.0)
        }
        XCTAssertTrue(ctrl.telemetry.bypassedForHALDrift)
    }

    func testClockDrift60MinPositiveAndNegativeDrift() {
        for driftPPM in [50.0, -50.0, 9.18] {
            let sr = 48_000.0
            let target = 1200.0
            let ring = SPSCRingBuffer(minimumCapacityFrames: 65_536)
            ring.writeSilence(frameCount: Int(target))
            let reader = ring.makeReader(initialPreFillFrames: Int(target))
            let ctrl = ClockDriftController(config: DriftControllerConfig(
                sampleRate: sr,
                targetFillFrames: target,
                halDriftCorrectionActive: false
            ))

            let consumerBlock = 512
            let prodBlock = 128
            let dt = Double(consumerBlock) / sr
            let prodPeriod = Double(prodBlock) / (sr * (1.0 + driftPPM * 1e-6))
            var nextProdTime = prodPeriod
            // Full 10 minutes (600s) of real per-sample cubic ASRC through SPSCRingBuffer in every test run
            let steps = Int(600.0 / dt)
            let zeros = [Float](repeating: 0, count: prodBlock * 2)
            var out = [Float](repeating: 0, count: consumerBlock * 2)
            var maxSteadyErrMs = 0.0

            for s in 1...steps {
                let now = Double(s) * dt
                while nextProdTime <= now {
                    zeros.withUnsafeBufferPointer {
                        ring.writeInterleaved(from: $0.baseAddress!, frameCount: prodBlock, channels: 2, hostTimeSeconds: nextProdTime)
                    }
                    nextProdTime += prodPeriod
                }
                if s == 1 {
                    reader.reset(targetFillFrames: Int(target))
                }
                let fill = reader.continuousFillFrames(atHostTimeSeconds: now, nominalSampleRate: sr)
                let ratio = ctrl.update(currentFillFrames: fill, dtSeconds: dt)
                out.withUnsafeMutableBufferPointer {
                    _ = reader.readResampledInterleaved(into: $0.baseAddress!, frameCount: consumerBlock, rateRatio: ratio)
                }
                if s > 5000 { // steady state after ~53s
                    maxSteadyErrMs = max(maxSteadyErrMs, abs(fill - target) / sr * 1000.0)
                }
            }

            XCTAssertEqual(reader.underrunCount, 0, "Underrun at drift \(driftPPM) ppm")
            XCTAssertEqual(reader.overrunCount, 0, "Overrun at drift \(driftPPM) ppm")
            XCTAssertLessThan(maxSteadyErrMs, 1.0, "Steady error exceeded 1.0 ms at \(driftPPM) ppm: \(maxSteadyErrMs)")
            XCTAssertEqual(ctrl.telemetry.correctionPPM, driftPPM, accuracy: 2.0)
        }
    }

    // MARK: - LatencyEstimator

    func testLatencyEstimatorMacOS27NoDoubleCountAndLocalSlowerRejection() {
        // Real macOS 27.2 hardware values measured on Mac16,7 + HomePod 2
        let hp = OutputLatencyBreakdown(
            deviceName: "AirPlay",
            sampleRate: 48_000,
            bufferFrames: 128,
            safetyOffsetFrames: 0,
            deviceLatencyFrames: 0,
            streamLatencyFrames: 15_600,
            measuredSchedAheadMs: 2.68
        )
        let local = OutputLatencyBreakdown(
            deviceName: "MacBook Pro扬声器",
            sampleRate: 48_000,
            bufferFrames: 512,
            safetyOffsetFrames: 48,
            deviceLatencyFrames: 60,
            streamLatencyFrames: 690,
            measuredSchedAheadMs: 11.66
        )

        // Verify no double counting: 2.68 + 325.00 = 327.68 ms; 11.66 + 15.625 = 27.285 ms
        XCTAssertEqual(hp.halEstimatedTotalMs, 327.68, accuracy: 0.05)
        XCTAssertEqual(local.halEstimatedTotalMs, 27.285, accuracy: 0.05)

        let plan = LatencyEstimator.computeAlignment(homepod: hp, local: local, localPipelineOverheadMs: 10.67)
        XCTAssertTrue(plan.canAlignInP1)
        XCTAssertEqual(plan.recommendation, .p1LocalDelayAligned)
        XCTAssertEqual(plan.localAdditionalDelayMs, 289.725, accuracy: 0.1)

        // Edge case: Local path slower than HomePod -> MUST NOT pretend synced in P1!
        let slowLocal = OutputLatencyBreakdown(
            deviceName: "SlowBluetoothLocal",
            sampleRate: 48_000,
            bufferFrames: 512,
            safetyOffsetFrames: 48,
            deviceLatencyFrames: 0,
            streamLatencyFrames: 19_200 // 400 ms
        )
        let badPlan = LatencyEstimator.computeAlignment(homepod: hp, local: slowLocal, localPipelineOverheadMs: 10.67)
        XCTAssertFalse(badPlan.canAlignInP1)
        XCTAssertEqual(badPlan.localAdditionalDelayMs, 0.0)
        XCTAssertGreaterThan(badPlan.uncompensatedLocalLagMs, 80.0)
        XCTAssertEqual(badPlan.recommendation, .p2UnifiedSchedulingRequired)
    }

    // MARK: - AcousticCorrelator

    func testAcousticCorrelatorDualPeakAndProbeOffsetCalibration() {
        let sr = 48_000.0
        let chirp = AcousticCorrelator.generateLogChirp(sampleRate: sr, durationSeconds: 0.12, fStart: 700, fEnd: 4200, amplitude: 0.3)

        // Synthetic 1.0s room recording: Mac arrival at 27.3 ms, HomePod arrival at 328.8 ms + room noise
        var rec = [Float](repeating: 0, count: Int(sr * 1.0))
        var rng: UInt64 = 0x1234_5678
        for i in 0..<rec.count {
            rng = rng &* 6364136223846793005 &+ 1
            let n = Float(Double(rng >> 33) / Double(UInt32.max) - 0.5) * 0.02
            rec[i] = n
        }
        let lagMac = Int((0.0273 * sr).rounded())
        let lagHP = Int((0.3288 * sr).rounded())
        for i in 0..<chirp.count {
            rec[lagMac + i] += chirp[i] * 0.5
            rec[lagHP + i] += chirp[i] * 0.35
        }

        let peaks = AcousticCorrelator.correlate(recording: rec, template: chirp, sampleRate: sr, maxPeaks: 2, minSeparationMs: 15.0, minSNR: 6.0)
        XCTAssertEqual(peaks.count, 2)
        XCTAssertEqual(peaks[0].lagMs, 27.3, accuracy: 0.15)
        XCTAssertEqual(peaks[1].lagMs, 328.8, accuracy: 0.15)
        XCTAssertEqual(peaks[1].lagMs - peaks[0].lagMs, 301.5, accuracy: 0.2)

        // Edge case: empty or shorter-than-template recording returns [] safely
        XCTAssertTrue(AcousticCorrelator.correlate(recording: [], template: chirp, sampleRate: sr).isEmpty)
        XCTAssertTrue(AcousticCorrelator.correlate(recording: [0.1, 0.2], template: chirp, sampleRate: sr).isEmpty)
    }

    // MARK: - SyncStateMachine

    func testSyncStateMachine15DisconnectReconnectCyclesAndTCCAndSleep() {
        var fsm = SyncStateMachine()
        let startActs = fsm.handle(.userStart(homepodUID: "hp-0", localUID: "BuiltInSpeakerDevice", initialDefaultUID: "hp-0"))
        XCTAssertEqual(fsm.state, .starting)
        XCTAssertTrue(startActs.contains(.startDualPipeline(homepodUID: "hp-0", localUID: "BuiltInSpeakerDevice")))

        _ = fsm.handle(.ioProcCreating)
        XCTAssertEqual(fsm.state, .awaitingTCC)

        _ = fsm.handle(.pipelineStarted)
        XCTAssertEqual(fsm.state, .active)

        // TCC silence warning if no audio ever arrived
        let tccActs = fsm.handle(.silentCallbacksThresholdReached)
        XCTAssertEqual(fsm.state, .tccDenied)
        XCTAssertTrue(tccActs.contains(.notifyTCCRequired))

        // Audio arrives once user grants permission -> recovers to active
        _ = fsm.handle(.audioSignalDetected)
        XCTAssertEqual(fsm.state, .active)

        // 15 consecutive HomePod disconnect -> local fallback -> reconnect (new UID!) -> recalibrate cycles
        for i in 1...15 {
            let dActs = fsm.handle(.homepodDisconnected)
            XCTAssertEqual(fsm.state, .fallbackLocalOnly)
            XCTAssertTrue(dActs.contains(.stopDualPipeline(fadeOut: true)))
            XCTAssertTrue(dActs.contains(.switchDefaultOutputToLocalFallback(localUID: "BuiltInSpeakerDevice")))

            let rActs = fsm.handle(.homepodReappeared(newUID: "hp-\(i)"))
            XCTAssertEqual(fsm.state, .reconnecting)
            XCTAssertTrue(rActs.contains(.restoreDefaultOutput(uid: "hp-\(i)")))
            XCTAssertTrue(rActs.contains(.startDualPipeline(homepodUID: "hp-\(i)", localUID: "BuiltInSpeakerDevice")))

            let pActs = fsm.handle(.pipelineStarted)
            XCTAssertEqual(fsm.state, .calibrating)
            XCTAssertTrue(pActs.contains(.runAcousticCalibration))

            let cActs = fsm.handle(.calibrationFinished(offsetMs: 289.5))
            XCTAssertEqual(fsm.state, .active)
            XCTAssertTrue(cActs.contains(.applyCalibratedDelayMs(289.5)))
        }
        XCTAssertEqual(fsm.reconnectCount, 15)
        XCTAssertEqual(fsm.calibrationCount, 15)

        // Sample-rate change triggers warm restart
        let srActs = fsm.handle(.sampleRateChanged(newRate: 44_100))
        XCTAssertTrue(srActs.contains(.warmRestartPipeline(reason: "sampleRateChanged(44100)")))

        // Sleep & wake without HomePod -> falls back to local
        _ = fsm.handle(.systemWillSleep)
        XCTAssertEqual(fsm.state, .sleeping)
        let wakeActs = fsm.handle(.systemDidWake(homepodPresent: false))
        XCTAssertEqual(fsm.state, .fallbackLocalOnly)
        XCTAssertTrue(wakeActs.contains(.switchDefaultOutputToLocalFallback(localUID: "BuiltInSpeakerDevice")))

        // Clean user stop from fallback restores initial default
        let stopActs = fsm.handle(.userStop)
        XCTAssertEqual(fsm.state, .idle)
        XCTAssertTrue(stopActs.contains(.stopDualPipeline(fadeOut: true)))
        XCTAssertTrue(stopActs.contains(.restoreDefaultOutput(uid: "hp-0")))
    }

    // MARK: - Regression Tests for Bugs Caught During Audit

    func testFractionalDelayLineSubSampleBelowOneNoGhostEcho() {
        // Regression test: previously, 0 < delay < 1 read (writeIdx + 1) & mask (the OLDEST sample
        // from capacity-1 frames ago!), injecting -0.5 * oldSample ghost echoes into live audio.
        let dl = FractionalDelayLine(maxDelayFrames: 256, initialDelaySamples: 0.5)
        // Capacity is 512; fill 512 frames of +1.0 so the entire ring (including writeIdx+1) is +1.0,
        // then feed 64 frames of silence. After 2 samples (delay=0.5), output MUST be exact 0.0!
        let ones = [Float](repeating: 1.0, count: 512 * 2)
        var tmp = [Float](repeating: 0.0, count: 512 * 2)
        ones.withUnsafeBufferPointer { ip in
            tmp.withUnsafeMutableBufferPointer { op in
                dl.processInterleaved(input: ip.baseAddress!, output: op.baseAddress!, frameCount: 512)
            }
        }
        let zeros = [Float](repeating: 0.0, count: 64 * 2)
        var out = [Float](repeating: 99.0, count: 64 * 2)
        zeros.withUnsafeBufferPointer { ip in
            out.withUnsafeMutableBufferPointer { op in
                dl.processInterleaved(input: ip.baseAddress!, output: op.baseAddress!, frameCount: 64)
            }
        }
        // Sample 0 interpolates 0.5*0 + 0.5*1 = 0.5; from sample 1 onward both x[n] and x[n-1] are 0.0!
        XCTAssertEqual(out[0], 0.5, accuracy: 1e-5)
        for i in 1..<64 {
            XCTAssertEqual(out[i * 2], 0.0, accuracy: 1e-6, "Ghost echo leaked from ring tail at frame \(i): \(out[i * 2])")
            XCTAssertEqual(out[i * 2 + 1], 0.0, accuracy: 1e-6)
        }
    }

    func testSyncStateMachineReconnectWithIOProcCreatingAndSleepFromFallback() {
        // Regression test: previously `.ioProcCreating` clobbered `.reconnecting` -> `.awaitingTCC`,
        // causing `.pipelineStarted` to miss reconnectCount & recalibration!
        var fsm = SyncStateMachine()
        _ = fsm.handle(.userStart(homepodUID: "hp-0", localUID: "BuiltInSpeakerDevice", initialDefaultUID: "hp-0"))
        _ = fsm.handle(.ioProcCreating)
        _ = fsm.handle(.pipelineStarted)
        XCTAssertEqual(fsm.state, .active)

        for i in 1...15 {
            _ = fsm.handle(.homepodDisconnected)
            XCTAssertEqual(fsm.state, .fallbackLocalOnly)
            _ = fsm.handle(.homepodReappeared(newUID: "hp-\(i)"))
            XCTAssertEqual(fsm.state, .reconnecting)
            // Real DualOutputEngine ALWAYS emits .ioProcCreating before .pipelineStarted!
            _ = fsm.handle(.ioProcCreating)
            XCTAssertEqual(fsm.state, .awaitingTCC)
            let started = fsm.handle(.pipelineStarted)
            XCTAssertEqual(fsm.state, .calibrating, "Cycle \(i): must trigger calibrating even after ioProcCreating")
            XCTAssertTrue(started.contains(.runAcousticCalibration))
            _ = fsm.handle(.calibrationFinished(offsetMs: 304.0))
            XCTAssertEqual(fsm.state, .active)
        }
        XCTAssertEqual(fsm.reconnectCount, 15)
        XCTAssertEqual(fsm.calibrationCount, 15)

        // Regression test: sleep while in fallbackLocalOnly, then wake with HomePod present -> must restoreDefaultOutput!
        _ = fsm.handle(.homepodDisconnected)
        XCTAssertEqual(fsm.state, .fallbackLocalOnly)
        _ = fsm.handle(.systemWillSleep)
        XCTAssertEqual(fsm.state, .sleeping)
        let wakeActs = fsm.handle(.systemDidWake(homepodPresent: true))
        XCTAssertEqual(fsm.state, .reconnecting)
        XCTAssertTrue(wakeActs.contains(.restoreDefaultOutput(uid: "hp-15")))
        XCTAssertTrue(wakeActs.contains(.startDualPipeline(homepodUID: "hp-15", localUID: "BuiltInSpeakerDevice")))
    }

    func testDualOutputEngineSignedDelayAndAutoAlignmentNoDoubleTrimOrRingSub() {
        // Verify P2 signed delay splits negative delay onto HomePod (handles L_local > L_homepod)
        let p2Neg = DualOutputEngine.splitSignedDelay(mode: .p2MutedFanOut, signedDelayMs: -42.5)
        XCTAssertEqual(p2Neg.localMs, 0.0, accuracy: 1e-9)
        XCTAssertEqual(p2Neg.homepodMs, 42.5, accuracy: 1e-9)

        let p2Pos = DualOutputEngine.splitSignedDelay(mode: .p2MutedFanOut, signedDelayMs: 280.0)
        XCTAssertEqual(p2Pos.localMs, 280.0, accuracy: 1e-9)
        XCTAssertEqual(p2Pos.homepodMs, 0.0, accuracy: 1e-9)

        let p1Neg = DualOutputEngine.splitSignedDelay(mode: .p1SingleAggregate, signedDelayMs: -42.5)
        XCTAssertEqual(p1Neg.localMs, 0.0, accuracy: 1e-9)
        XCTAssertEqual(p1Neg.homepodMs, 0.0, accuracy: 1e-9)

        // Verify computeAutoAlignment NEVER bakes manualTrimMs into baseDelayMs (no 2x trim!)
        let hp = HALDeviceInfo(
            objectID: 105, uid: "hp", name: "AirPlay", manufacturer: "Apple", modelUID: nil,
            transportType: "airp", transportRaw: kAudioDeviceTransportTypeAirPlay,
            isAlive: true, isHidden: false, isRunningSomewhere: true,
            isDefaultOutput: true, isDefaultSystemOutput: false, isDefaultInput: false,
            inputChannels: 0, outputChannels: 2, outputBufferLayouts: [2],
            nominalSampleRate: 48_000, availableSampleRates: [48_000],
            bufferFrameSizeOutput: 128, bufferFrameSizeMin: 15, bufferFrameSizeMax: 4096,
            deviceLatencyOutput: 0, safetyOffsetOutput: 0, primaryOutputStreamLatency: 15_600,
            clockDomain: 0, clockSource: nil, volumeScalarMain: 0.5, volumeScalarCh1: nil, volumeScalarCh2: nil,
            volumeSettableMain: true, volumeSettableCh1: nil, isMutedMain: false,
            streamsOutput: [], streamsInput: [], propertyAccess: []
        )
        let loc = HALDeviceInfo(
            objectID: 91, uid: "BuiltInSpeakerDevice", name: "BuiltIn", manufacturer: "Apple", modelUID: nil,
            transportType: "bltn", transportRaw: kAudioDeviceTransportTypeBuiltIn,
            isAlive: true, isHidden: false, isRunningSomewhere: false,
            isDefaultOutput: false, isDefaultSystemOutput: true, isDefaultInput: false,
            inputChannels: 0, outputChannels: 2, outputBufferLayouts: [2],
            nominalSampleRate: 48_000, availableSampleRates: [48_000],
            bufferFrameSizeOutput: 512, bufferFrameSizeMin: 15, bufferFrameSizeMax: 4096,
            deviceLatencyOutput: 60, safetyOffsetOutput: 48, primaryOutputStreamLatency: 690,
            clockDomain: 0, clockSource: nil, volumeScalarMain: 0.5, volumeScalarCh1: nil, volumeScalarCh2: nil,
            volumeSettableMain: true, volumeSettableCh1: nil, isMutedMain: false,
            streamsOutput: [], streamsInput: [], propertyAccess: []
        )

        let res0 = DualOutputEngine.computeAutoAlignment(mode: .p1SingleAggregate, homepod: hp, local: loc, manualTrimMs: 0.0)
        let res80 = DualOutputEngine.computeAutoAlignment(mode: .p1SingleAggregate, homepod: hp, local: loc, manualTrimMs: 80.0)
        // baseDelayMs MUST NOT change when manualTrimMs changes (otherwise DualOutputEngine adds +80 twice!)
        XCTAssertEqual(res0.baseDelayMs, res80.baseDelayMs, accuracy: 1e-6)
        XCTAssertEqual(res80.plan.localAdditionalDelayMs, res0.baseDelayMs + 80.0, accuracy: 1e-6)

        // Verify p1DecoupledRing does NOT double-subtract the 25 ms ring buffer
        let ringRes = DualOutputEngine.computeAutoAlignment(mode: .p1DecoupledRing, homepod: hp, local: loc, manualTrimMs: 0.0)
        // HAL delta is 327.67 - 27.29 = 300.38 ms; minus ~4.17 ms non-ring overhead = ~296.21 ms (NOT 275 ms!)
        XCTAssertEqual(ringRes.baseDelayMs, 296.21, accuracy: 0.5)
    }

    func testP1RingConcurrentProducerConsumerNoScratchCorruption() {
        // Regression test: previously p1RingProducerIOProc and p1RingConsumerIOProc shared ONE scratchInterleaved
        // buffer concurrently across two OS threads, causing severe data corruption!
        let sr = 48_000.0
        let ctx = RTContext(
            sampleRate: sr,
            initialLocalDelayFrames: 1200.0, // 25ms ring + 0 delayLine
            initialHomePodDelayFrames: 0.0,
            localGain: 1.0,
            localMuted: false,
            useDecoupledRing: true,
            useP2: false
        )
        let group = DispatchGroup()
        let prodQueue = DispatchQueue(label: "test.p1ring.producer")
        let consQueue = DispatchQueue(label: "test.p1ring.consumer")

        let prodBlocks = 1600
        let prodFrames = 128
        let consBlocks = 400
        let consFrames = 512

        nonisolated(unsafe) var maxConsumerAbs: Float = 0
        nonisolated(unsafe) var sawNaN = false

        group.enter()
        prodQueue.async {
            let clientPtr = Unmanaged.passUnretained(ctx).toOpaque()
            var inData = [Float](repeating: 0, count: prodFrames * 2)
            var outDummy = [Float](repeating: 0, count: 2)
            var phase = 0.0
            let inc = 2.0 * Double.pi * 440.0 / sr
            for _ in 0..<prodBlocks {
                for f in 0..<prodFrames {
                    let s = Float(sin(phase)) * 0.5
                    phase += inc
                    inData[f * 2] = s
                    inData[f * 2 + 1] = -s
                }
                inData.withUnsafeMutableBufferPointer { inPtr in
                    outDummy.withUnsafeMutableBufferPointer { dummyPtr in
                        var inABL = AudioBufferList(
                            mNumberBuffers: 1,
                            mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(prodFrames * 2 * 4), mData: inPtr.baseAddress)
                        )
                        var outABL = AudioBufferList(
                            mNumberBuffers: 1,
                            mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 0, mData: dummyPtr.baseAddress)
                        )
                        var ts = AudioTimeStamp()
                        ts.mHostTime = mach_absolute_time()
                        ts.mFlags = .hostTimeValid
                        _ = p1RingProducerIOProc(0, &ts, &inABL, &ts, &outABL, &ts, clientPtr)
                    }
                }
                usleep(50)
            }
            group.leave()
        }

        group.enter()
        consQueue.async {
            let clientPtr = Unmanaged.passUnretained(ctx).toOpaque()
            var inDummy = [Float](repeating: 0, count: 2)
            var outData = [Float](repeating: 0, count: consFrames * 2)
            for _ in 0..<consBlocks {
                inDummy.withUnsafeMutableBufferPointer { inPtr in
                    outData.withUnsafeMutableBufferPointer { outPtr in
                        var inABL = AudioBufferList(
                            mNumberBuffers: 1,
                            mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 0, mData: inPtr.baseAddress)
                        )
                        var outABL = AudioBufferList(
                            mNumberBuffers: 1,
                            mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(consFrames * 2 * 4), mData: outPtr.baseAddress)
                        )
                        var ts = AudioTimeStamp()
                        ts.mHostTime = mach_absolute_time()
                        ts.mFlags = .hostTimeValid
                        _ = p1RingConsumerIOProc(0, &ts, &inABL, &ts, &outABL, &ts, clientPtr)
                    }
                }
                for v in outData {
                    if !v.isFinite { sawNaN = true }
                    maxConsumerAbs = max(maxConsumerAbs, abs(v))
                }
                usleep(180)
            }
            group.leave()
        }

        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        XCTAssertFalse(sawNaN)
        XCTAssertGreaterThan(maxConsumerAbs, 0.25, "Consumer should have received live sine wave")
        XCTAssertLessThanOrEqual(maxConsumerAbs, 0.55, "Amplitude corruption detected (possible scratch aliasing)")
        XCTAssertEqual(ctx.tapCallbacks.load(ordering: .relaxed), UInt64(prodBlocks))
        XCTAssertEqual(ctx.outputCallbacks.load(ordering: .relaxed), UInt64(consBlocks))
    }

    func testP2MutedFanOutDelaysHomePodWhenLocalSlowerAndSupportsPlanarSpan() {
        // Exercises P2 with L_local > L_homepod (localDelay = 0, homepodDelay = 240 frames)
        // AND non-interleaved planar local span [1, 1] + interleaved HomePod span [2] (3 buffers total)!
        let sr = 48_000.0
        let ctx = RTContext(
            sampleRate: sr,
            initialLocalDelayFrames: 0.0,
            initialHomePodDelayFrames: 240.0,
            localGain: 1.0,
            localMuted: false,
            useDecoupledRing: false,
            useP2: true,
            p2LocalBufferStart: 0,
            p2LocalBufferCount: 2,
            p2HomePodBufferStart: 2,
            p2HomePodBufferCount: 1
        )
        let clientPtr = Unmanaged.passUnretained(ctx).toOpaque()
        let frames = 2048
        var input = [Float](repeating: 0, count: frames * 2)
        // Ramp gain smoothers up first during initial 1024 frames, then inject impulse at frame 1200
        input[1200 * 2] = 0.9
        input[1200 * 2 + 1] = -0.9

        var locL = [Float](repeating: 0, count: frames)
        var locR = [Float](repeating: 0, count: frames)
        var hpStereo = [Float](repeating: 0, count: frames * 2)

        input.withUnsafeMutableBufferPointer { inPtr in
            locL.withUnsafeMutableBufferPointer { llPtr in
                locR.withUnsafeMutableBufferPointer { lrPtr in
                    hpStereo.withUnsafeMutableBufferPointer { hpPtr in
                        var inABL = AudioBufferList(
                            mNumberBuffers: 1,
                            mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 2 * 4), mData: inPtr.baseAddress)
                        )
                        let outABLBytes = AudioBufferList.sizeInBytes(maximumBuffers: 3)
                        let rawOut = UnsafeMutableRawPointer.allocate(byteCount: outABLBytes, alignment: MemoryLayout<AudioBufferList>.alignment)
                        defer { rawOut.deallocate() }
                        let outABLPtr = rawOut.assumingMemoryBound(to: AudioBufferList.self)
                        outABLPtr.pointee.mNumberBuffers = 3
                        let abl = UnsafeMutableAudioBufferListPointer(outABLPtr)
                        abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: llPtr.baseAddress)
                        abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: lrPtr.baseAddress)
                        abl[2] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 2 * 4), mData: hpPtr.baseAddress)

                        var ts = AudioTimeStamp()
                        ts.mHostTime = mach_absolute_time()
                        ts.mFlags = .hostTimeValid
                        _ = p2MutedFanOutIOProc(0, &ts, &inABL, &ts, outABLPtr, &ts, clientPtr)
                    }
                }
            }
        }

        // Local (delay=0) should see impulse at frame 1200; HomePod (delay=240) at frame 1440!
        let locPeakIdx = locL.indices.max(by: { abs(locL[$0]) < abs(locL[$1]) }) ?? -1
        let hpLeft = stride(from: 0, to: hpStereo.count, by: 2).map { hpStereo[$0] }
        let hpPeakIdx = hpLeft.indices.max(by: { abs(hpLeft[$0]) < abs(hpLeft[$1]) }) ?? -1
        XCTAssertEqual(locPeakIdx, 1200)
        XCTAssertEqual(hpPeakIdx, 1440)
        XCTAssertEqual(locR[1200], -0.9, accuracy: 1e-4)
        XCTAssertEqual(hpStereo[1440 * 2 + 1], -0.9, accuracy: 1e-4)
    }

    func testSyncStateMachineTransientReconnectFailureRecovery() {
        var fsm = SyncStateMachine()
        _ = fsm.handle(.userStart(homepodUID: "hp-0", localUID: "BuiltInSpeakerDevice", initialDefaultUID: "hp-0"))
        _ = fsm.handle(.ioProcCreating)
        _ = fsm.handle(.pipelineStarted)
        XCTAssertEqual(fsm.state, .active)

        // 1. Disconnect -> fallbackLocalOnly
        _ = fsm.handle(.homepodDisconnected)
        XCTAssertEqual(fsm.state, .fallbackLocalOnly)

        // 2. Transient reconnect failure AFTER ioProcCreating (during awaitingTCC with pendingReconnectRecalibration)
        _ = fsm.handle(.homepodReappeared(newUID: "hp-transient-1"))
        XCTAssertEqual(fsm.state, .reconnecting)
        _ = fsm.handle(.ioProcCreating)
        XCTAssertEqual(fsm.state, .awaitingTCC)

        let fail1 = fsm.handle(.pipelineFailed("transient AudioDeviceStart error"))
        XCTAssertEqual(fsm.state, .fallbackLocalOnly, "Transient reconnect failure must return to fallbackLocalOnly, NOT trap in .error")
        XCTAssertTrue(fail1.contains(.switchDefaultOutputToLocalFallback(localUID: "BuiltInSpeakerDevice")))
        XCTAssertEqual(fsm.reconnectCount, 0)

        // 3. Transient reconnect failure directly inside .reconnecting (before ioProcCreating)
        _ = fsm.handle(.homepodReappeared(newUID: "hp-transient-2"))
        XCTAssertEqual(fsm.state, .reconnecting)
        let fail2 = fsm.handle(.pipelineFailed("deviceNotFound"))
        XCTAssertEqual(fsm.state, .fallbackLocalOnly)
        XCTAssertTrue(fail2.contains(.switchDefaultOutputToLocalFallback(localUID: "BuiltInSpeakerDevice")))

        // 4. Subsequent reconnect succeeds cleanly with new UID and triggers recalibration!
        let rActs = fsm.handle(.homepodReappeared(newUID: "hp-recovered"))
        XCTAssertEqual(fsm.state, .reconnecting)
        XCTAssertEqual(fsm.homepodUID, "hp-recovered")
        XCTAssertTrue(rActs.contains(.startDualPipeline(homepodUID: "hp-recovered", localUID: "BuiltInSpeakerDevice")))
        _ = fsm.handle(.ioProcCreating)
        let startActs = fsm.handle(.pipelineStarted)
        XCTAssertEqual(fsm.state, .calibrating)
        XCTAssertTrue(startActs.contains(.runAcousticCalibration))
        _ = fsm.handle(.calibrationFinished(offsetMs: 335.0))
        XCTAssertEqual(fsm.state, .active)
        XCTAssertEqual(fsm.reconnectCount, 1)

        // 5. Local device disconnect sets error & blocks homepodReappeared until localDeviceReappeared
        _ = fsm.handle(.localDeviceDisconnected)
        if case .error = fsm.state {} else { XCTFail("Expected .error after localDeviceDisconnected") }
        XCTAssertTrue(fsm.handle(.homepodReappeared(newUID: "hp-other")).isEmpty)
        let locRec = fsm.handle(.localDeviceReappeared)
        XCTAssertEqual(fsm.state, .reconnecting)
        XCTAssertTrue(locRec.contains(.startDualPipeline(homepodUID: "hp-recovered", localUID: "BuiltInSpeakerDevice")))
    }

    func testSyncStateMachineInteractiveCalibrationSuccessAndFailure() {
        var fsm = SyncStateMachine()
        _ = fsm.handle(.userStart(homepodUID: "hp-0", localUID: "BuiltInSpeakerDevice", initialDefaultUID: "hp-0"))
        _ = fsm.handle(.pipelineStarted)
        XCTAssertEqual(fsm.state, .active)

        let req1 = fsm.handle(.calibrationRequested)
        XCTAssertEqual(fsm.state, .calibrating)
        XCTAssertTrue(req1.contains(.runAcousticCalibration))

        // Failed/cancelled mic calibration returns cleanly to .active without altering count
        _ = fsm.handle(.calibrationFailed("microphone denied"))
        XCTAssertEqual(fsm.state, .active)
        XCTAssertEqual(fsm.calibrationCount, 0)

        // Successful interactive calibration updates delay & count
        _ = fsm.handle(.calibrationRequested)
        XCTAssertEqual(fsm.state, .calibrating)
        let fin = fsm.handle(.calibrationFinished(offsetMs: 341.2))
        XCTAssertEqual(fsm.state, .active)
        XCTAssertEqual(fsm.calibrationCount, 1)
        XCTAssertEqual(fsm.lastCalibratedDelayMs, 341.2)
        XCTAssertTrue(fin.contains(.applyCalibratedDelayMs(341.2)))
    }

    func testAcousticCalibratorTwoOffsetSolverAndWAVEncoder() {
        // Regime 1: (+1, +1) — small positive residual (+2.4 ms, local arrived late)
        let rPos = AcousticCalibrator.solveTwoOffsetResidual(
            offset1Ms: 75.0, deltas1Ms: [77.3, 77.5],
            offset2Ms: 125.0, deltas2Ms: [127.4, 127.4]
        )
        XCTAssertNotNil(rPos)
        XCTAssertEqual(rPos!.residualErrorMs, 2.4, accuracy: 0.1)
        XCTAssertEqual(rPos!.suggestedTrimDeltaMs, -2.4, accuracy: 0.1)
        XCTAssertLessThan(rPos!.consistencyErrorMs, 0.2)

        // Regime 2: (-1, +1) — local arrived 90 ms early (crosses zero between +75 and +125)
        let rCross = AcousticCalibrator.solveTwoOffsetResidual(
            offset1Ms: 75.0, deltas1Ms: [15.0],
            offset2Ms: 125.0, deltas2Ms: [35.0]
        )
        XCTAssertNotNil(rCross)
        XCTAssertEqual(rCross!.residualErrorMs, -90.0, accuracy: 0.1)
        XCTAssertEqual(rCross!.suggestedTrimDeltaMs, 90.0, accuracy: 0.1)

        // Regime 3: (-1, -1) — local arrived 150 ms early (before HomePod at both offsets)
        let rNeg = AcousticCalibrator.solveTwoOffsetResidual(
            offset1Ms: 75.0, deltas1Ms: [75.0],
            offset2Ms: 125.0, deltas2Ms: [25.0]
        )
        XCTAssertNotNil(rNeg)
        XCTAssertEqual(rNeg!.residualErrorMs, -150.0, accuracy: 0.1)
        XCTAssertEqual(rNeg!.suggestedTrimDeltaMs, 150.0, accuracy: 0.1)

        // Noisy/inconsistent room reflection rejection
        let rBad = AcousticCalibrator.solveTwoOffsetResidual(
            offset1Ms: 75.0, deltas1Ms: [42.0],
            offset2Ms: 125.0, deltas2Ms: [43.0],
            maxConsistencyMs: 8.0
        )
        XCTAssertNil(rBad, "Inconsistent step (1ms instead of 50ms) must be rejected")

        // Empty inputs rejected
        XCTAssertNil(AcousticCalibrator.solveTwoOffsetResidual(offset1Ms: 75, deltas1Ms: [], offset2Ms: 125, deltas2Ms: [125]))
        XCTAssertNil(AcousticCalibrator.solveTwoOffsetResidual(offset1Ms: 75, deltas1Ms: [75], offset2Ms: 80, deltas2Ms: [80]))

        // WAV encoder validity
        let samples: [Float] = [0.0, 0.5, -0.5, 1.0, -1.0]
        let wav = AcousticCalibrator.encodeStereoPCM16WAV(monoSamples: samples, sampleRate: 48_000)
        XCTAssertEqual(wav.count, 44 + samples.count * 4)
        XCTAssertEqual(String(data: wav.subdata(in: 0..<4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wav.subdata(in: 8..<12), encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: wav.subdata(in: 36..<40), encoding: .ascii), "data")
    }

    func testP1RingConsumerNonMonotonicHostTimeGuard() {
        let sr = 48_000.0
        let ctx = RTContext(
            sampleRate: sr,
            initialLocalDelayFrames: 1200.0,
            initialHomePodDelayFrames: 0.0,
            localGain: 1.0,
            localMuted: false,
            useDecoupledRing: true,
            useP2: false
        )
        ctx.ring?.writeSilence(frameCount: 4096)
        let clientPtr = Unmanaged.passUnretained(ctx).toOpaque()
        let frames = 512
        var inDummy = [Float](repeating: 0, count: 2)
        var outData = [Float](repeating: 0, count: frames * 2)

        // Feed normal, backwards (nowHT < prevHT), equal (nowHT == prevHT), and forward timestamps
        let timestamps: [UInt64] = [10_000_000, 9_500_000, 9_500_000, 10_256_000]
        for ht in timestamps {
            inDummy.withUnsafeMutableBufferPointer { inPtr in
                outData.withUnsafeMutableBufferPointer { outPtr in
                    var inABL = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 0, mData: inPtr.baseAddress)
                    )
                    var outABL = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 2 * 4), mData: outPtr.baseAddress)
                    )
                    var ts = AudioTimeStamp()
                    ts.mHostTime = ht
                    ts.mFlags = .hostTimeValid
                    let st = p1RingConsumerIOProc(0, &ts, &inABL, &ts, &outABL, &ts, clientPtr)
                    XCTAssertEqual(st, noErr)
                }
            }
            XCTAssertTrue(outData.allSatisfy { $0.isFinite })
        }
        let ppm = Double(bitPattern: ctx.lastRatePPMBits.load(ordering: .relaxed))
        XCTAssertTrue(ppm.isFinite)
        XCTAssertLessThan(abs(ppm), 600.0)
    }

    func testP1RingConsumerStartupGatePreventsUnderrunsBeforeProducerStarts() {
        // Regression test for real-device 60m soak discovery: BuiltIn consumer fires ~18 callbacks
        // before macOS 27.2's tap-only aggregate starts delivering its first producer callbacks.
        // The startup gate must output clean silence with ZERO underruns and ZERO PI wind-up until producer starts!
        let sr = 48_000.0
        let ctx = RTContext(
            sampleRate: sr,
            initialLocalDelayFrames: 1200.0,
            initialHomePodDelayFrames: 0.0,
            localGain: 1.0,
            localMuted: false,
            useDecoupledRing: true,
            useP2: false
        )
        let clientPtr = Unmanaged.passUnretained(ctx).toOpaque()
        let consFrames = 512
        var inDummy = [Float](repeating: 0, count: 2)
        var outData = [Float](repeating: 1.0, count: consFrames * 2)

        // Fire 25 consumer callbacks BEFORE producer delivers anything
        for i in 0..<25 {
            inDummy.withUnsafeMutableBufferPointer { inPtr in
                outData.withUnsafeMutableBufferPointer { outPtr in
                    var inABL = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 0, mData: inPtr.baseAddress)
                    )
                    var outABL = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(consFrames * 2 * 4), mData: outPtr.baseAddress)
                    )
                    var ts = AudioTimeStamp()
                    ts.mHostTime = UInt64(1_000_000 + i * 256_000)
                    ts.mFlags = .hostTimeValid
                    _ = p1RingConsumerIOProc(0, &ts, &inABL, &ts, &outABL, &ts, clientPtr)
                }
            }
            XCTAssertTrue(outData.allSatisfy { $0 == 0.0 }, "Must output clean silence before producer starts")
        }

        XCTAssertEqual(ctx.reader?.underrunCount, 0, "Startup gate must prevent all pre-producer underruns")
        XCTAssertEqual(ctx.driftController?.telemetry.correctionPPM ?? 999, 0.0, accuracy: 1e-6)
        XCTAssertEqual(ctx.lastConsumerHostTime.load(ordering: .relaxed), 0)

        // Now deliver 3 producer callbacks and verify consumer activates smoothly at 25ms target fill with 0 underruns!
        let prodFrames = 512
        var prodIn = [Float](repeating: 0.25, count: prodFrames * 2)
        var prodOutDummy = [Float](repeating: 0, count: 2)
        let baseHT = mach_absolute_time()
        for k in 0..<3 {
            prodIn.withUnsafeMutableBufferPointer { inPtr in
                prodOutDummy.withUnsafeMutableBufferPointer { outPtr in
                    var inABL = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(prodFrames * 2 * 4), mData: inPtr.baseAddress)
                    )
                    var outABL = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 0, mData: outPtr.baseAddress)
                    )
                    var ts = AudioTimeStamp()
                    ts.mHostTime = baseHT + UInt64(k) * 256_000
                    ts.mFlags = .hostTimeValid
                    _ = p1RingProducerIOProc(0, &ts, &inABL, &ts, &outABL, &ts, clientPtr)
                }
            }
        }
        // Consumer runs now that producer is active
        inDummy.withUnsafeMutableBufferPointer { inPtr in
            outData.withUnsafeMutableBufferPointer { outPtr in
                var inABL = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 0, mData: inPtr.baseAddress)
                )
                var outABL = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(consFrames * 2 * 4), mData: outPtr.baseAddress)
                )
                var ts = AudioTimeStamp()
                ts.mHostTime = baseHT + 512_000
                ts.mFlags = .hostTimeValid
                _ = p1RingConsumerIOProc(0, &ts, &inABL, &ts, &outABL, &ts, clientPtr)
            }
        }
        XCTAssertEqual(ctx.reader?.underrunCount, 0)
        XCTAssertNotEqual(ctx.lastConsumerHostTime.load(ordering: .relaxed), 0)
    }

    func testSyncStateMachineLocalDeviceReconnectFailurePreservesHomePodAndHandlesChangedOrAbsentHomePod() {
        var fsm = SyncStateMachine()
        _ = fsm.handle(.userStart(homepodUID: "hp-0", localUID: "BuiltInSpeakerDevice", initialDefaultUID: "hp-0"))
        _ = fsm.handle(.ioProcCreating)
        _ = fsm.handle(.pipelineStarted)
        XCTAssertEqual(fsm.state, .active)

        // 1. Local speaker drops; HomePod remains Default Output
        let disc = fsm.handle(.localDeviceDisconnected)
        XCTAssertFalse(disc.contains(.switchDefaultOutputToLocalFallback(localUID: "BuiltInSpeakerDevice")))
        if case .error = fsm.state {} else { XCTFail("Expected .error on localDeviceDisconnected") }

        // 2. Local speaker reappears, starts reconnecting, then transiently fails during startPipelineInternal
        let retry1 = fsm.handle(.localDeviceReappeared)
        XCTAssertEqual(fsm.state, .reconnecting)
        XCTAssertTrue(retry1.contains(.startDualPipeline(homepodUID: "hp-0", localUID: "BuiltInSpeakerDevice")))
        _ = fsm.handle(.ioProcCreating)

        let localFail = fsm.handle(.pipelineFailed("transient local device start error"))
        // CRITICAL: Must NOT switch Default Output away from working HomePod onto broken local device!
        XCTAssertFalse(localFail.contains(.switchDefaultOutputToLocalFallback(localUID: "BuiltInSpeakerDevice")))
        if case .error = fsm.state {} else {
            XCTFail("Transient local-output reconnect failure must stay in .error (preserving HomePod), got \(fsm.state)")
        }

        // 3. While local was missing, HomePod ALSO changed UID -> local reappears with new HomePod UID -> MUST recover!
        let recNewHP = fsm.handle(.localDeviceReappearedWithHomePodState(homepodUID: "hp-new"))
        XCTAssertEqual(fsm.state, .reconnecting)
        XCTAssertEqual(fsm.homepodUID, "hp-new")
        XCTAssertTrue(recNewHP.contains(.restoreDefaultOutput(uid: "hp-new")))
        XCTAssertTrue(recNewHP.contains(.startDualPipeline(homepodUID: "hp-new", localUID: "BuiltInSpeakerDevice")))
        _ = fsm.handle(.ioProcCreating)
        let started = fsm.handle(.pipelineStarted)
        XCTAssertEqual(fsm.state, .calibrating)
        XCTAssertTrue(started.contains(.runAcousticCalibration))
        _ = fsm.handle(.calibrationFinished(offsetMs: 365.0))
        XCTAssertEqual(fsm.state, .active)

        // 4. Local drops, AND HomePod disappears while local is gone -> local returns alone -> falls back cleanly to local!
        _ = fsm.handle(.localDeviceDisconnected)
        let recNoHP = fsm.handle(.localDeviceReappearedWithHomePodState(homepodUID: nil))
        XCTAssertEqual(fsm.state, .fallbackLocalOnly)
        XCTAssertTrue(recNoHP.contains(.switchDefaultOutputToLocalFallback(localUID: "BuiltInSpeakerDevice")))

        // 5. HomePod later reappears from fallbackLocalOnly -> recovers cleanly!
        let hpBack = fsm.handle(.homepodReappeared(newUID: "hp-final"))
        XCTAssertEqual(fsm.state, .reconnecting)
        XCTAssertTrue(hpBack.contains(.restoreDefaultOutput(uid: "hp-final")))
        XCTAssertTrue(hpBack.contains(.startDualPipeline(homepodUID: "hp-final", localUID: "BuiltInSpeakerDevice")))
    }

    func testAcousticCalibratorRejectsStationaryEchoAliasingAndNoisyBurstSpread() {
        // 1. Stationary single-speaker room echo (d1 == d2 == 25 ms) previously fooled (-1, +1) with err == 0!
        let stationary = AcousticCalibrator.solveTwoOffsetResidual(
            offset1Ms: 75.0, deltas1Ms: [25.0, 25.0],
            offset2Ms: 125.0, deltas2Ms: [25.0, 25.0]
        )
        XCTAssertNil(stationary, "Stationary echo d1=d2=25ms must be rejected instead of aliasing into (-1,+1)")

        // 2. Wildly inconsistent intra-offset bursts [10, 140] (naive median=75) must be rejected!
        let noisyPair = AcousticCalibrator.solveTwoOffsetResidual(
            offset1Ms: 75.0, deltas1Ms: [10.0, 140.0],
            offset2Ms: 125.0, deltas2Ms: [125.0, 125.0]
        )
        XCTAssertNil(noisyPair, "Intra-offset burst pair disagreeing by 130 ms must be rejected")

        // 3. Genuine (-1, +1) crossing (e = -90ms -> d1=15, d2=35) succeeds and passes 3rd-offset check, while echo fails it
        let crossing = AcousticCalibrator.solveTwoOffsetResidual(
            offset1Ms: 75.0, deltas1Ms: [15.0, 15.1],
            offset2Ms: 125.0, deltas2Ms: [35.0, 34.9]
        )
        XCTAssertNotNil(crossing)
        XCTAssertTrue(crossing!.isCrossingRegime)
        XCTAssertEqual(crossing!.residualErrorMs, -90.0, accuracy: 0.2)

        // Real crossing at +170 ms -> |-90 + 170| = 80.0 ms
        XCTAssertTrue(AcousticCalibrator.confirmCrossingWithThirdOffset(
            solved: crossing!,
            offset3Ms: 170.0,
            deltas3Ms: [80.1, 79.9]
        ))
        // Stationary echo stays near 35 ms at +170 ms -> MUST fail 3rd-offset confirmation!
        XCTAssertFalse(AcousticCalibrator.confirmCrossingWithThirdOffset(
            solved: crossing!,
            offset3Ms: 170.0,
            deltas3Ms: [35.0, 35.1]
        ))
    }

    func testP1RingConsumerZeroHostTimeGuardAndResampledUnderrunClamp() {
        let sr = 48_000.0
        let ctx = RTContext(
            sampleRate: sr,
            initialLocalDelayFrames: 1200.0,
            initialHomePodDelayFrames: 0.0,
            localGain: 1.0,
            localMuted: false,
            useDecoupledRing: true,
            useP2: false
        )
        ctx.ring?.writeSilence(frameCount: 4096)
        let clientPtr = Unmanaged.passUnretained(ctx).toOpaque()
        let frames = 512
        var inDummy = [Float](repeating: 0, count: 2)
        var outData = [Float](repeating: 0, count: frames * 2)

        // Driver claims hostTimeValid but passes 0 -> must substitute non-zero mach_absolute_time() so it doesn't reset forever
        inDummy.withUnsafeMutableBufferPointer { inPtr in
            outData.withUnsafeMutableBufferPointer { outPtr in
                var inABL = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 0, mData: inPtr.baseAddress)
                )
                var outABL = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 2 * 4), mData: outPtr.baseAddress)
                )
                var ts = AudioTimeStamp()
                ts.mHostTime = 0
                ts.mFlags = .hostTimeValid
                _ = p1RingConsumerIOProc(0, &ts, &inABL, &ts, &outABL, &ts, clientPtr)
            }
        }
        XCTAssertNotEqual(ctx.lastConsumerHostTime.load(ordering: .relaxed), 0)

        // Resampled underrun clamp: fillFrames must remain >= 0 and finite even with ratio=1.9 on tiny available buffer
        let ring = SPSCRingBuffer(minimumCapacityFrames: 1024)
        let r = ring.makeReader()
        ring.writeSilence(frameCount: 5)
        var smallOut = [Float](repeating: 1.0, count: 32 * 2)
        _ = smallOut.withUnsafeMutableBufferPointer {
            r.readResampledInterleaved(into: $0.baseAddress!, frameCount: 32, rateRatio: 1.9)
        }
        XCTAssertGreaterThanOrEqual(r.fillFrames, 0.0)
        XCTAssertEqual(r.underrunCount, 1)
    }

    func testApplyAutoHALDelayAtomicallyResetsTrimCalibrationAndSyncsStreamLatency() {
        let sr = 48_000.0
        // 1. P1-B decoupled ring mode: start with stale 15600f latency, saved calibration offset, and +14.5ms manual trim
        let engine = DualOutputEngine()
        let ringCtx = RTContext(
            sampleRate: sr,
            initialLocalDelayFrames: 365.0 * sr / 1000.0,
            initialHomePodDelayFrames: 0.0,
            localGain: 1.0,
            localMuted: false,
            useDecoupledRing: true,
            useP2: false
        )
        let ringCfg = DualOutputConfig(
            mode: .p1DecoupledRing,
            homepodUID: "hp-test",
            localUID: "BuiltInSpeakerDevice",
            initialDelayMs: 320.0,
            manualTrimMs: 14.5,
            initialCalibratedHALOffsetMs: 24.0
        )
        engine.installTestContextForUnitTests(
            config: ringCfg,
            rtContext: ringCtx,
            sampleRate: sr,
            calibratedHALOffsetMs: 24.0,
            cachedHomePodStreamLat: 15_600,
            cachedHomePodSR: sr
        )

        let exp1 = expectation(description: "applyAutoHALDelay P1-B")
        nonisolated(unsafe) var snap1: DualOutputTelemetry?
        engine.applyAutoHALDelay(
            341.21,
            resetManualTrim: true,
            homepodStreamLatencyFrames: 17_760,
            homepodSampleRate: 48_000.0
        ) { snap in
            snap1 = snap
            exp1.fulfill()
        }
        wait(for: [exp1], timeout: 2.0)

        guard let t1 = snap1 else {
            return XCTFail("Expected telemetry snapshot from applyAutoHALDelay")
        }
        XCTAssertEqual(t1.baseDelayMs, 341.21, accuracy: 1e-6)
        XCTAssertEqual(t1.manualTrimMs, 0.0, accuracy: 1e-6)
        XCTAssertNil(engine.currentCalibratedHALOffsetMs)
        XCTAssertEqual(t1.homepodStreamLatencyFrames, 17_760)
        XCTAssertEqual(t1.homepodSampleRate, 48_000.0, accuracy: 1e-6)
        // Total target local delay in P1-B = 25ms ring + (341.21 - 25) delayLine = 341.21ms
        XCTAssertEqual(t1.targetLocalDelayMs, 341.21, accuracy: 0.05)
        XCTAssertEqual(ringCtx.delayLineLocal.targetDelaySamples / sr * 1000.0, 316.21, accuracy: 0.05)

        // 2. P2 mode with negative signed auto delay (local slower than HomePod) routes delay to HomePod delay line
        let engineP2 = DualOutputEngine()
        let p2Ctx = RTContext(
            sampleRate: sr,
            initialLocalDelayFrames: 100.0 * sr / 1000.0,
            initialHomePodDelayFrames: 0.0,
            localGain: 1.0,
            localMuted: false,
            useDecoupledRing: false,
            useP2: true
        )
        let p2Cfg = DualOutputConfig(
            mode: .p2MutedFanOut,
            homepodUID: "hp-test",
            localUID: "BuiltInSpeakerDevice",
            initialDelayMs: 100.0,
            manualTrimMs: 10.0
        )
        engineP2.installTestContextForUnitTests(
            config: p2Cfg,
            rtContext: p2Ctx,
            sampleRate: sr,
            calibratedHALOffsetMs: 5.0,
            cachedHomePodStreamLat: 15_600,
            cachedHomePodSR: sr
        )

        let exp2 = expectation(description: "applyAutoHALDelay P2")
        nonisolated(unsafe) var snap2: DualOutputTelemetry?
        engineP2.applyAutoHALDelay(
            -18.5,
            resetManualTrim: true,
            homepodStreamLatencyFrames: 15_600,
            homepodSampleRate: 48_000.0
        ) { snap in
            snap2 = snap
            exp2.fulfill()
        }
        wait(for: [exp2], timeout: 2.0)

        guard let t2 = snap2 else {
            return XCTFail("Expected telemetry snapshot from P2 applyAutoHALDelay")
        }
        XCTAssertEqual(t2.baseDelayMs, -18.5, accuracy: 1e-6)
        XCTAssertEqual(t2.manualTrimMs, 0.0, accuracy: 1e-6)
        XCTAssertNil(engineP2.currentCalibratedHALOffsetMs)
        XCTAssertEqual(t2.targetLocalDelayMs, 0.0, accuracy: 0.05)
        XCTAssertEqual(t2.targetHomePodDelayMs, 18.5, accuracy: 0.05)
    }

    func testZeroDelayLocalPassthroughToggleAndRestoreDelay() {
        let sr = 48_000.0
        let engine = DualOutputEngine()
        let ringCtx = RTContext(
            sampleRate: sr,
            initialLocalDelayFrames: 330.0 * sr / 1000.0,
            initialHomePodDelayFrames: 0.0,
            localGain: 1.0,
            localMuted: false,
            useDecoupledRing: true,
            useP2: false
        )
        let cfg = DualOutputConfig(
            mode: .p1DecoupledRing,
            homepodUID: "hp-test",
            localUID: "BuiltInSpeakerDevice",
            initialDelayMs: 325.0,
            manualTrimMs: 5.0
        )
        engine.installTestContextForUnitTests(
            config: cfg,
            rtContext: ringCtx,
            sampleRate: sr,
            cachedHomePodStreamLat: 15_600,
            cachedHomePodSR: sr
        )

        // 1. Toggle into Mac-only zero-delay passthrough -> delay line drops straight to 0 ms (ring 25 ms remains)
        let expOn = expectation(description: "passthrough ON")
        nonisolated(unsafe) var snapOn: DualOutputTelemetry?
        engine.setZeroDelayLocalPassthrough(true) { snap in
            snapOn = snap
            expOn.fulfill()
        }
        wait(for: [expOn], timeout: 2.0)

        guard let tOn = snapOn else { return XCTFail("Expected telemetry on passthrough enable") }
        XCTAssertTrue(tOn.zeroDelayLocalPassthrough)
        XCTAssertTrue(engine.isZeroDelayLocalPassthrough)
        XCTAssertEqual(ringCtx.delayLineLocal.targetDelaySamples, 0.0, accuracy: 1e-6)
        // Base delay and manual trim are preserved untouched while in Mac-only passthrough
        XCTAssertEqual(tOn.baseDelayMs, 325.0, accuracy: 1e-6)
        XCTAssertEqual(tOn.manualTrimMs, 5.0, accuracy: 1e-6)
        XCTAssertEqual(tOn.targetLocalDelayMs, 25.0, accuracy: 0.05)

        // 2. Toggle back to Dual Sync -> delay line smoothly restores to exact 330.0 - 25.0 = 305.0 ms!
        let expOff = expectation(description: "passthrough OFF")
        nonisolated(unsafe) var snapOff: DualOutputTelemetry?
        engine.setZeroDelayLocalPassthrough(false) { snap in
            snapOff = snap
            expOff.fulfill()
        }
        wait(for: [expOff], timeout: 2.0)

        guard let tOff = snapOff else { return XCTFail("Expected telemetry on passthrough disable") }
        XCTAssertFalse(tOff.zeroDelayLocalPassthrough)
        XCTAssertFalse(engine.isZeroDelayLocalPassthrough)
        XCTAssertEqual(ringCtx.delayLineLocal.targetDelaySamples / sr * 1000.0, 305.0, accuracy: 0.05)
        XCTAssertEqual(tOff.targetLocalDelayMs, 330.0, accuracy: 0.05)
    }
}
