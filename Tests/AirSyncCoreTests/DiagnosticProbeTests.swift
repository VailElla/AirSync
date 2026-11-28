import AudioToolbox
import Foundation
import XCTest
@testable import AirSyncCore

/// Pure failure-path/clock-math models. These do not claim real HAL teardown,
/// TCC, device capture or acoustic validation.
final class DiagnosticProbeTests: XCTestCase {
    func testDurationsRejectNonfiniteValuesBeforeAllocationOrSleep() {
        for invalid in [Double.nan, .infinity, -.infinity, -1, 0, 601, Double.greatestFiniteMagnitude] {
            XCTAssertThrowsError(try DiagnosticProbeSupport.validateDuration(invalid))
        }
        for valid in [0.05, 10, 600] {
            XCTAssertNoThrow(try DiagnosticProbeSupport.validateDuration(valid))
        }
    }

    func testRelativeClockDriftNormalizesDifferentNominalRates() {
        XCTAssertEqual(DiagnosticProbeSupport.relativeDriftPPM(
            airplayRate: 48_000, airplayNominal: 48_000,
            localRate: 44_100, localNominal: 44_100)!, 0, accuracy: 1e-8)
        XCTAssertEqual(DiagnosticProbeSupport.relativeDriftPPM(
            airplayRate: 48_000 * 1.000010, airplayNominal: 48_000,
            localRate: 44_100, localNominal: 44_100)!, 10, accuracy: 1e-6)
        XCTAssertEqual(DiagnosticProbeSupport.relativeDriftPPM(
            airplayRate: 48_000 * 1.000010, airplayNominal: 48_000,
            localRate: 44_100 * 1.000010, localNominal: 44_100)!, 0, accuracy: 1e-6)
        for invalid in [Double.nan, .infinity, -.infinity, 0, -1] {
            XCTAssertNil(DiagnosticProbeSupport.relativeDriftPPM(
                airplayRate: invalid, airplayNominal: 48_000,
                localRate: 44_100, localNominal: 44_100))
        }
    }

    func testCaptureGateRequiresOldCallbackToDrainAndRejectsLateEntry() {
        let gate = DiagnosticCaptureGate()
        XCTAssertTrue(gate.enter())
        XCTAssertFalse(gate.deactivateAndWait(timeout: 0), "A callback still owns the mutable capture buffer")
        XCTAssertFalse(gate.enter(), "A late callback must not mutate a deactivated capture")
        gate.leave()
        XCTAssertTrue(gate.deactivateAndWait(timeout: 0))
        XCTAssertFalse(gate.enter())
    }

    func testRetainedClientDataOnlyReleasesAfterConfirmedUnregistration() {
        final class Context {}
        var context: Context? = Context()
        weak var observed = context
        let lease = DiagnosticCallbackLease(context!)
        context = nil
        XCTAssertNotNil(observed)
        lease.finish(unregistered: false)
        XCTAssertNotNil(observed, "A teardown failure must retain HAL clientData")
        lease.finish(unregistered: true)
        XCTAssertNil(observed)
        lease.finish(unregistered: true) // Idempotent successful cleanup must not over-release.
    }

    func testProbeFloatFormatsRejectUnsafeInterpretations() {
        func format(rate: Double = 48_000, flags: UInt32 = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                    channels: UInt32 = 2, bits: UInt32 = 32, bytes: UInt32 = 8) -> ASBDInfo {
            ASBDInfo(from: AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: flags, mBytesPerPacket: bytes, mFramesPerPacket: 1,
                mBytesPerFrame: bytes, mChannelsPerFrame: channels, mBitsPerChannel: bits, mReserved: 0))
        }
        XCTAssertTrue(DiagnosticProbeSupport.supportsFloatIO(format()))
        XCTAssertTrue(DiagnosticProbeSupport.supportsFloatIO(format(
            flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved, bytes: 4)))
        XCTAssertFalse(DiagnosticProbeSupport.supportsFloatIO(format(rate: .nan)))
        XCTAssertFalse(DiagnosticProbeSupport.supportsFloatIO(format(rate: .infinity)))
        XCTAssertFalse(DiagnosticProbeSupport.supportsFloatIO(format(channels: 0)))
        XCTAssertFalse(DiagnosticProbeSupport.supportsFloatIO(format(channels: UInt32.max)))
        XCTAssertFalse(DiagnosticProbeSupport.supportsFloatIO(format(flags: kAudioFormatFlagIsSignedInteger, bits: 16)))
        XCTAssertFalse(DiagnosticProbeSupport.supportsFloatIO(format(flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian)))
        XCTAssertFalse(DiagnosticProbeSupport.supportsFloatIO(format(bytes: 4)))
    }
}
