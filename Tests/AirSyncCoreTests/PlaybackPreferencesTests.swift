import XCTest
@testable import AirSyncCore

final class PlaybackPreferencesTests: XCTestCase {
    func testLaunchAndRepeatedHALRefreshStartOnlyOnce() {
        var gate = AirPlayAutoStart(enabled: true)
        XCTAssertTrue(gate.claim(inspectedRevision: 0, currentRevision: 0, localAvailable: true))
        XCTAssertFalse(gate.shouldInspect(revision: 0, localAvailable: true))
        XCTAssertFalse(gate.claim(inspectedRevision: 0, currentRevision: 0, localAvailable: true))
        // The same generic HAL UID can represent a newly selected receiver.
        XCTAssertTrue(gate.claim(inspectedRevision: 2, currentRevision: 2, localAvailable: true))
    }

    func testCancelledWaitAndExplicitStopRemainStopped() {
        var gate = AirPlayAutoStart(enabled: true)
        gate.suppress(revision: 5)
        XCTAssertFalse(gate.claim(inspectedRevision: 5, currentRevision: 5, localAvailable: true))
        gate.setEnabled(true)
        XCTAssertFalse(gate.shouldInspect(revision: 5, localAvailable: true))
        gate.setEnabled(false)
        XCTAssertFalse(gate.shouldInspect(revision: 6, localAvailable: true))
        gate.setEnabled(true)
        XCTAssertTrue(gate.shouldInspect(revision: 5, localAvailable: true))
    }

    func testHeadphoneUnplugAndLateInspectionDoNotConsumeNextStart() {
        var gate = AirPlayAutoStart(enabled: true)
        XCTAssertFalse(gate.shouldInspect(revision: 1, localAvailable: false))
        XCTAssertTrue(gate.shouldInspect(revision: 1, localAvailable: true))
        XCTAssertFalse(gate.claim(inspectedRevision: 1, currentRevision: 2, localAvailable: true))
        XCTAssertFalse(gate.claim(inspectedRevision: 2, currentRevision: 2, localAvailable: false))
        XCTAssertTrue(gate.claim(inspectedRevision: 2, currentRevision: 2, localAvailable: true))
    }

    func testDisabledDuringRouteReadCannotStart() {
        var gate = AirPlayAutoStart(enabled: true)
        XCTAssertTrue(gate.shouldInspect(revision: 1, localAvailable: true))
        gate.setEnabled(false)
        XCTAssertFalse(gate.claim(inspectedRevision: 1, currentRevision: 1, localAvailable: true))
    }

    func testHeadsetChoicePersistsAndSameNameOutputsDoNotShareVolume() throws {
        let headset = LocalOutputSelection(uid: "BuiltInHeadphoneOutputDevice", name: "Headphones", includeSpeakers: true)
        let other = LocalOutputSelection(uid: "wireless", name: "Headphones")
        let restored = try JSONDecoder().decode(LocalOutputSelection.self, from: JSONEncoder().encode(headset))
        XCTAssertEqual(restored, headset)
        XCTAssertNotEqual(restored.preferenceKey("volume"), other.preferenceKey("volume"))
        XCTAssertEqual(LocalOutputSelection().preferenceKey("volume"), "volume")
    }

    func testAdditionalSpeakerRequiresDistinctDeviceAndUnmutedDualRoute() {
        let headset = LocalOutputSelection(uid: "usb", name: "USB", includeSpeakers: true)
        for mode in RoutingMode.allCases {
            for listening in OutputListeningMode.allCases {
                XCTAssertFalse(LocalOutputSelection(includeSpeakers: true).usesAdditionalSpeakers(mode: mode, listening: listening))
                XCTAssertEqual(headset.usesAdditionalSpeakers(mode: mode, listening: listening),
                               listening == .dualSync && mode != .p2MutedFanOut)
            }
        }
        XCTAssertFalse(LocalOutputSelection(uid: "usb").usesAdditionalSpeakers(mode: .p1DecoupledRing, listening: .dualSync))
    }

    func testAdditionalSpeakersHaveNoRouteOwnershipAndRespectMute() {
        let extra = DualOutputEngine.Role.additionalSpeakers
        let menu = DualOutputEngine.Role.menuOutput
        XCTAssertFalse(extra.allowsLocalFallback)
        XCTAssertTrue(menu.allowsLocalFallback)
        XCTAssertTrue(menu.preserveLocalVolumeOnStart)
        XCTAssertTrue(extra.preserveLocalVolumeOnStart)
        XCTAssertFalse(DualOutputEngine.Role.standalone.preserveLocalVolumeOnStart)
        let independent = VolumeSnapshot(primaryAvailable: true, primaryVolume: 0.5, primaryMuted: true,
            localAvailable: true, localVolume: 0.2, localMuted: false, masterVolume: 0.35,
            syncEnabled: false, balanceOffset: -0.3, shouldMirrorMuteToLocal: false)
        XCTAssertTrue(extra.mutesLocal(independent, softwareMuted: false))
        XCTAssertFalse(menu.mutesLocal(independent, softwareMuted: false))
        XCTAssertTrue(menu.mutesLocal(independent, softwareMuted: true))
    }
}
