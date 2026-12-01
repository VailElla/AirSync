import Synchronization
import XCTest
@testable import AirSyncCore

final class CalibrationBurstPlaybackTests: XCTestCase {
    func testTapWindowDistinguishesChirpFromOtherPlaybackAcrossBursts() throws {
        let rate = 48_000.0
        let frames = 512
        let ctx = RTContext(sampleRate: rate, initialLocalDelayFrames: 0, initialHomePodDelayFrames: 0,
                            localGain: 1, localMuted: false, useDecoupledRing: false, useP2: false)
        func count() -> UInt64 { ctx.calibrationActiveFrames.load(ordering: .relaxed) }
        var window = CalibrationTapWindow(baseline: count(), maximumBurstActivity:
            CalibrationTapWindow.maximumBurstFrames(sampleRate: rate, blockFrames: frames))
        for _ in 0..<40 { ctx.recordTapPeak(0.00003, frames: frames) }
        try window.requireQuiet(at: count())
        for _ in 0..<13 { ctx.recordTapPeak(0.3, frames: frames) }
        XCTAssertEqual(try window.finishBurst(at: count()), UInt64(13 * frames))
        try window.requireQuiet(at: count())
        ctx.recordTapPeak(0.08, frames: frames)
        XCTAssertThrowsError(try window.requireQuiet(at: count()))
        for _ in 0..<40 { ctx.recordTapPeak(0.08, frames: frames) }
        XCTAssertThrowsError(try window.finishBurst(at: count())) {
            guard case AcousticCalibrationError.otherAudioPlaying = $0 else { return XCTFail("Unexpected error \($0)") }
        }
    }

    func testLiveCalibrationRejectsPlaybackBeforeTheMicrophoneOrProbes() {
        let activity = Atomic<UInt64>(0)
        XCTAssertThrowsError(try AcousticCalibrator.runLiveCalibration(currentBaseDelayMs: 300,
            capturedSignalCount: { activity.wrappingAdd(1, ordering: .relaxed).newValue },
            isCancelled: { false }, setProbeOffsetMs: { XCTAssertEqual($0, 0) })) {
            guard case AcousticCalibrationError.otherAudioPlaying = $0 else { return XCTFail("Unexpected error \($0)") }
        }
    }

    func testOnlyKnownLowSpeakerVolumesBlockCalibrationAtPreflight() throws {
        func check(_ hp: Float?, _ mac: Float?, muted: Bool = false) throws {
            let snapshot = VolumeSnapshot(primaryAvailable: hp != nil, primaryVolume: hp ?? 0, primaryMuted: muted,
                localAvailable: mac != nil, localVolume: mac ?? 0, localMuted: false, masterVolume: 1,
                syncEnabled: false, balanceOffset: 0, shouldMirrorMuteToLocal: false)
            try CalibrationReadiness.checkOutputLevels(snapshot, localMuted: false, localGain: 1)
        }
        for (hp, mac, speakers): (Float, Float, String) in [
            (0.09, 0.4, "HomePod"), (0.6, 0.02, "Mac"), (0.01, 0.01, "HomePod / Mac"),
        ] {
            XCTAssertThrowsError(try check(hp, mac)) {
                guard case AcousticCalibrationError.outputVolumeTooLow(let target) = $0 else { return XCTFail("Expected low volume") }
                XCTAssertEqual(target, speakers)
            }
        }
        try check(0.10, nil)
        try check(nil, 0.10)
        XCTAssertThrowsError(try check(nil, 0.3, muted: true)) {
            guard case AcousticCalibrationError.localMutedOrZeroGain = $0 else { return XCTFail("Expected mute") }
        }
    }

    func testValidArrivalsSurvivePlayerDrainingBeyondCapture() throws {
        var time = 0.0
        var captureEnded = 0.0
        let result = try CalibrationBurstPlayback.observe(acousticTail: 0.8,
            exitStatus: { time >= 1.95 ? 0 : nil }, tapHasSignal: { time >= 0.2 }, isCancelled: { false },
            finishCapture: { captureEnded = time; return [87.0] }, now: { time }, sleep: { time += $0 })
        XCTAssertEqual(captureEnded, 1.45, accuracy: 0.011)
        XCTAssertGreaterThanOrEqual(time, 1.95)
        XCTAssertEqual(result.gaps, [87.0])
        XCTAssertFalse(result.playerStillDraining)
    }

    func testLateTapOnsetLeavesTimeForBothAcousticArrivals() throws {
        var time = 0.0
        let result = try CalibrationBurstPlayback.observe(acousticTail: 0.8,
            exitStatus: { time >= 2.0 ? 0 : nil }, tapHasSignal: { time >= 1.9 }, isCancelled: { false },
            finishCapture: { time >= 2.69 ? [125.0] : [] }, now: { time }, sleep: { time += $0 })
        XCTAssertEqual(result.gaps, [125.0])
        XCTAssertLessThan(time, 2.75)
    }

    func testHungPlayerNeedsIndependentAcousticEvidence() throws {
        for gaps in [nil, [], [125.0]] as [[Double]?] {
            var time = 0.0
            do {
                let result = try CalibrationBurstPlayback.observe(acousticTail: 0.8,
                    exitStatus: { nil }, tapHasSignal: { gaps != nil }, isCancelled: { false },
                    finishCapture: { gaps }, now: { time }, sleep: { time += $0 })
                XCTAssertEqual(result.gaps, [125.0])
                XCTAssertTrue(result.playerStillDraining)
            } catch AcousticCalibrationError.playerTimedOut {
                XCTAssertTrue(gaps?.isEmpty ?? true)
            }
            XCTAssertEqual(time, 4.5, accuracy: 0.011)
        }
    }

    func testPlayerErrorAndCancellationRemainDistinctDuringDrain() {
        for cancel in [false, true] {
            var time = 0.0
            XCTAssertThrowsError(try CalibrationBurstPlayback.observe(acousticTail: 0.75,
                exitStatus: { !cancel && time >= 2 ? 17 : nil }, tapHasSignal: { true },
                isCancelled: { cancel && time >= 2 }, finishCapture: { [75] },
                now: { time }, sleep: { time += $0 })) {
                    switch $0 {
                    case AcousticCalibrationError.cancelled: XCTAssertTrue(cancel)
                    case AcousticCalibrationError.playerExited(17): XCTAssertFalse(cancel)
                    default: XCTFail("Unexpected error \($0)")
                    }
                }
            XCTAssertLessThan(time, 2.02)
        }
    }
}
