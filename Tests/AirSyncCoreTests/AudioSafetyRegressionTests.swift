import CoreAudio
import Foundation
import Synchronization
import XCTest
@testable import AirSyncCore

final class AudioSafetyRegressionTests: XCTestCase {
    func testHardwareUnmuteReopensLocalPlaybackUnlessSoftMuted() {
        func snapshot(muted: Bool) -> VolumeSnapshot {
            VolumeSnapshot(primaryAvailable: true, primaryVolume: 0.3, primaryMuted: false,
                           localAvailable: true, localVolume: 0.3, localMuted: muted,
                           masterVolume: 0.3, syncEnabled: true, balanceOffset: 0, shouldMirrorMuteToLocal: false)
        }
        let config = DualOutputConfig(homepodUID: "hp", localUID: "local")
        XCTAssertTrue(snapshot(muted: true).mutesLocalPlayback(softwareMuted: config.localMuted))
        XCTAssertFalse(snapshot(muted: false).mutesLocalPlayback(softwareMuted: config.localMuted))
        XCTAssertTrue(snapshot(muted: false).mutesLocalPlayback(softwareMuted: true))
    }

    func testMacOnlyMuteRestoresRawStateAndRetainsFailedRestore() {
        var override = PrimaryMuteOverride()
        var muted = false
        XCTAssertTrue(override.silence(read: { muted }, write: { muted = $0; return true }))
        XCTAssertTrue(muted)
        XCTAssertEqual(override.previousMute, false)
        XCTAssertFalse(override.restore(read: { muted }, write: { _ in false }))
        XCTAssertTrue(override.isActive)
        XCTAssertTrue(override.restore(read: { muted }, write: { muted = $0; return true }))
        XCTAssertFalse(muted)
        XCTAssertFalse(override.isActive)
    }

    func testMacOnlyMuteRequiresReadableHardwareAndPreservesExistingMute() {
        var override = PrimaryMuteOverride()
        XCTAssertFalse(override.silence(read: { nil }, write: { _ in XCTFail("Missing mute"); return false }))
        XCTAssertFalse(override.isActive)
        XCTAssertTrue(override.silence(read: { true }, write: { _ in XCTFail("Already muted"); return false }))
        XCTAssertTrue(override.restore(read: { true }, write: { _ in XCTFail("Preserve mute"); return false }))
        XCTAssertFalse(override.isActive)
    }

    func testUnchangedHALNotificationsPreserveIndependentControls() {
        let decision = VolumeMirrorDecision(
            previousVolume: 0.4, previousMute: false, volume: 0.4, mute: false,
            initial: false, volumeEcho: false, muteEcho: false, independentlyMuted: false
        )
        XCTAssertFalse(decision.volume)
        XCTAssertFalse(decision.mute)
    }

    func testExternalVolumeStepDoesNotUnmuteIndependentLocalMute() {
        let decision = VolumeMirrorDecision(
            previousVolume: 0.4, previousMute: false, volume: 0.5, mute: false,
            initial: false, volumeEcho: false, muteEcho: false, independentlyMuted: false
        )
        XCTAssertTrue(decision.volume)
        XCTAssertFalse(decision.mute)
    }

    func testExternalMuteDoesNotOverwriteLocalVolumeBalance() {
        let decision = VolumeMirrorDecision(
            previousVolume: 0.4, previousMute: false, volume: 0.4, mute: true,
            initial: false, volumeEcho: false, muteEcho: false, independentlyMuted: false
        )
        XCTAssertFalse(decision.volume)
        XCTAssertTrue(decision.mute)
    }

    func testIndependentHomePodZeroVolumeDoesNotMuteLocalPath() {
        let decision = VolumeMirrorDecision(
            previousVolume: 0.4, previousMute: false, volume: 0, mute: false,
            initial: false, volumeEcho: true, muteEcho: false, independentlyMuted: false
        )
        XCTAssertFalse(decision.volume)
        XCTAssertFalse(decision.mute)
    }

    func testIndependentPrimaryMuteSurvivesEchoGuardExpiry() {
        let decision = VolumeMirrorDecision(
            previousVolume: 0.4, previousMute: false, volume: 0.4, mute: true,
            initial: false, volumeEcho: false, muteEcho: false, independentlyMuted: true
        )
        XCTAssertFalse(decision.volume)
        XCTAssertFalse(decision.mute)
    }

