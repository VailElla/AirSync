import CoreAudio
import XCTest
@testable import AirSyncCore

final class HALProberTests: XCTestCase {
    func testRoutingMonitorKeepsDeviceNotificationsAndLeavesVolumeToFollower() {
        let routing = Set(HALMonitor.deviceProperties(includeVolume: false).map { $0.0 })
        let diagnostic = Set(HALMonitor.deviceProperties(includeVolume: true).map { $0.0 })
        let volume: Set<AudioObjectPropertySelector> = [kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute]
        XCTAssertTrue(routing.isDisjoint(with: volume))
        XCTAssertEqual(diagnostic, routing.union(volume))
        XCTAssertTrue(routing.isSuperset(of: [
            kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyStreamConfiguration,
            kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyLatency
        ]))
    }

    func testRouteStageWaitsForConfirmationWithoutPressingAgain() {
        var time = 0.0
        let stage = RouteSwitchStage(timeout: 8, now: { time }, sleep: { time += $0 })
        var presses = 0
        let uid = stage.selectOutput(searchFor: 1.8, press: {
            presses += 1
            return presses == 2 // The first scan has no selectable row.
        }, confirmedUID: { time >= 0.9 ? "receiver" : nil })
        XCTAssertEqual(uid, "receiver")
        XCTAssertEqual(presses, 2)
        XCTAssertLessThan(time, 1.1)
    }

    func testRouteStageDoesNotRestartDeadlineAfterSuccessfulPress() {
        var time = 0.0
        let stage = RouteSwitchStage(timeout: 2, now: { time }, sleep: { time += $0 })
        stage.pause(1.3) // Time already used opening the panel.
        var presses = 0
        XCTAssertNil(stage.selectOutput(searchFor: 1.8, press: {
            presses += 1
            return true
        }, confirmedUID: { nil }))
        XCTAssertEqual(presses, 1)
        XCTAssertEqual(time, 2, accuracy: 1e-9)
    }

    func testMissingRouteRowStopsAtDiscoveryTimeout() {
        var time = 0.0
        let stage = RouteSwitchStage(timeout: 8, now: { time }, sleep: { time += $0 })
        let uid = stage.selectOutput(searchFor: 1.8, press: { false }, confirmedUID: {
            XCTFail("HAL confirmation should start only after selecting a row")
            return nil
        })
        XCTAssertNil(uid)
        XCTAssertEqual(time, 1.8, accuracy: 1e-9)
    }

    func testFourCCPrintableAndHex() {
        XCTAssertEqual(HALProber.fourCC(0x61697270), "airp")
        XCTAssertEqual(HALProber.fourCC(0x626C746E), "bltn")
        XCTAssertEqual(HALProber.fourCC(0x00000001), "0x00000001")
    }

