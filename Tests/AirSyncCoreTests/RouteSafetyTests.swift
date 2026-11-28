import ApplicationServices
import Foundation
import XCTest
@testable import AirSyncCore

final class RouteSafetyTests: XCTestCase {
    private func homePod(_ name: String = "Living Room", id: String = "AA:BB:CC:DD:EE:01") -> BonjourAirPlayDevice {
        BonjourAirPlayDevice(name: name, model: "AudioAccessory6,1", deviceID: id)
    }

    func testDiscoveryMergesInterfacesButKeepsSameNameDevices() {
        let first = homePod()
        let duplicateInterface = BonjourAirPlayDevice(name: "Living Room", model: "AudioAccessory6,1",
                                                       osVersion: "27.2", deviceID: "aa-bb-cc-dd-ee-01")
        let second = homePod(id: "AA:BB:CC:DD:EE:02")
        let merged = BonjourAirPlayDevice.mergingInterfaces([second, first, duplicateInterface])
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(Set(merged.map(\.id)).count, 2)
        XCTAssertEqual(merged.first(where: { $0.id == first.id })?.osVersion, "27.2")
        XCTAssertEqual(merged, BonjourAirPlayDevice.mergingInterfaces([duplicateInterface, second, first]))
    }

    func testBonjourFallbackIdentityIncludesServiceDomain() {
        let a = BonjourAirPlayDevice(name: "Room", model: "AudioAccessory6,1", serviceIdentity: "local.|_airplay._tcp.|Room")
        let b = BonjourAirPlayDevice(name: "Room", model: "AudioAccessory6,1", serviceIdentity: "other.|_airplay._tcp.|Room")
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertEqual(BonjourAirPlayDevice.mergingInterfaces([a, b]).count, 2)
    }

    func testTargetRejectsDuplicateNamesEvenWithPreferredHALUID() {
        let a = homePod()
        let b = homePod(id: "AA:BB:CC:DD:EE:02")
        let target = AirPlayRouteTarget(device: a, preferredHALUID: "generic-airplay", discoveredDevices: [a, b])
        XCTAssertNotNil(target.validationError)
        let appleTV = BonjourAirPlayDevice(name: a.name, model: "AppleTV14,1", deviceID: "AA:BB:CC:DD:EE:03")
        XCTAssertNotNil(AirPlayRouteTarget(device: a, discoveredDevices: [a, appleTV]).validationError)
        let suffixCollision = homePod("Living Room (HomePod)", id: "AA:BB:CC:DD:EE:04")
        XCTAssertNotNil(AirPlayRouteTarget(device: a, discoveredDevices: [a, suffixCollision]).validationError)
    }

    func testTargetRequiresCurrentPhysicalIdentityAndHomePodClassification() {
        let selected = homePod()
        let unidentified = BonjourAirPlayDevice(name: "Room", model: "AudioAccessory6,1")
        XCTAssertNotNil(AirPlayRouteTarget(device: unidentified, discoveredDevices: [unidentified]).validationError)
        let replacement = homePod(id: "AA:BB:CC:DD:EE:02")
        XCTAssertNotNil(AirPlayRouteTarget(device: selected, discoveredDevices: [replacement]).validationError)
        let tv = BonjourAirPlayDevice(name: "Living Room", model: "AppleTV14,1", deviceID: "AA:BB:CC:DD:EE:01")
        XCTAssertNotNil(AirPlayRouteTarget(device: tv, discoveredDevices: [tv]).validationError)
        XCTAssertNil(AirPlayRouteTarget(device: selected, preferredHALUID: "old-uid", discoveredDevices: [selected]).validationError)
    }

    func testTargetRechecksLiveDiscoveryAfterDisconnectAndRename() {
        let selected = homePod()
        let box = DiscoveryBox([selected])
        let target = AirPlayRouteTarget(device: selected, discoveredDevices: [selected], liveDevices: { box.get() })
        XCTAssertNil(target.validationError)
        box.set([])
        XCTAssertNotNil(target.validationError)
        box.set([BonjourAirPlayDevice(name: "Bedroom", model: selected.model, deviceID: selected.deviceID)])
        XCTAssertNotNil(target.validationError)
        box.set([selected])
        XCTAssertNil(target.validationError)
    }

