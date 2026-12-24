import CoreAudio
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

extension PlaybackPreferencesTests {
    func testLegacyOutputMigrationAndEmptyPersistence() throws {
        let usb = LocalOutputSelection(uid: "usb", name: "USB", includeSpeakers: true)
        var group = SyncOutputs(migrating: usb)
        XCTAssertEqual(group.members.map(\.uid), ["usb", LocalOutputSelection.speakers])
        XCTAssertEqual(SyncOutputs(migrating: .init(includeSpeakers: true)).members.count, 1)
        for member in group.members { group.set(member, enabled: false) }
        let saved = try JSONEncoder().encode(group.members)
        let restored = SyncOutputs(try JSONDecoder().decode([LocalOutputSelection].self, from: saved))
        XCTAssertNil(restored.primary(available: ["usb", LocalOutputSelection.speakers], current: nil))
        XCTAssertTrue(restored.members.isEmpty)
    }

    func testIndependentSelectionOfSameNamedOutputs() {
        let devices = (1...6).map { LocalOutputSelection(uid: "usb-\($0)", name: "Same") }
        var group = SyncOutputs(devices + devices + [.init(uid: "")])
        XCTAssertEqual(group.members, devices)
        let available = Set(devices.map(\.uid))
        group.set(devices[2], enabled: false)
        group.set(devices[1], enabled: true)
        for mode in RoutingMode.allCases {
            let wanted = group.additional(available: available, primary: "usb-1", mode: mode, listening: .dualSync)
            XCTAssertEqual(wanted, mode == .p2MutedFanOut ? [] : ["usb-2","usb-4","usb-5","usb-6"])
            for listening in [OutputListeningMode.macOnlyPassthrough, .homePodOnly] {
                XCTAssertTrue(group.additional(available: available, primary: "usb-1", mode: mode, listening: listening).isEmpty)
            }
        }
    }

    func testRejoinDoesNotReplaceLiveClockOrAdoptUnselectedOutput() {
        let group = SyncOutputs([.init(uid: "a", name: "A"), .init(uid: "b", name: "B")])
        XCTAssertEqual(group.primary(available: ["b","c"], current: "a")?.uid, "b")
        XCTAssertEqual(group.primary(available: ["a","b","c"], current: "b")?.uid, "b")
        XCTAssertEqual(group.additional(available: ["a","b","c"], primary: "b",
                                        mode: .p1DecoupledRing, listening: .dualSync), ["a"])
        XCTAssertEqual(group.primary(available: ["c"], current: nil)?.uid, "a")
        XCTAssertTrue(group.additional(available: ["b","c"], primary: "a",
                                       mode: .p1DecoupledRing, listening: .dualSync).isEmpty)
    }
}

extension PlaybackPreferencesTests {
    func testVirtualFilterNeverHidesSelectionsOrPhysicalOutputs() {
        let outputs = SyncOutputs([.init(uid: "chosen", name: "USB")])
        for kind in [kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate] {
            XCTAssertFalse(outputs.isVisible(uid: "other", transport: kind, showVirtual: false))
            XCTAssertTrue(outputs.isVisible(uid: "other", transport: kind, showVirtual: true))
            XCTAssertTrue(outputs.isVisible(uid: "chosen", transport: kind, showVirtual: false))
        }
        for kind in [kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB,
                     kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeHDMI] {
            XCTAssertTrue(outputs.isVisible(uid: "other", transport: kind, showVirtual: false))
        }
    }

    func testMasterFollowsAirPlayWithEachOutputsOwnBalance() throws {
        let split = VolumeSyncMath.splitMasterVolume(0.55, balanceOffset: -0.1)
        let command = GroupVolumeChange.master(level: 0.55, primary: split.primary)
        for (offset, expected): (Float, Float) in [(-0.2, 0.4), (0.1, 0.7), (0.6, 1), (-0.9, 0)] {
            let target = command.targets(offset: offset)
            XCTAssertEqual(try XCTUnwrap(target.volume), expected, accuracy: 0.0001)
            XCTAssertEqual(target.mute, false)
        }
        XCTAssertEqual(GroupVolumeChange.master(level: 0, primary: 0).targets(offset: 0.3).volume, 0)
        XCTAssertEqual(GroupVolumeChange.master(level: 1, primary: 1).targets(offset: -0.3).volume, 1)
    }

