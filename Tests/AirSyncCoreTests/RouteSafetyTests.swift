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

    func testCurrentReceiverNeedsExplicitConfirmationForGenericOutput() {
        let hp = homePod()
        let target = AirPlayRouteTarget(device: hp, discoveredDevices: [hp])
        XCTAssertNil(AirPlayRouteSwitcher.classifyCurrentOutput(uid: "system", name: nil,
            systemReceiverIDs: nil, target: target, userConfirmed: true, followSystem: false))
        for label in ["AirPlay", "HomePod", ""] {
            XCTAssertFalse(AirPlayRouteSwitcher.canConfirmOutput(named: label, target: target, userConfirmed: false))
            XCTAssertTrue(AirPlayRouteSwitcher.canConfirmOutput(named: label, target: target, userConfirmed: true))
        }
        XCTAssertTrue(AirPlayRouteSwitcher.canConfirmOutput(named: hp.name, target: target, userConfirmed: false))
        XCTAssertFalse(AirPlayRouteSwitcher.canConfirmOutput(named: "Other Room", target: target, userConfirmed: true))
        let ambiguous = AirPlayRouteTarget(device: hp, discoveredDevices: [hp, homePod(id: "EE:22")])
        XCTAssertFalse(AirPlayRouteSwitcher.canConfirmOutput(named: "AirPlay", target: ambiguous, userConfirmed: true))
    }

    func testGenericCurrentOutputStartsUnboundWithoutLookingUpANamedProfile() {
        let hp = homePod()
        let target = AirPlayRouteTarget(device: hp, discoveredDevices: [hp])
        for ids in [nil, [], ["uncomparable-uuid"], ["00:00:00:00:00:01"],
                    ["AA:BB:CC:DD:EE:01", "AA:BB:CC:DD:EE:02"]] as [[String]?] {
            XCTAssertEqual(AirPlayRouteSwitcher.classifyCurrentOutput(uid: "system", name: "AirPlay",
                systemReceiverIDs: ids, target: target, userConfirmed: false, followSystem: true),
                .currentSystemAirPlay(deviceUID: "system"))
            XCTAssertNil(AirPlayRouteSwitcher.classifyCurrentOutput(uid: "system", name: "AirPlay",
                systemReceiverIDs: ids, target: target, userConfirmed: false, followSystem: false))
        }
        XCTAssertEqual(AirPlayRouteSwitcher.classifyCurrentOutput(uid: "system", name: "AirPlay", systemReceiverIDs: nil,
            target: nil, userConfirmed: false, followSystem: true), .currentSystemAirPlay(deviceUID: "system"))
    }

    func testSystemAudioReceiverIdentityMustMatchLivePhysicalTarget() {
        let hp = homePod()
        let target = AirPlayRouteTarget(device: hp, discoveredDevices: [hp])
        XCTAssertEqual(AirPlayRouteSwitcher.classifyCurrentOutput(uid: "system", name: "AirPlay",
            systemReceiverIDs: ["AA-BB-CC-DD-EE-01"], target: target, userConfirmed: false, followSystem: true),
            .identifiedSystemReceiver(deviceUID: "system"))
        // A contradictory physical ID beats a matching display name or a manual attestation.
        XCTAssertNil(AirPlayRouteSwitcher.classifyCurrentOutput(uid: "system", name: hp.name,
            systemReceiverIDs: ["aa:bb:cc:dd:ee:02"], target: target, userConfirmed: true, followSystem: false))
        let absent = AirPlayRouteTarget(device: hp, discoveredDevices: [])
        XCTAssertEqual(AirPlayRouteSwitcher.classifyCurrentOutput(uid: "system", name: hp.name,
            systemReceiverIDs: ["aa:bb:cc:dd:ee:01"], target: absent, userConfirmed: false, followSystem: true),
            .currentSystemAirPlay(deviceUID: "system"))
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