    func testNamesNeverMatchSubstringsOrDifferentRoomNumbers() {
        for name in ["Living Room 2", "Other Living Room", "Not Living Room", "Living Room - TV", "Living Rooms"] {
            XCTAssertFalse(AirPlayRouteSwitcher.matchesTargetName(name, targetName: "Living Room"), name)
        }
        XCTAssertTrue(AirPlayRouteSwitcher.matchesTargetName("  living room  ", targetName: "Living Room"))
        XCTAssertTrue(AirPlayRouteSwitcher.matchesTargetName("Living Room（HomePod）", targetName: "Living Room"))
        XCTAssertTrue(AirPlayRouteSwitcher.matchesTargetName("Living Room, AirPlay", targetName: "Living Room"))
    }

    func testCancellationDuringPauseStopsBeforeAnotherAttempt() {
        var time = 0.0
        let cancellation = RouteSwitchCancellation()
        let stage = RouteSwitchStage(timeout: 10, now: { time }, sleep: {
            time += $0
            cancellation.cancel()
        }, isCancelled: { cancellation.isCancelled })
        var calls = 0
        let result: String? = stage.poll(for: 5, every: 0.3) { calls += 1; return nil }
        XCTAssertNil(result)
        XCTAssertEqual(calls, 1)
        XCTAssertLessThanOrEqual(time, 0.05)
    }

    func testLateAndCancelledConfirmationResultsAreDiscarded() {
        var time = 0.0
        let stage = RouteSwitchStage(timeout: 1, now: { time }, sleep: { time += $0 })
        let result: String? = stage.poll(for: 1, every: 0.1) { time = 2; return "late-uid" }
        XCTAssertNil(result)
        let cancellation = RouteSwitchCancellation()
        let cancelled = RouteSwitchStage(timeout: 10, now: { time }, sleep: { time += $0 }, isCancelled: { cancellation.isCancelled })
        let other: String? = cancelled.poll(for: 5, every: 0.1) { cancellation.cancel(); return "obsolete-uid" }
        XCTAssertNil(other)
    }

    func testExpiredStageDoesNotMakeFinalConfirmationCall() {
        var time = 0.0
        let stage = RouteSwitchStage(timeout: 0.5, now: { time }, sleep: { time += $0 })
        var callsAfterDeadline = 0
        XCTAssertNil(stage.selectOutput(searchFor: 0.1, press: { true }, confirmedUID: {
            if time >= 0.5 { callsAfterDeadline += 1; return "too-late" }
            return nil
        }))
        XCTAssertEqual(callsAfterDeadline, 0)
    }

    func testIndeterminateNativeActionIsNeverPressedTwice() {
        var time = 0.0
        let stage = RouteSwitchStage(timeout: 1, now: { time }, sleep: { time += $0 })
        var writes = 0
        XCTAssertNil(stage.selectOutput(searchFor: 0.3, press: {
            writes += 1
            return AirPlayRouteSwitcher.selectionMayHaveExecuted(.cannotComplete)
        }, confirmedUID: { nil }))
        XCTAssertEqual(writes, 1)
        XCTAssertFalse(AirPlayRouteSwitcher.selectionMayHaveExecuted(.actionUnsupported))
        XCTAssertFalse(AirPlayRouteSwitcher.selectionMayHaveExecuted(.attributeUnsupported))
    }

    func testConfirmationRequiresConsecutiveCurrentUIDSamples() {
        var confirmation = RouteConfirmation()
        XCTAssertNil(confirmation.observe("first"))
        XCTAssertNil(confirmation.observe("second"))
        XCTAssertNil(confirmation.observe(nil))
        XCTAssertNil(confirmation.observe("second"))
        XCTAssertEqual(confirmation.observe("second"), "second")
    }

    func testAnotherSelectedReceiverInvalidatesAStableGenericHALUID() {
        var confirmation = RouteConfirmation()
        XCTAssertNil(confirmation.observe("generic-airplay"))
        XCTAssertNil(confirmation.observe("generic-airplay", otherReceiverSelected: true))
        XCTAssertNil(confirmation.observe("generic-airplay"))
        XCTAssertEqual(confirmation.observe("generic-airplay"), "generic-airplay")
    }

    func testNewRequestCancelsOldAndOldCompletionCannotClearNew() {
        let requests = RouteSwitchRequests()
        let old = RouteSwitchCancellation()
        let current = RouteSwitchCancellation()
        let newest = RouteSwitchCancellation()
        requests.begin(old)
        requests.begin(current)
        XCTAssertTrue(old.isCancelled)
        XCTAssertFalse(current.isCancelled)
        requests.finish(old)
        requests.begin(newest)
        XCTAssertTrue(current.isCancelled)
        XCTAssertFalse(newest.isCancelled)
    }

