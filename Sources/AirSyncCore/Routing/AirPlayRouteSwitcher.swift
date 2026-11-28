import AppKit
import ApplicationServices
import CoreAudio
import Foundation
import Network

/// AirPlay receiver discovered on the local network via Apple's public `Network.framework` Bonjour browser.
public struct BonjourAirPlayDevice: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let model: String?
    public let osVersion: String?
    public let deviceID: String?
    public let isHomePod: Bool

    public init(
        name: String,
        model: String? = nil,
        osVersion: String? = nil,
        deviceID: String? = nil
    ) {
        self.name = name
        self.model = model
        self.osVersion = osVersion
        self.deviceID = deviceID
        self.isHomePod = Self.classifyIsHomePod(model: model)
        self.id = deviceID ?? name
    }

    public static func classifyIsHomePod(model: String?) -> Bool {
        guard let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else {
            return false
        }
        return model.hasPrefix("AudioAccessory")
    }

    /// Excludes Macs, iPhones, iPads, and Apple Watches that advertise AirPlay Receiver on the LAN.
    public static func shouldIncludeAsSpeakerTarget(model: String?) -> Bool {
        guard let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else {
            return true
        }
        let excludedPrefixes = ["Mac", "iMac", "iPhone", "iPad", "Watch"]
        return !excludedPrefixes.contains(where: { model.hasPrefix($0) })
    }
}

