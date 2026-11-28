import AudioToolbox
import CoreAudio
import Foundation
import XCTest
@testable import AirSyncCore

final class EngineLifecycleRegressionTests: XCTestCase {
    func testStoppedAndSleepingSessionsRejectLateStartupAndCalibration() {
        for sleep in [false, true] {
            var state = SyncStateMachine()
            _ = state.handle(.userStart(homepodUID: "selected", localUID: "local", initialDefaultUID: "selected"))
            _ = state.handle(.pipelineStarted)
            _ = state.handle(.calibrationRequested)
            _ = state.handle(sleep ? .systemWillSleep : .userStop)
            let expected = state.state
            XCTAssertTrue(state.handle(.pipelineStarted).isEmpty)
            XCTAssertTrue(state.handle(.calibrationFinished(offsetMs: 350)).isEmpty)
            XCTAssertTrue(state.handle(.pipelineFailed("old request")).isEmpty)
            XCTAssertTrue(state.handle(.audioSignalDetected).isEmpty)
            XCTAssertEqual(state.state, expected)
            XCTAssertEqual(state.calibrationCount, 0)
            XCTAssertNil(state.lastCalibratedDelayMs)
        }
    }

    func testInvalidCalibrationCannotChangeActiveStateOrInjectNaN() {
        var state = SyncStateMachine()
        _ = state.handle(.userStart(homepodUID: "hp", localUID: "local", initialDefaultUID: "hp"))
        _ = state.handle(.pipelineStarted)
        XCTAssertTrue(state.handle(.calibrationFinished(offsetMs: 10)).isEmpty)
        _ = state.handle(.calibrationRequested)
        for invalid in [Double.nan, .infinity, -.infinity, 3001, -3001] {
            XCTAssertTrue(state.handle(.calibrationFinished(offsetMs: invalid)).isEmpty)
            XCTAssertEqual(state.state, .calibrating)
        }
        XCTAssertEqual(state.calibrationCount, 0)
        XCTAssertTrue(state.handle(.calibrationFinished(offsetMs: 310)).contains(.applyCalibratedDelayMs(310)))
    }

    func testFormatChangeCancelsCalibrationAndUsesReconnectLifecycle() {
        var state = SyncStateMachine()
        _ = state.handle(.userStart(homepodUID: "hp", localUID: "local", initialDefaultUID: "hp"))
        _ = state.handle(.pipelineStarted)
        _ = state.handle(.calibrationRequested)
        XCTAssertTrue(state.handle(.sampleRateChanged(newRate: .nan)).isEmpty)
        let actions = state.handle(.sampleRateChanged(newRate: 44_100))
        XCTAssertTrue(actions.contains(.warmRestartPipeline(reason: "sampleRateChanged(44100)")))
        XCTAssertEqual(state.state, .reconnecting)
        XCTAssertTrue(state.handle(.calibrationFinished(offsetMs: 300)).isEmpty)
        _ = state.handle(.ioProcCreating)
        _ = state.handle(.pipelineStarted)
        XCTAssertEqual(state.state, .calibrating)
    }

    func testCanceledGenerationCannotBeRevivedByNewStart() {
        let session = EngineOperationEpoch()
        let first = session.advance()
        XCTAssertTrue(session.matches(first))
        let stop = session.advance()
        let replacement = session.advance()
        XCTAssertFalse(session.matches(first))
        XCTAssertFalse(session.matches(stop))
        XCTAssertTrue(session.matches(replacement))
    }

    func testIndependentPipelineAndCalibrationGenerationsRejectOldCleanup() {
        let pipeline = EngineOperationEpoch()
        let calibration = EngineOperationEpoch()
        let firstPipeline = pipeline.advance()
        let oldMeasurement = calibration.advance()
        pipeline.advance() // teardown, including while old afplay/microphone is still unwinding
        let newMeasurement = calibration.advance()
        XCTAssertFalse(pipeline.matches(firstPipeline))
        XCTAssertFalse(calibration.matches(oldMeasurement))
        XCTAssertTrue(calibration.matches(newMeasurement))
    }

    func testMonitorSerializesConcurrentRestartAndStopWithoutDuplicates() {
        let monitor = HALMonitor { _ in }
        DispatchQueue.concurrentPerform(iterations: 24) { iteration in
            if iteration.isMultiple(of: 3) { monitor.stop() }
            else { monitor.startWatchingSystem() }
        }
        monitor.startWatchingSystem()
        XCTAssertLessThanOrEqual(monitor.activeListenerCount, 4)
        monitor.stop()
        XCTAssertEqual(monitor.activeListenerCount, 0)
        monitor.stop()
        XCTAssertEqual(monitor.activeListenerCount, 0)
    }

    func testRouteMonitorIncludesStreamReplacementSafetyOffsetAndGlobalBufferSize() {
        let properties = HALMonitor.deviceProperties(includeVolume: false)
        XCTAssertTrue(properties.contains { $0.0 == kAudioDevicePropertyStreams })
        XCTAssertTrue(properties.contains { $0.0 == kAudioDevicePropertySafetyOffset })
        XCTAssertTrue(properties.contains {
            $0.0 == kAudioDevicePropertyBufferFrameSize && $0.1 == kAudioObjectPropertyScopeGlobal
        })
        XCTAssertEqual(Set(properties.map { $0.0 }).count, properties.count)
    }

    func testNominalSampleRateAcceptsContinuousRangesAndRejectsNonfiniteRates() {
        let continuous = [AudioValueRange(mMinimum: 8_000, mMaximum: 192_000)]
        XCTAssertTrue(HALProber.sampleRate(48_000, isSupportedBy: continuous))
        XCTAssertFalse(HALProber.sampleRate(384_000, isSupportedBy: continuous))
        XCTAssertFalse(HALProber.sampleRate(.nan, isSupportedBy: continuous))
        let discrete = [AudioValueRange(mMinimum: 44_100, mMaximum: 44_100),
                        AudioValueRange(mMinimum: 48_000, mMaximum: 48_000)]
        XCTAssertFalse(HALProber.sampleRate(96_000, isSupportedBy: discrete))
    }

    func testFloatIORejectsIntegerAndBigEndianBuffersBeforeStartingIOProc() {
        func format(flags: UInt32, bits: UInt32) -> ASBDInfo {
            ASBDInfo(from: AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: flags, mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
                mChannelsPerFrame: 2, mBitsPerChannel: bits, mReserved: 0))
        }
        XCTAssertTrue(DualOutputEngine.supportsFloatIO(format(flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, bits: 32)))
        XCTAssertFalse(DualOutputEngine.supportsFloatIO(format(flags: kAudioFormatFlagIsSignedInteger, bits: 16)))
        XCTAssertFalse(DualOutputEngine.supportsFloatIO(format(flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian, bits: 32)))
    }
}