    func testKeyboardVolumeZeroAndBackMirrorsSilenceTransition() {
        for (before, after) in [(Float(0.4), Float(0)), (Float(0), Float(0.4))] {
            let decision = VolumeMirrorDecision(
                previousVolume: before, previousMute: false, volume: after, mute: false,
                initial: false, volumeEcho: false, muteEcho: false, independentlyMuted: false
            )
            XCTAssertTrue(decision.volume)
            XCTAssertTrue(decision.mute)
        }
    }

    func testUnavailableHardwareIsNotAnUnmuteEvent() {
        let decision = VolumeMirrorDecision(
            previousVolume: 0.4, previousMute: true, volume: nil, mute: nil,
            initial: false, volumeEcho: false, muteEcho: false, independentlyMuted: false
        )
        XCTAssertFalse(decision.volume)
        XCTAssertFalse(decision.mute)
    }

    func testIdleControllerRejectsWritesDuringEngineOwnership() {
        let controller = SystemVolumeController()
        // Deliberately invalid IDs: no real device is modified, even if the guard regresses.
        controller.configure(primaryDeviceID: UInt32.max - 1, localDeviceID: UInt32.max - 2,
                             syncEnabled: true, isEngineActive: true)
        let before = controller.currentSnapshot()
        controller.setMasterVolume(0.8)
        controller.setMasterMute(true)
        controller.setPrimaryVolume(0.8)
        controller.setPrimaryMute(true)
        controller.setLocalVolume(0.8)
        controller.setLocalMute(true)
        controller.alignEqual()
        XCTAssertEqual(controller.currentSnapshot(), before)
        controller.stop()
        XCTAssertFalse(controller.currentSnapshot().primaryAvailable)
        XCTAssertFalse(controller.currentSnapshot().localAvailable)
    }

    func testOversizedReadNeverReturnsOverwrittenRingHistory() {
        let ring = SPSCRingBuffer(minimumCapacityFrames: 1024)
        let reader = ring.makeReader()
        let input = (0..<1500).map { Float($0 + 1) }
        input.withUnsafeBufferPointer { ring.writeInterleaved(from: $0.baseAddress!, frameCount: input.count, channels: 1) }
        var output = [Float](repeating: -1, count: 4096)
        let read = output.withUnsafeMutableBufferPointer {
            reader.readInterleaved(into: $0.baseAddress!, frameCount: 2048)
        }
        XCTAssertGreaterThan(read, 0)
        XCTAssertLessThan(read, ring.capacityFrames)
        for i in 1..<read {
            XCTAssertEqual(output[2 * i] - output[2 * (i - 1)], 1)
            XCTAssertEqual(output[2 * i], output[2 * i + 1])
        }
        XCTAssertTrue(output[(2 * read)...].allSatisfy { $0 == 0 })
    }

    func testConcurrentOverrunCannotTearStereoFrames() {
        let ring = SPSCRingBuffer(minimumCapacityFrames: 1024)
        let reader = ring.makeReader()
        let group = DispatchGroup()
        let corrupted = Atomic<Bool>(false)
        let heardFrames = Atomic<Bool>(false)
        group.enter()
        DispatchQueue(label: "audio-safety.producer").async {
            var input = [Float](repeating: 0, count: 1600 * 2)
            for block in 0..<2000 {
                for i in 0..<1600 {
                    let sample = Float((block * 1600 + i) % 65536 + 1)
                    input[2 * i] = sample
                    input[2 * i + 1] = -sample
                }
                input.withUnsafeBufferPointer { ring.writeInterleaved(from: $0.baseAddress!, frameCount: 1600) }
            }
            group.leave()
        }
        group.enter()
        DispatchQueue(label: "audio-safety.consumer").async {
            var output = [Float](repeating: 0, count: 256 * 2)
            for _ in 0..<9000 {
                let count = output.withUnsafeMutableBufferPointer {
                    reader.readInterleaved(into: $0.baseAddress!, frameCount: 256)
                }
                if count > 0 { heardFrames.store(true, ordering: .relaxed) }
                for i in 0..<count where output[2 * i] != -output[2 * i + 1] {
                    corrupted.store(true, ordering: .relaxed)
                }
            }
            group.leave()
        }
        XCTAssertEqual(group.wait(timeout: .now() + 20), .success)
        XCTAssertFalse(corrupted.load(ordering: .relaxed))
        XCTAssertTrue(heardFrames.load(ordering: .relaxed))
    }

