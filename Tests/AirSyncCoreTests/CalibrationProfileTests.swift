import Foundation
import XCTest
@testable import AirSyncCore

final class CalibrationProfileTests: XCTestCase {
    private func context(receiver: String = "receiver-a", uid: String = "airplay-a",
                         local: String = "built-in", mode: RoutingMode = .p1DecoupledRing,
                         rate: Double = 48_000, buffer: UInt32 = 128, version: Int = 1) -> CalibrationProfileContext {
        CalibrationProfileContext(receiverIdentity: receiver, homePodUID: uid, localUID: local, mode: mode,
                                  homePodSampleRate: rate, localSampleRate: 48_000,
                                  homePodChannels: 2, localChannels: 2,
                                  homePodBufferFrames: buffer, localBufferFrames: 512, algorithmVersion: version)
    }

    private func withStore(_ body: (CalibrationProfileStore, UserDefaults) -> Void) {
        let suite = "AirSync.CalibrationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        body(CalibrationProfileStore(defaults: defaults), defaults)
    }

    func testCalibrationIsIsolatedByPhysicalReceiverPairModeAndFormat() {
        withStore { store, _ in
            let now = Date()
            XCTAssertTrue(store.save(offsetMs: -6.5, for: context(), now: now))
            XCTAssertEqual(store.offset(for: context(), now: now), -6.5)
            for other in [context(receiver: "receiver-b"), context(uid: "new-uid"),
                          context(local: "headphones"), context(mode: .p1SingleAggregate),
                          context(rate: 44_100), context(buffer: 256), context(version: 2)] {
                XCTAssertNil(store.offset(for: other, now: now))
            }
        }
    }

    func testExpiryFutureTimestampAndInvalidOffsetsAreRejected() {
        withStore { store, _ in
            let now = Date()
            XCTAssertTrue(store.save(offsetMs: 1.25, for: context(), now: now))
            XCTAssertNil(store.offset(for: context(), now: now.addingTimeInterval(-1)))
            XCTAssertNil(store.offset(for: context(), now: now.addingTimeInterval(CalibrationProfileStore.maximumAge + 1)))
            XCTAssertFalse(store.save(offsetMs: .nan, for: context()))
            XCTAssertFalse(store.save(offsetMs: .infinity, for: context()))
            XCTAssertFalse(store.save(offsetMs: 3001, for: context()))
            XCTAssertFalse(store.save(offsetMs: 1, for: context(rate: 0)))
        }
    }

    func testInvalidationRemovesPairVariantsAndPreservesOtherReceivers() {
        withStore { store, _ in
            store.save(offsetMs: 1, for: context())
            store.save(offsetMs: 2, for: context(buffer: 256))
            store.save(offsetMs: 3, for: context(receiver: "receiver-b"))
            store.invalidate(context())
            XCTAssertNil(store.offset(for: context()))
            XCTAssertNil(store.offset(for: context(buffer: 256)))
            XCTAssertEqual(store.offset(for: context(receiver: "receiver-b")), 3)
        }
    }

    func testCorruptAndLegacyUnscopedPreferencesNeverApply() {
        withStore { store, defaults in
            defaults.set(123.0, forKey: "airsync.calibratedHALOffsetMs.p1DecoupledRing")
            XCTAssertNil(store.offset(for: context()))
            defaults.set(Data("bad json".utf8), forKey: CalibrationProfileStore.storageKey)
            XCTAssertNil(store.offset(for: context()))
            XCTAssertTrue(store.save(offsetMs: -2, for: context()))
            XCTAssertEqual(store.offset(for: context()), -2)
        }
    }

    func testResetOneOutputLeavesOtherOutputTrimAndCalibrationIntact() {
        withStore { store, _ in
            let phones = context(local: "phones")
            let mac = context(local: "mac")
            let revision = store.revision(for: mac)
            store.save(offsetMs: 3, for: phones)
            store.saveManualTrim(2.5, for: phones)
            store.save(offsetMs: -4, for: mac)
            store.saveManualTrim(-1.5, for: mac)
            store.invalidate(mac)
            XCTAssertNil(store.offset(for: mac))
            XCTAssertNil(store.manualTrim(for: mac))
            XCTAssertFalse(store.saveManualTrim(4, for: mac, expectedRevision: revision))
            XCTAssertEqual(store.offset(for: phones), 3)
            XCTAssertEqual(store.manualTrim(for: phones), 2.5)
        }
    }

    func testManualTrimIsScopedAndInvalidatedWithCalibration() {
        withStore { store, defaults in
            defaults.set(49, forKey: "airsync.manualTrimMs")
            XCTAssertNil(store.manualTrim(for: context()))
            store.saveManualTrim(-2.5, for: context())
            XCTAssertEqual(store.manualTrim(for: context()), -2.5)
            XCTAssertNil(store.manualTrim(for: context(receiver: "receiver-b")))
            XCTAssertNil(store.manualTrim(for: context(mode: .p1SingleAggregate)))
            XCTAssertNil(store.manualTrim(for: context(local: "USB")))
            store.invalidate(context())
            XCTAssertNil(store.manualTrim(for: context()))
        }
    }

    func testLateAcknowledgementCannotResurrectAnInvalidatedProfileAcrossFormats() {
        withStore { store, _ in
            let original = context()
            let changedFormat = context(buffer: 256)
            let otherReceiver = context(receiver: "receiver-b")
            let pending = store.revision(for: original)
            let otherPending = store.revision(for: otherReceiver)
            XCTAssertTrue(store.saveManualTrim(4, for: original, expectedRevision: pending))
            store.invalidate(changedFormat)
            // These represent already completed engine operations whose UI ACK was delayed.
            XCTAssertFalse(store.saveManualTrim(4, for: original, expectedRevision: pending))
            XCTAssertFalse(store.save(offsetMs: 7, for: changedFormat, expectedRevision: pending))
            XCTAssertNil(store.manualTrim(for: original))
            XCTAssertNil(store.offset(for: changedFormat))
            XCTAssertTrue(store.save(offsetMs: 2, for: otherReceiver, expectedRevision: otherPending))
            let current = store.revision(for: changedFormat)
            XCTAssertNotEqual(current, pending)
            XCTAssertTrue(store.save(offsetMs: -1, for: changedFormat, expectedRevision: current))
            XCTAssertTrue(store.saveManualTrim(0.5, for: changedFormat, expectedRevision: current))
        }
    }
}