    func testVolumeSyncMathEqualAndBalanceOffsetRoundTrip() {
        XCTAssertEqual(VolumeSyncMath.balanceOffset(primary: 0.5, local: 0.5), 0.0, accuracy: 1e-6)
        let eq = VolumeSyncMath.splitMasterVolume(0.65, balanceOffset: 0.0)
        XCTAssertEqual(eq.primary, 0.65, accuracy: 1e-6)
        XCTAssertEqual(eq.local, 0.65, accuracy: 1e-6)

        let off = VolumeSyncMath.balanceOffset(primary: 0.60, local: 0.40)
        XCTAssertEqual(off, -0.20, accuracy: 1e-6)
        XCTAssertEqual(VolumeSyncMath.masterVolume(primary: 0.60, local: 0.40), 0.50, accuracy: 1e-6)

        let up = VolumeSyncMath.splitMasterVolume(0.60, balanceOffset: off)
        XCTAssertEqual(up.primary, 0.70, accuracy: 1e-6)
        XCTAssertEqual(up.local, 0.50, accuracy: 1e-6)

        let nearTop = VolumeSyncMath.splitMasterVolume(0.95, balanceOffset: off)
        XCTAssertEqual(nearTop.primary, 1.00, accuracy: 1e-6)
        XCTAssertEqual(nearTop.local, 0.85, accuracy: 1e-6)

        let back = VolumeSyncMath.splitMasterVolume(0.50, balanceOffset: off)
        XCTAssertEqual(back.primary, 0.60, accuracy: 1e-6)
        XCTAssertEqual(back.local, 0.40, accuracy: 1e-6)

        let zero = VolumeSyncMath.splitMasterVolume(0.0, balanceOffset: off)
        XCTAssertEqual(zero.primary, 0.0, accuracy: 1e-6)
        XCTAssertEqual(zero.local, 0.0, accuracy: 1e-6)

        let full = VolumeSyncMath.splitMasterVolume(1.0, balanceOffset: off)
        XCTAssertEqual(full.primary, 1.0, accuracy: 1e-6)
        XCTAssertEqual(full.local, 1.0, accuracy: 1e-6)

        XCTAssertEqual(VolumeSyncMath.mirroredLocalVolume(fromPrimary: 0.60, balanceOffset: -0.20), 0.40, accuracy: 1e-6)
        XCTAssertEqual(VolumeSyncMath.mirroredLocalVolume(fromPrimary: 0.0, balanceOffset: 0.25), 0.0, accuracy: 1e-6)
        XCTAssertEqual(VolumeSyncMath.mirroredLocalVolume(fromPrimary: 0.90, balanceOffset: 0.25), 1.0, accuracy: 1e-6)

        XCTAssertEqual(VolumeSyncMath.clampUnit(.nan), 0.0)
        XCTAssertEqual(VolumeSyncMath.clampOffset(.infinity), 0.0)
    }

    func testBonjourAirPlayClassificationAndTargetNameMatching() {
        XCTAssertTrue(BonjourAirPlayDevice.classifyIsHomePod(model: "AudioAccessory6,1"))
        XCTAssertTrue(BonjourAirPlayDevice.classifyIsHomePod(model: "AudioAccessory5,1"))
        XCTAssertFalse(BonjourAirPlayDevice.classifyIsHomePod(model: "AppleTV14,1"))
        XCTAssertFalse(BonjourAirPlayDevice.classifyIsHomePod(model: "Mac16,7"))

        XCTAssertTrue(BonjourAirPlayDevice.shouldIncludeAsSpeakerTarget(model: "AudioAccessory6,1"))
        XCTAssertTrue(BonjourAirPlayDevice.shouldIncludeAsSpeakerTarget(model: "AppleTV14,1"))
        XCTAssertFalse(BonjourAirPlayDevice.shouldIncludeAsSpeakerTarget(model: "Mac16,7"))
        XCTAssertFalse(BonjourAirPlayDevice.shouldIncludeAsSpeakerTarget(model: "MacBookPro18,2"))
        XCTAssertFalse(BonjourAirPlayDevice.shouldIncludeAsSpeakerTarget(model: "iPhone17,1"))

        XCTAssertTrue(AirPlayRouteSwitcher.matchesTargetName("Living Room", targetName: "Living Room"))
        XCTAssertTrue(AirPlayRouteSwitcher.matchesTargetName("living room", targetName: "Living Room"))
        XCTAssertTrue(AirPlayRouteSwitcher.matchesTargetName("Living Room（HomePod）", targetName: "Living Room"))
        XCTAssertTrue(AirPlayRouteSwitcher.matchesTargetName("Living Room, AirPlay", targetName: "Living Room"))
        XCTAssertFalse(AirPlayRouteSwitcher.matchesTargetName("MacBook Pro Speakers", targetName: "Living Room"))
        XCTAssertFalse(AirPlayRouteSwitcher.matchesTargetName("", targetName: "Living Room"))
    }