    func testDismissedPickerRecoveryNavigatesWithoutRepeatingReceiverSelection() {
        let barrier = RouteSelectionBarrier<String>()
        barrier.record("selected-homepod")
        var receiverWrites = 1 // Original accepted AX selection.
        var navigationCount = 0
        var visibleSelectedReceiver: String? = nil
        let recovered = barrier.recover(directRead: { _ in false }, reopenAndRead: { requested in
            navigationCount += 1
            visibleSelectedReceiver = "selected-homepod"
            return visibleSelectedReceiver == requested
        })
        XCTAssertTrue(recovered)
        XCTAssertEqual(navigationCount, 1)
        XCTAssertEqual(receiverWrites, 1) // Opening the picker did not click a receiver again.
        if !barrier.blocksSelection { receiverWrites += 1 } // A new, subsequent user request.
        XCTAssertEqual(receiverWrites, 2)
    }

    func testCancelledRequestDoesNotReopenDismissedSystemUI() {
        let barrier = RouteSelectionBarrier<String>()
        barrier.record("homepod")
        XCTAssertFalse(barrier.recover(allowNavigation: false, directRead: { _ in false }, reopenAndRead: { _ in
            XCTFail("A cancelled request must not open the output picker again")
            return true
        }))
        XCTAssertTrue(barrier.blocksSelection)
    }

    func testNewRequestCancelledWhileDrainingCannotNavigateOrClearBarrier() {
        let barrier = RouteSelectionBarrier<String>()
        let cancellation = RouteSwitchCancellation()
        barrier.record("pending-homepod")
        XCTAssertFalse(barrier.recover(isCancelled: { cancellation.isCancelled }, directRead: { _ in
            cancellation.cancel()
            return false
        }, reopenAndRead: { _ in
            XCTFail("Cancellation during the initial read must prevent opening Control Center")
            return true
        }))
        XCTAssertTrue(barrier.blocksSelection)
        XCTAssertEqual(barrier.pending, "pending-homepod")
    }

    func testWrongOrUnavailableReceiverKeepsTheNativeWriteBarrierClosed() {
        let barrier = RouteSelectionBarrier<String>()
        barrier.record("requested-homepod")
        var navigationCount = 0
        for visibleReceiver in [nil, "other-homepod"] as [String?] {
            XCTAssertFalse(barrier.recover(directRead: { _ in false }, reopenAndRead: { requested in
                navigationCount += 1
                return visibleReceiver == requested
            }))
            XCTAssertTrue(barrier.blocksSelection)
            XCTAssertEqual(barrier.pending, "requested-homepod")
        }
        XCTAssertEqual(navigationCount, 2)
        XCTAssertTrue(barrier.recover(directRead: { $0 == "requested-homepod" }, reopenAndRead: { _ in
            XCTFail("An already observed settled route needs no UI navigation")
            return false
        }))
        XCTAssertFalse(barrier.blocksSelection)
    }

    func testMixedAndFractionalAXValuesNeverProveSelection() {
        XCTAssertEqual(AirPlayRouteSwitcher.exactSelectionState(NSNumber(value: true)), true)
        XCTAssertEqual(AirPlayRouteSwitcher.exactSelectionState(NSNumber(value: false)), false)
        for value in [2.0, 1.5, -1.0, Double.nan, Double.infinity] {
            XCTAssertNil(AirPlayRouteSwitcher.exactSelectionState(NSNumber(value: value)))
        }
    }

    func testInvalidTimeoutCannotRunAnyOperation() {
        for timeout in [Double.nan, Double.infinity, -1, 0] {
            let stage = RouteSwitchStage(timeout: timeout)
            var calls = 0
            let result: Int? = stage.poll(for: 1, every: 0) { calls += 1; return 1 }
            XCTAssertNil(result)
            XCTAssertEqual(calls, 0)
        }
    }
}

private final class DiscoveryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var devices: [BonjourAirPlayDevice]
    init(_ devices: [BonjourAirPlayDevice]) { self.devices = devices }
    func get() -> [BonjourAirPlayDevice] { lock.withLock { devices } }
    func set(_ devices: [BonjourAirPlayDevice]) { lock.withLock { self.devices = devices } }
}