    func testGroupMuteMatchAndIndependentChangesArePropertySpecific() {
        let mute = GroupVolumeChange.mute(true).targets(offset: -0.2)
        XCTAssertNil(mute.volume)
        XCTAssertEqual(mute.mute, true)
        let match = GroupVolumeChange.match(primary: 0.35).targets(offset: 0.2)
        XCTAssertEqual(match.volume, 0.35)
        XCTAssertNil(match.mute)
        let independent = GroupVolumeChange.rebase(primary: 0.2).targets(offset: 0.3)
        XCTAssertNil(independent.volume)
        XCTAssertNil(independent.mute)
    }

    func testKeyboardChangesDoNotUnmuteOrInventVolume() throws {
        let key = GroupVolumeChange.external(volume: 0.5, mute: nil)
        XCTAssertEqual(try XCTUnwrap(key.targets(offset: 0.2).volume), 0.7, accuracy: 0.0001)
        XCTAssertNil(key.targets(offset: 0.2).mute)
        XCTAssertEqual(GroupVolumeChange.external(volume: 0, mute: true).targets(offset: 0.3).volume, 0)
        let unmute = GroupVolumeChange.external(volume: nil, mute: false).targets(offset: 0.1)
        XCTAssertNil(unmute.volume)
        XCTAssertEqual(unmute.mute, false)
    }
}

extension PlaybackPreferencesTests {
    func testDelayAcknowledgementsAreIsolatedAcrossSimultaneousSliders() {
        var edits = OutputDelayEdits()
        let headphone = edits.begin(for: "phones")
        let firstMac = edits.begin(for: "mac")
        let latestMac = edits.begin(for: "mac")
        XCTAssertFalse(edits.accept(firstMac, for: "mac"))
        XCTAssertFalse(edits.accept(latestMac, for: "phones"))
        XCTAssertTrue(edits.accept(headphone, for: "phones"))
        XCTAssertTrue(edits.accept(latestMac, for: "mac"))
        XCTAssertFalse(edits.accept(latestMac, for: "mac"))
    }

    func testResetOrReconnectRejectsOldAcknowledgements() {
        var edits = OutputDelayEdits()
        let phones = edits.begin(for: "phones")
        let mac = edits.begin(for: "mac")
        edits.cancel(for: "mac")
        let reconnected = edits.begin(for: "mac")
        XCTAssertFalse(edits.accept(mac, for: "mac"))
        XCTAssertTrue(edits.accept(phones, for: "phones"))
        edits.cancelAll()
        XCTAssertFalse(edits.accept(reconnected, for: "mac"))
    }

    func testOutputDelayRangeUsesOwnModeRateAndHalfMillisecondGrid() {
        let ring = OutputDelay(baseMs: 51.21, trimMs: 0, mode: .p1DecoupledRing, sampleRate: 48_000)
        XCTAssertEqual(ring.trimRange, -26...50)
        XCTAssertTrue(ring.isRealizable)
        XCTAssertFalse(OutputDelay(baseMs: 51.21, trimMs: -26.5, mode: .p1DecoupledRing, sampleRate: 48_000).isRealizable)
        XCTAssertEqual(OutputDelay(baseMs: 51.21, trimMs: 0, mode: .p1SingleAggregate, sampleRate: 48_000).trimRange, -50...50)
        XCTAssertEqual(OutputDelay(baseMs: 51.21, trimMs: 0, mode: .p1DecoupledRing, sampleRate: 16_000).trimRange, -19...50)
        XCTAssertEqual(OutputDelay(baseMs: 2999.2, trimMs: 0, mode: .p2MutedFanOut, sampleRate: 48_000).trimRange, -50...0.5)
        XCTAssertNil(OutputDelay(baseMs: .nan, trimMs: 0, mode: .p1DecoupledRing, sampleRate: 48_000).trimRange)
    }
}