    func testNonFiniteASRCRatioFallsBackToExactRate() {
        let ring = SPSCRingBuffer(minimumCapacityFrames: 2048)
        let reader = ring.makeReader()
        let input = (0..<512).map { Float($0) }
        input.withUnsafeBufferPointer { ring.writeInterleaved(from: $0.baseAddress!, frameCount: input.count, channels: 1) }
        var output = [Float](repeating: 0, count: 256)
        let read = output.withUnsafeMutableBufferPointer {
            reader.readResampledInterleaved(into: $0.baseAddress!, frameCount: 128, rateRatio: .nan)
        }
        XCTAssertEqual(read, 128)
        XCTAssertEqual(output[254], 127)
    }

    func testNonFiniteDelayGainAndDriftConfigurationStayFinite() {
        let delay = FractionalDelayLine(initialDelaySamples: .nan, slewThresholdSamples: .nan, maxSlewPerSample: .nan)
        XCTAssertEqual(delay.targetDelaySamples, 0)
        delay.reset(toDelaySamples: .infinity)
        XCTAssertEqual(delay.activeDelaySamples, 0)
        let gain = GainSmoother(initialGain: .nan, targetGain: .infinity, rampMs: .nan, sampleRate: .nan)
        var samples = [Float](repeating: 1, count: 256)
        samples.withUnsafeMutableBufferPointer { gain.applyInterleaved(buffer: $0.baseAddress!, frameCount: 128) }
        XCTAssertTrue(samples.allSatisfy { $0.isFinite })
        let drift = ClockDriftController(config: DriftControllerConfig(
            sampleRate: .nan, targetFillFrames: .nan, errorFilterTauSeconds: .nan,
            kp: .nan, ki: .nan, maxCorrectionPPM: .nan
        ))
        XCTAssertTrue(drift.update(currentFillFrames: 2400, dtSeconds: 0.01).isFinite)
        XCTAssertTrue(drift.telemetry.filteredErrorMs.isFinite)
    }

    func testInvalidAcousticInputsFailBeforeMicrophoneAccess() {
        XCTAssertThrowsError(try AcousticCalibrator.runLiveTwoOffsetCalibration(
            currentBaseDelayMs: .nan, isCancelled: { false }, setProbeOffsetMs: { _ in }
        )) { error in
            guard case AcousticCalibrationError.invalidConfiguration = error else {
                return XCTFail("Expected invalidConfiguration, received \(error)")
            }
        }
        XCTAssertThrowsError(try AcousticCalibrator.runLiveTwoOffsetCalibration(
            currentBaseDelayMs: 300, isCancelled: { true }, setProbeOffsetMs: { _ in }
        )) { error in
            guard case AcousticCalibrationError.cancelled = error else {
                return XCTFail("Expected cancellation, received \(error)")
            }
        }
    }

    func testCorrelatorRejectsNonFiniteParametersWithoutTrapping() {
        XCTAssertTrue(AcousticCorrelator.generateLogChirp(sampleRate: .nan).isEmpty)
        XCTAssertTrue(AcousticCorrelator.generateLogChirp(sampleRate: 48_000, fStart: 0).isEmpty)
        XCTAssertTrue(AcousticCorrelator.correlate(recording: [0, .nan, 0], template: [1], sampleRate: 48_000).isEmpty)
        XCTAssertTrue(AcousticCorrelator.correlate(recording: [1, 0, 0], template: [1], sampleRate: 48_000, maxPeaks: -1).isEmpty)
        XCTAssertTrue(AcousticCorrelator.correlate(recording: [1, 0, 0], template: [1], sampleRate: 48_000, searchStartMs: .infinity).isEmpty)
        XCTAssertNil(AcousticCalibrator.solveTwoOffsetResidual(
            offset1Ms: 75, deltas1Ms: [75], offset2Ms: .infinity, deltas2Ms: [125]
        ))
    }

    func testWAVEncoderSanitizesNonFiniteSamples() {
        let data = AcousticCalibrator.encodeStereoPCM16WAV(monoSamples: [.nan, .infinity, -.infinity], sampleRate: 48_000)
        XCTAssertEqual(data.count, 56)
        XCTAssertTrue(data.dropFirst(44).allSatisfy { $0 == 0 })
    }
}