    func testLocalizationAutoDetectionAndAllLanguagesPopulated() {
        XCTAssertEqual(ResolvedLanguage.detect(preferredLanguages: ["zh-Hans-CN", "en-US"]), .zhHans)
        XCTAssertEqual(ResolvedLanguage.detect(preferredLanguages: ["zh-CN"]), .zhHans)
        XCTAssertEqual(ResolvedLanguage.detect(preferredLanguages: ["zh-SG"]), .zhHans)
        XCTAssertEqual(ResolvedLanguage.detect(preferredLanguages: ["zh-Hant-TW", "en-US"]), .zhHant)
        XCTAssertEqual(ResolvedLanguage.detect(preferredLanguages: ["zh-HK"]), .zhHant)
        XCTAssertEqual(ResolvedLanguage.detect(preferredLanguages: ["zh-MO"]), .zhHant)
        XCTAssertEqual(ResolvedLanguage.detect(preferredLanguages: ["ja-JP", "en-US"]), .ja)
        XCTAssertEqual(ResolvedLanguage.detect(preferredLanguages: ["ko-KR", "en-US"]), .ko)
        XCTAssertEqual(ResolvedLanguage.detect(preferredLanguages: ["en-US", "zh-Hans"]), .en)
        // Unsupported language falls back cleanly to next supported or English
        XCTAssertEqual(ResolvedLanguage.detect(preferredLanguages: ["fr-FR", "ja-JP"]), .ja)
        XCTAssertEqual(ResolvedLanguage.detect(preferredLanguages: ["fr-FR", "de-DE"]), .en)
        XCTAssertEqual(ResolvedLanguage.detect(preferredLanguages: []), .en)

        // Verify key UI strings & formatters work cleanly across all 5 languages
        for lang in ResolvedLanguage.allCases {
            XCTAssertFalse(L10n.t(.appTitle, lang: lang).isEmpty)
            XCTAssertFalse(L10n.t(.systemVolumeTitle, lang: lang).isEmpty)
            XCTAssertFalse(L10n.t(.startDualOutput, lang: lang).isEmpty)
            XCTAssertFalse(L10n.fmt(.bonjourDiscoveredSummaryFormat, lang: lang, "HomePod").isEmpty)
            XCTAssertFalse(L10n.fmt(.localDelayFormat, lang: lang, 301.2, 0.5).isEmpty)
            XCTAssertFalse(L10n.fmt(.calibrationCompleteFormat, lang: lang, 0.42, 301.2, 0.05).isEmpty)
            XCTAssertFalse(L10n.t(.autoHALTooltip, lang: lang).isEmpty)
            XCTAssertFalse(L10n.fmt(.autoHALAppliedFormat, lang: lang, 341.2, UInt32(17_760), 370.0, "12:30:00").isEmpty)
            XCTAssertFalse(L10n.t(.modeMacOnly, lang: lang).isEmpty)
            XCTAssertFalse(L10n.t(.modeDualSync, lang: lang).isEmpty)
            XCTAssertFalse(L10n.t(.modeHomePodOnly, lang: lang).isEmpty)
            XCTAssertFalse(L10n.t(.triModeMacOnlyHint, lang: lang).isEmpty)
            XCTAssertFalse(L10n.t(.disconnectHomePodButton, lang: lang).isEmpty)
            XCTAssertFalse(L10n.fmt(.connectHomePodAutoTakeoverFormat, lang: lang, "HomePod").isEmpty)
            XCTAssertFalse(L10n.fmt(.waitingForHomePodTakeoverFormat, lang: lang, "HomePod").isEmpty)
            XCTAssertTrue(L10n.fmt(.confirmSelectedHomePodFormat, lang: lang, "Test HomePod").contains("Test HomePod"))
            XCTAssertFalse(L10n.t(.autoHALUnavailable, lang: lang).isEmpty)
            XCTAssertFalse(L10n.t(.accessibilityQuickSwitchButton, lang: lang).isEmpty)
            XCTAssertFalse(L10n.t(.accessibilityAutoSwitchToggle, lang: lang).isEmpty)
            XCTAssertFalse(L10n.t(.stateMacOnlyPassthrough, lang: lang).isEmpty)
            XCTAssertFalse(L10n.fmt(.telemetryStatsFormat, lang: lang, UInt64(0), UInt64(0), 50.0, "", 50.0, "").isEmpty)
        }
    }

    func testDualOutputConfigDefaultsBackwardsCompatible() {
        let cfg = DualOutputConfig(homepodUID: "hp", localUID: "BuiltInSpeakerDevice")
        XCTAssertEqual(cfg.initialLocalVolumeOffset, 0.0)
        XCTAssertTrue(cfg.restoreLocalHardwareOnStop)
        XCTAssertTrue(cfg.followSystemVolume)
        XCTAssertNil(cfg.zeroDelayLocalPassthrough)
    }
}