/// Live Bonjour `_airplay._tcp` browser using Apple's public `Network.framework` (`NWBrowser`).
/// Discovers HomePods (e.g. `Living Room`, `model=AudioAccessory6,1`) even before macOS instantiates an AirPlay HAL device.
public final class AirPlayBonjourBrowser: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.airsync.bonjour-airplay", qos: .utility)
    private let lock = NSLock()
    private var browser: NWBrowser?
    private var latestDevices: [BonjourAirPlayDevice] = []

    public var onDevicesChanged: (@Sendable ([BonjourAirPlayDevice]) -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public var currentDevices: [BonjourAirPlayDevice] {
        lock.lock()
        let copy = latestDevices
        lock.unlock()
        return copy
    }

    public func start() {
        lock.lock()
        if browser != nil {
            lock.unlock()
            return
        }
        let params = NWParameters()
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_airplay._tcp", domain: "local."), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            self?.handleResults(results)
        }
        browser = b
        lock.unlock()
        b.start(queue: queue)
    }

    public func stop() {
        lock.lock()
        let b = browser
        browser = nil
        lock.unlock()
        b?.cancel()
    }

    private func handleResults(_ results: Set<NWBrowser.Result>) {
        var byName: [String: BonjourAirPlayDevice] = [:]
        for r in results {
            guard case .service(let name, _, _, _) = r.endpoint else { continue }
            var txt: [String: String] = [:]
            if case .bonjour(let record) = r.metadata {
                txt = record.dictionary
            }
            let model = txt["model"]
            guard BonjourAirPlayDevice.shouldIncludeAsSpeakerTarget(model: model) else {
                continue
            }
            let dev = BonjourAirPlayDevice(
                name: name,
                model: model,
                osVersion: txt["osvers"],
                deviceID: txt["deviceid"]
            )
            // Prefer entries with richer TXT metadata when the same speaker appears on multiple interfaces (e.g. en0 + awdl0)
            if let existing = byName[name] {
                if existing.model == nil && dev.model != nil {
                    byName[name] = dev
                }
            } else {
                byName[name] = dev
            }
        }

        let sorted = byName.values.sorted { lhs, rhs in
            if lhs.isHomePod != rhs.isHomePod {
                return lhs.isHomePod
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        lock.lock()
        let changed = (sorted != latestDevices)
        latestDevices = sorted
        let cb = onDevicesChanged
        lock.unlock()

        if changed {
            cb?(sorted)
        }
    }
}

public enum AirPlayRouteSwitchResult: Equatable, Sendable {
    case alreadyActive(deviceUID: String)
    case switchedViaHAL(deviceUID: String)
    case switchedViaControlCenter(deviceUID: String, targetName: String)
    case switchedViaSystemSettings(deviceUID: String, targetName: String)
    case needsAccessibilityPermission(targetName: String)
    case failed(String)

    public var succeeded: Bool {
        switch self {
        case .alreadyActive, .switchedViaHAL, .switchedViaControlCenter, .switchedViaSystemSettings:
            return true
        case .needsAccessibilityPermission, .failed:
            return false
        }
    }

    public var activeDeviceUID: String? {
        switch self {
        case .alreadyActive(let uid),
             .switchedViaHAL(let uid),
             .switchedViaControlCenter(let uid, _),
             .switchedViaSystemSettings(let uid, _):
            return uid
        case .needsAccessibilityPermission, .failed:
            return nil
        }
    }
}

public enum AirPlayRouteSwitchError: Error, CustomStringConvertible, Sendable {
    case deviceNotFound(String)
    case halSetDefaultFailed(OSStatus)

    public var description: String {
        switch self {
        case .deviceNotFound(let uid):
            return L10n.fmt(.routeDeviceNotFoundFormat, uid)
        case .halSetDefaultFailed(let st):
            return L10n.fmt(.routeHALSetDefaultFailedFormat, HALProber.statusString(st))
        }
    }
}

/// Discovery, UI settling and route confirmation share one monotonic deadline per AX strategy.
struct RouteSwitchStage {
    private let deadline: TimeInterval
    private let now: () -> TimeInterval
    private let sleep: (TimeInterval) -> Void

    init(
        timeout: TimeInterval,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: @escaping (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)
    ) {
        self.now = now
        self.sleep = sleep
        self.deadline = now() + timeout
    }

    var hasExpired: Bool { now() >= deadline }

    func pause(_ seconds: TimeInterval) {
        let delay = min(seconds, deadline - now())
        if delay > 0 { sleep(delay) }
    }

    func poll<T>(for seconds: TimeInterval, every interval: TimeInterval, _ attempt: () -> T?) -> T? {
        let end = min(deadline, now() + seconds)
        while now() < end {
            if let value = attempt() { return value }
            let delay = min(interval, end - now())
            if delay > 0 { sleep(delay) }
        }
        return nil
    }

    func selectOutput(searchFor seconds: TimeInterval, press: () -> Bool, confirmedUID: () -> String?) -> String? {
        let selected = poll(for: seconds, every: 0.30) { press() ? true : nil }
        guard selected == true else { return nil }
        // Once AX accepts the press, give HAL time to settle without toggling the same row again.
        return poll(for: 5.5, every: 0.15, confirmedUID) ?? confirmedUID()
    }
}

/// Switches macOS system audio output between local Mac speakers and HomePod/AirPlay receivers.
///
/// Architecture (100% documented, user-sanctioned macOS APIs — never bypasses entitlements or TCC):
/// 1. **Instant CoreAudio HAL (`kAudioHardwarePropertyDefaultOutputDevice`)**:
///    - Always used for switching to Mac local speakers (`BuiltInSpeakerDevice` / USB / BT).
///    - Always used first for switching to HomePod whenever macOS's `AirPlay` HAL device is already present.
/// 2. **Dormant HomePod Activation (when `AirPlayXPCHelper` has not yet created an AirPlay HAL device)**:
///    - Uses Apple's public Accessibility API (`AXUIElement`, gated by user-approved `Privacy & Security > Accessibility`)
///      to select the target HomePod in macOS Control Center (primary) or System Settings -> Sound -> Output (fallback).
///    - If Accessibility permission is not yet granted, triggers macOS's standard Accessibility prompt cleanly and returns
///      `.needsAccessibilityPermission` so the UI offers one-click Accessibility & Sound Settings shortcuts.
public enum AirPlayRouteSwitcher {
    private static let switchQueue = DispatchQueue(label: "com.airsync.route-switcher", qos: .userInitiated)

    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let opts = ["AXTrustedCheckOptionPrompt" as CFString: kCFBooleanTrue!] as CFDictionary
            return AXIsProcessTrustedWithOptions(opts)
        }
        return AXIsProcessTrusted()
    }

    /// Switches macOS system Default Output to a local CoreAudio HAL device (e.g. `BuiltInSpeakerDevice`).
    public static func switchToLocalOutput(uid: String) -> Result<AudioDeviceID, AirPlayRouteSwitchError> {
        guard let devID = HALProber.findLiveOutputDevice(uid: uid) else {
            return .failure(.deviceNotFound(uid))
        }
        let current = HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice)
        if current == devID {
            return .success(devID)
        }
        let st = HALProber.setDefaultOutputDevice(devID)
        guard st == noErr else {
            return .failure(.halSetDefaultFailed(st))
        }
        return .success(devID)
    }

    /// Checks whether a candidate UI label matches the target HomePod name (case/diacritic/whitespace tolerant).
    public static func matchesTargetName(_ candidate: String, targetName: String) -> Bool {
        let c = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = targetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty, !t.isEmpty else { return false }
        if c.compare(t, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame {
            return true
        }
        // Handle labels such as "Living Room (HomePod)" or "Living Room，隔空播放" or "Living Room - AirPlay"
        let lowerC = c.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let lowerT = t.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        if lowerC == lowerT { return true }
        if lowerC.hasPrefix(lowerT) {
            let nextIdx = lowerC.index(lowerC.startIndex, offsetBy: lowerT.count)
            if nextIdx == lowerC.endIndex { return true }
            let boundary = lowerC[nextIdx]
            if boundary.isWhitespace || boundary == "(" || boundary == "（" || boundary == "," || boundary == "，" || boundary == "-" || boundary == "·" || boundary == "\n" {
                return true
            }
        }
        // Fallback: token containment for multi-part Control Center accessibility descriptions
        return lowerC.contains(lowerT)
    }

    /// Proactively switches macOS system Default Output to HomePod.
    public static func switchToHomePod(
        preferredHALUID: String? = nil,
        preferredTargetName: String? = nil,
        promptAccessibilityIfNeeded: Bool = true,
        onLog: (@Sendable (String) -> Void)? = nil
    ) async -> AirPlayRouteSwitchResult {
        await withCheckedContinuation { continuation in
            switchQueue.async {
                let res = switchToHomePodSync(
                    preferredHALUID: preferredHALUID,
                    preferredTargetName: preferredTargetName,
                    promptAccessibilityIfNeeded: promptAccessibilityIfNeeded,
                    onLog: onLog
                )
                continuation.resume(returning: res)
            }
        }
    }

    private static func switchToHomePodSync(
        preferredHALUID: String?,
        preferredTargetName: String?,
        promptAccessibilityIfNeeded: Bool,
        onLog: (@Sendable (String) -> Void)?
    ) -> AirPlayRouteSwitchResult {
        // Tier 1: Direct CoreAudio HAL switch if an AirPlay output device is already present
        if let activeUID = activeAirPlayDefaultOutputUID() {
            if preferredHALUID == nil || preferredHALUID?.isEmpty == true || preferredHALUID == activeUID {
                onLog?(L10n.fmt(.routeAlreadyHomePodLogFormat, activeUID))
                return .alreadyActive(deviceUID: activeUID)
            }
        }

        let candidateHALID: AudioDeviceID? = {
            if let uid = preferredHALUID, !uid.isEmpty,
               let id = HALProber.findLiveOutputDevice(uid: uid) {
                return id
            }
            return HALProber.findFirstLiveOutputDevice(transport: kAudioDeviceTransportTypeAirPlay)
        }()

        if let hpID = candidateHALID {
            let st = HALProber.setDefaultOutputDevice(hpID)
            if st == noErr {
                // Verify default output settled onto this AirPlay device
                for _ in 0..<10 {
                    if let uid = activeAirPlayDefaultOutputUID() {
                        onLog?(L10n.fmt(.routeSwitchedHALLogFormat, uid))
                        return .switchedViaHAL(deviceUID: uid)
                    }
                    Thread.sleep(forTimeInterval: 0.05)
                }
            } else {
                onLog?(L10n.fmt(.routeHALFallbackLogFormat, HALProber.statusString(st)))
            }
        }

        // Tier 2: HomePod is dormant (not yet instantiated in CoreAudio HAL).
        // Use standard macOS Accessibility API (`AXUIElement`) to select HomePod in Control Center / Sound Settings.
        let targetName = preferredTargetName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !targetName.isEmpty else {
            return .failed(L10n.t(.routeNoLanHomePodFound))
        }

        guard isAccessibilityTrusted(prompt: promptAccessibilityIfNeeded) else {
            onLog?(L10n.fmt(.routeNoAccessibilityLogFormat, targetName))
            return .needsAccessibilityPermission(targetName: targetName)
        }

        onLog?(L10n.fmt(.routeActivatingViaCCLogFormat, targetName))
        if let uid = switchViaControlCenter(targetName: targetName, onLog: onLog) {
            return .switchedViaControlCenter(deviceUID: uid, targetName: targetName)
        }

        onLog?(L10n.fmt(.routeFallbackToSettingsLogFormat, targetName))
        if let uid = switchViaSystemSettings(targetName: targetName, onLog: onLog) {
            return .switchedViaSystemSettings(deviceUID: uid, targetName: targetName)
        }

        return .failed(L10n.fmt(.routeAutoSwitchFailedFormat, targetName))
    }

    private static func activeAirPlayDefaultOutputUID() -> String? {
        let defID = HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice)
        guard defID != kAudioObjectUnknown, HALProber.isLiveOutputDevice(defID) else { return nil }
        let transport = HALProber.getUInt32(defID, selector: kAudioDevicePropertyTransportType).0 ?? 0
        guard transport == kAudioDeviceTransportTypeAirPlay else { return nil }
        return HALProber.getString(defID, selector: kAudioDevicePropertyDeviceUID).0
    }

    // MARK: - Accessibility Strategy 2A: Control Center

    private static func switchViaControlCenter(
        targetName: String,
        onLog: (@Sendable (String) -> Void)?
    ) -> String? {
        let stage = RouteSwitchStage(timeout: 0.40 + 0.45 + 1.8 + 5.5)
        guard let ccApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.controlcenter").first else {
            return nil
        }
        let appEl = AXUIElementCreateApplication(ccApp.processIdentifier)
        guard let extrasBar = axElement(appEl, kAXExtrasMenuBarAttribute),
              let barItems = axChildren(extrasBar), !barItems.isEmpty else {
            return nil
        }

        // Prefer standalone Sound menu extra if user pinned it; otherwise use Control Center BentoBox
        let soundItem = barItems.first { item in
            let meta = axMetadataString(item).lowercased()
            return meta.contains("sound") || meta.contains("声音") || meta.contains("聲音")
                || meta.contains("サウンド") || meta.contains("사운드")
        }
        let bentoItem = barItems.first { item in
            let meta = axMetadataString(item).lowercased()
            return meta.contains("bentobox") || meta.contains("control center")
                || meta.contains("控制中心") || meta.contains("コントロールセンター") || meta.contains("제어 센터")
        }

        guard let menuItemToOpen = soundItem ?? bentoItem, !stage.hasExpired else {
            return nil
        }

        let openedControlCenterBento = (soundItem == nil)
        guard AXUIElementPerformAction(menuItemToOpen, kAXPressAction as CFString) == .success else {
            return nil
        }
        defer {
            // Close Control Center popover if still open
            if let wins = axWindows(appEl), !wins.isEmpty {
                _ = AXUIElementPerformAction(menuItemToOpen, kAXPressAction as CFString)
            }
        }

        stage.pause(0.40)

        // If we opened full Control Center (BentoBox), first expand the Sound / Audio Output sub-panel
        if openedControlCenterBento {
            if let wins = axWindows(appEl), !wins.isEmpty {
                // Only click Sound module if target isn't already listed directly
                if findMatchingClickableElement(in: wins, targetName: targetName, stage: stage) == nil {
                    if let soundTrigger = findSoundPanelTrigger(in: wins, stage: stage), !stage.hasExpired {
                        onLog?(L10n.t(.routeExpandedCCSoundLog))
                        _ = AXUIElementPerformAction(soundTrigger, kAXPressAction as CFString)
                        stage.pause(0.45)
                    }
                }
            }
        }

        return stage.selectOutput(searchFor: 1.8, press: {
            guard let wins = axWindows(appEl),
                  let target = findMatchingClickableElement(in: wins, targetName: targetName, stage: stage),
                  !stage.hasExpired, pressElementOrRow(target) else { return false }
            onLog?(L10n.fmt(.routeSelectedCCItemLogFormat, targetName))
            return true
        }, confirmedUID: activeAirPlayDefaultOutputUID)
    }

    // MARK: - Accessibility Strategy 2B: System Settings -> Sound -> Output

    private static func switchViaSystemSettings(
        targetName: String,
        onLog: (@Sendable (String) -> Void)?
    ) -> String? {
        let stage = RouteSwitchStage(timeout: 4.0 + 0.25 + 3.0 + 5.5)
        let settingsBundleID = "com.apple.systempreferences"
        let wasAlreadyRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: settingsBundleID).isEmpty

        guard let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") else {
            return nil
        }
        DispatchQueue.main.async {
            NSWorkspace.shared.open(url)
        }

        // Keep the process that owns this window for cleanup after a confirmed switch.
        let windowOwner = stage.poll(for: 4.0, every: 0.20) { () -> (NSRunningApplication, AXUIElement)? in
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: settingsBundleID).first else { return nil }
            let el = AXUIElementCreateApplication(app.processIdentifier)
            guard let wins = axWindows(el), !wins.isEmpty else { return nil }
            return (app, el)
        }
        guard let (settingsApp, el) = windowOwner else { return nil }

        if let wins = axWindows(el), let outputTab = findOutputTab(in: wins, stage: stage), !stage.hasExpired {
            _ = AXUIElementPerformAction(outputTab, kAXPressAction as CFString)
            stage.pause(0.25)
        }

        let uid = stage.selectOutput(searchFor: 3.0, press: {
            guard let wins = axWindows(el),
                  let target = findMatchingClickableElement(in: wins, targetName: targetName, stage: stage),
                  !stage.hasExpired, pressElementOrRow(target) else { return false }
            onLog?(L10n.fmt(.routeSelectedSettingsRowLogFormat, targetName))
            return true
        }, confirmedUID: activeAirPlayDefaultOutputUID)
        if uid != nil, !wasAlreadyRunning {
            DispatchQueue.main.async {
                settingsApp.terminate()
            }
        }
        return uid
    }

    // MARK: - AX Tree Inspection Helpers

    private static func axAttribute(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
        var ref: CFTypeRef?
        let st = AXUIElementCopyAttributeValue(el, attr as CFString, &ref)
        return st == .success ? ref : nil
    }

    private static func axElement(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        guard let ref = axAttribute(el, attr), CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeDowncast(ref, to: AXUIElement.self)
    }

    private static func axString(_ el: AXUIElement, _ attr: String) -> String? {
        guard let ref = axAttribute(el, attr) else { return nil }
        if let s = ref as? String { return s }
        if let attrStr = ref as? NSAttributedString { return attrStr.string }
        return nil
    }

    private static func axChildren(_ el: AXUIElement) -> [AXUIElement]? {
        axAttribute(el, kAXChildrenAttribute) as? [AXUIElement]
    }

    private static func axWindows(_ appEl: AXUIElement) -> [AXUIElement]? {
        axAttribute(appEl, kAXWindowsAttribute) as? [AXUIElement]
    }

    private static func axMetadataString(_ el: AXUIElement) -> String {
        let parts = [
            axString(el, kAXIdentifierAttribute),
            axString(el, kAXTitleAttribute),
            axString(el, kAXDescriptionAttribute),
            axString(el, kAXHelpAttribute),
            axString(el, kAXValueAttribute),
        ].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.joined(separator: " ")
    }

    private static func axActions(_ el: AXUIElement) -> [String] {
        var arr: CFArray?
        guard AXUIElementCopyActionNames(el, &arr) == .success, let names = arr as? [String] else {
            return []
        }
        return names
    }

    private static func findSoundPanelTrigger(in roots: [AXUIElement], stage: RouteSwitchStage) -> AXUIElement? {
        var queue: [(AXUIElement, Int)] = roots.map { ($0, 0) }
        var visited = 0
        var bestCandidate: (AXUIElement, Int)? // (element, priority)

        while !queue.isEmpty && visited < 500 {
            guard !stage.hasExpired else { return nil }
            let (el, depth) = queue.removeFirst()
            visited += 1
            let role = axString(el, kAXRoleAttribute) ?? ""
            let meta = axMetadataString(el).lowercased()

            if role != kAXSliderRole && role != kAXStaticTextRole {
                let actions = axActions(el)
                if actions.contains(kAXPressAction) {
                    if meta.contains("sound-output") || meta.contains("audio-output") || meta.contains("sound-airplay")
                        || meta.contains("隔空播放") || meta.contains("airplay") {
                        return el
                    }
                    let isSoundKeyword = meta.contains("sound") || meta.contains("声音") || meta.contains("聲音")
                        || meta.contains("サウンド") || meta.contains("사운드")
                    let isVolumeOrMute = meta.contains("volume") || meta.contains("音量") || meta.contains("음량")
                        || meta.contains("mute") || meta.contains("静音") || meta.contains("靜音")
                        || meta.contains("消音") || meta.contains("소리 끔")
                    if isSoundKeyword && !isVolumeOrMute {
                        let isOutputKeyword = meta.contains("output") || meta.contains("输出") || meta.contains("輸出")
                            || meta.contains("出力") || meta.contains("출력") || meta.contains("module")
                        let prio = isOutputKeyword ? 3 : 2
                        if bestCandidate == nil || prio > bestCandidate!.1 {
                            bestCandidate = (el, prio)
                        }
                    }
                }
            }
            if depth < 12, let children = axChildren(el) {
                for ch in children {
                    queue.append((ch, depth + 1))
                }
            }
        }
        return bestCandidate?.0
    }

    private static func findOutputTab(in roots: [AXUIElement], stage: RouteSwitchStage) -> AXUIElement? {
        var queue: [(AXUIElement, Int)] = roots.map { ($0, 0) }
        var visited = 0
        while !queue.isEmpty && visited < 500 {
            guard !stage.hasExpired else { return nil }
            let (el, depth) = queue.removeFirst()
            visited += 1
            let role = axString(el, kAXRoleAttribute) ?? ""
            if role == kAXRadioButtonRole || role == kAXButtonRole || role == "AXTabButton" {
                let title = (axString(el, kAXTitleAttribute) ?? axString(el, kAXDescriptionAttribute) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if title == "输出" || title == "輸出" || title == "出力" || title == "출력"
                    || title.caseInsensitiveCompare("Output") == .orderedSame {
                    return el
                }
            }
            if depth < 12, let children = axChildren(el) {
                for ch in children {
                    queue.append((ch, depth + 1))
                }
            }
        }
        return nil
    }

    private static func findMatchingClickableElement(
        in roots: [AXUIElement],
        targetName: String,
        stage: RouteSwitchStage
    ) -> AXUIElement? {
        var queue: [(AXUIElement, Int, AXUIElement?)] = roots.map { ($0, 0, nil) }
        var visited = 0

        while !queue.isEmpty && visited < 700 {
            guard !stage.hasExpired else { return nil }
            let (el, depth, clickableAncestor) = queue.removeFirst()
            visited += 1

            let role = axString(el, kAXRoleAttribute) ?? ""
            let actions = axActions(el)
            let isRowOrClickable =
                role == kAXRowRole ||
                role == kAXCheckBoxRole ||
                role == kAXButtonRole ||
                role == kAXRadioButtonRole ||
                role == kAXMenuItemRole ||
                actions.contains(kAXPressAction)
            let nearestClickable = isRowOrClickable ? el : clickableAncestor

            let labels = [
                axString(el, kAXTitleAttribute),
                axString(el, kAXDescriptionAttribute),
                axString(el, kAXValueAttribute),
            ].compactMap { $0 }

            if labels.contains(where: { matchesTargetName($0, targetName: targetName) }) {
                if let clickable = nearestClickable {
                    return clickable
                }
                return el
            }

            if depth < 14, let children = axChildren(el) {
                for ch in children {
                    queue.append((ch, depth + 1, nearestClickable))
                }
            }
        }
        return nil
    }

    private static func pressElementOrRow(_ el: AXUIElement) -> Bool {
        let role = axString(el, kAXRoleAttribute) ?? ""
        if role == kAXRowRole {
            let selSt = AXUIElementSetAttributeValue(el, kAXSelectedAttribute as CFString, kCFBooleanTrue)
            let pressSt = AXUIElementPerformAction(el, kAXPressAction as CFString)
            if selSt == .success || pressSt == .success {
                return true
            }
            // Try clicking first pressable child cell/group inside the row
            if let children = axChildren(el) {
                for ch in children {
                    if AXUIElementPerformAction(ch, kAXPressAction as CFString) == .success {
                        return true
                    }
                }
            }
            return false
        }
        if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success {
            return true
        }
        if AXUIElementPerformAction(el, kAXConfirmAction as CFString) == .success {
            return true
        }
        if let parent = axElement(el, kAXParentAttribute) {
            if AXUIElementSetAttributeValue(parent, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success {
                return true
            }
            if AXUIElementPerformAction(parent, kAXPressAction as CFString) == .success {
                return true
            }
        }
        return false
    }
}
