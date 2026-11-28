import AppKit
import ApplicationServices
import CoreAudio
import Foundation
import Network

/// A Bonjour identity is independent of the (potentially shared/reused) CoreAudio AirPlay UID.
public struct BonjourAirPlayDevice: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let model: String?
    public let osVersion: String?
    public let deviceID: String?
    public let isHomePod: Bool

    public init(name: String, model: String? = nil, osVersion: String? = nil,
                deviceID: String? = nil, serviceIdentity: String? = nil) {
        self.name = name
        self.model = model
        self.osVersion = osVersion
        self.deviceID = Self.normalizedDeviceID(deviceID)
        self.isHomePod = Self.classifyIsHomePod(model: model)
        self.id = self.deviceID.map { "device:\($0)" }
            ?? serviceIdentity.map { "service:\($0)" }
            ?? "name:\(name.precomposedStringWithCanonicalMapping)"
    }

    static func normalizedDeviceID(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        let normalized = value.replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "").lowercased()
        return normalized.isEmpty ? nil : normalized
    }

    public static func classifyIsHomePod(model: String?) -> Bool {
        model?.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("AudioAccessory") == true
    }

    public static func shouldIncludeAsSpeakerTarget(model: String?) -> Bool {
        guard let model = model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else { return true }
        return !["Mac", "iMac", "iPhone", "iPad", "Watch"].contains { model.hasPrefix($0) }
    }

    /// Merge interfaces, not names: two HomePods named "Living Room" remain two identities.
    static func mergingInterfaces(_ devices: [BonjourAirPlayDevice]) -> [BonjourAirPlayDevice] {
        var byID: [String: BonjourAirPlayDevice] = [:]
        for device in devices.sorted(by: { ($0.id, $0.name, $0.model ?? "", $0.osVersion ?? "") < ($1.id, $1.name, $1.model ?? "", $1.osVersion ?? "") }) {
            if let old = byID[device.id] {
                let oldScore = (old.model == nil ? 0 : 2) + (old.osVersion == nil ? 0 : 1)
                let newScore = (device.model == nil ? 0 : 2) + (device.osVersion == nil ? 0 : 1)
                if newScore > oldScore { byID[device.id] = device }
            } else {
                byID[device.id] = device
            }
        }
        return byID.values.sorted {
            if $0.isHomePod != $1.isHomePod { return $0.isHomePod }
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}

/// Browser lifecycle and callbacks are serialized; stopped generations cannot republish stale results.
public final class AirPlayBonjourBrowser: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.airsync.bonjour-airplay", qos: .utility)
    private let queueKey = DispatchSpecificKey<Bool>()
    private let lock = NSLock()
    private var browser: NWBrowser?
    private var generation: UInt64 = 0
    private var retryAttempt = 0
    private var latestDevices: [BonjourAirPlayDevice] = []
    private var callback: (@Sendable ([BonjourAirPlayDevice]) -> Void)?

    public var onDevicesChanged: (@Sendable ([BonjourAirPlayDevice]) -> Void)? {
        get { lock.withLock { callback } }
        set { lock.withLock { callback = newValue } }
    }

    public init() { queue.setSpecific(key: queueKey, value: true) }
    deinit { stop() }
    public var currentDevices: [BonjourAirPlayDevice] { lock.withLock { latestDevices } }

    private func onQueue(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) == true { body() }
        else { queue.sync(execute: body) }
    }

    public func start() { onQueue { startOnQueue() } }

    private func startOnQueue() {
        guard browser == nil else { return }
        generation &+= 1
        let epoch = generation
        let params = NWParameters()
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_airplay._tcp", domain: "local."), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.generation == epoch, self.browser != nil else { return }
            self.retryAttempt = 0
            self.handleResults(results)
        }
        b.stateUpdateHandler = { [weak self] state in
            guard let self, self.generation == epoch else { return }
            if case .failed = state {
                self.browser?.cancel()
                self.browser = nil
                self.publish([])
                self.retryAttempt = min(self.retryAttempt + 1, 5)
                let delay = min(30.0, pow(2.0, Double(self.retryAttempt - 1)))
                self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.generation == epoch, self.browser == nil else { return }
                    self.startOnQueue()
                }
            }
        }
        browser = b
        b.start(queue: queue)
    }

    public func stop() {
        onQueue {
            generation &+= 1
            browser?.cancel()
            browser = nil
            retryAttempt = 0
            publish([])
        }
    }

    private func handleResults(_ results: Set<NWBrowser.Result>) {
        let devices = results.compactMap { result -> BonjourAirPlayDevice? in
            guard case .service(let name, let type, let domain, _) = result.endpoint else { return nil }
            var txt: [String: String] = [:]
            if case .bonjour(let record) = result.metadata { txt = record.dictionary }
            guard BonjourAirPlayDevice.shouldIncludeAsSpeakerTarget(model: txt["model"]) else { return nil }
            return BonjourAirPlayDevice(name: name, model: txt["model"], osVersion: txt["osvers"],
                                        deviceID: txt["deviceid"], serviceIdentity: "\(domain)|\(type)|\(name)")
        }
        publish(BonjourAirPlayDevice.mergingInterfaces(devices))
    }

    private func publish(_ devices: [BonjourAirPlayDevice]) {
        let cb: (@Sendable ([BonjourAirPlayDevice]) -> Void)? = lock.withLock {
            guard devices != latestDevices else { return nil }
            latestDevices = devices
            return callback
        }
        cb?(devices)
    }
}

/// The selected physical receiver plus the discovery snapshot used to detect ambiguous names.
public struct AirPlayRouteTarget: Sendable {
    public let device: BonjourAirPlayDevice
    public let preferredHALUID: String?
    public let discoveredDevices: [BonjourAirPlayDevice]
    private let liveDevices: (@Sendable () -> [BonjourAirPlayDevice])?
    private let snapshotTime: TimeInterval

    public init(device: BonjourAirPlayDevice, preferredHALUID: String? = nil,
                discoveredDevices: [BonjourAirPlayDevice],
                liveDevices: (@Sendable () -> [BonjourAirPlayDevice])? = nil) {
        self.liveDevices = liveDevices
        self.snapshotTime = ProcessInfo.processInfo.systemUptime
        self.device = device
        self.preferredHALUID = preferredHALUID
        self.discoveredDevices = discoveredDevices
    }

    var currentDiscoveredDevices: [BonjourAirPlayDevice] {
        BonjourAirPlayDevice.mergingInterfaces(liveDevices?() ?? discoveredDevices)
    }

    public var validationError: String? {
        guard device.isHomePod else { return "The selected receiver is not identified as a HomePod." }
        guard device.deviceID != nil else { return "The selected HomePod did not advertise a stable device ID. Automatic switching cannot verify its identity." }
        guard liveDevices != nil || ProcessInfo.processInfo.systemUptime - snapshotTime < 30 else {
            return "The receiver discovery snapshot has expired. Refresh and try again."
        }
        let current = currentDiscoveredDevices
        guard let live = current.first(where: { $0.id == device.id }), live.isHomePod,
              live.name == device.name else {
            return "The selected HomePod is no longer present in the discovery snapshot. Refresh and select it again."
        }
        let sameName = current.filter {
            AirPlayRouteSwitcher.matchesTargetName($0.name, targetName: device.name)
                || AirPlayRouteSwitcher.matchesTargetName(device.name, targetName: $0.name)
        }
        guard sameName.count == 1 else {
            return "Multiple receivers use the name \"\(device.name)\". Rename them to unique names in Home before automatic switching."
        }
        guard !device.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "The selected HomePod has no usable receiver name."
        }
        return nil
    }
}

/// Cancellation is cooperative. A native action already submitted to macOS cannot be revoked;
/// cancellation prevents further actions and suppresses its result. All route writes share one queue.
public final class RouteSwitchCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    public init() {}
    public func cancel() { lock.withLock { cancelled = true } }
    public var isCancelled: Bool { lock.withLock { cancelled } }
}

final class RouteSwitchRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var active: RouteSwitchCancellation?
    func begin(_ request: RouteSwitchCancellation) {
        lock.withLock {
            if active !== request { active?.cancel() }
            active = request
        }
    }
    func finish(_ request: RouteSwitchCancellation) {
        lock.withLock { if active === request { active = nil } }
    }
}

/// Queue-confined barrier used after a submitted native route write. Recovery deliberately
/// accepts only observation functions; choosing another receiver is a separate gated operation.
final class RouteSelectionBarrier<Pending> {
    private(set) var pending: Pending?
    var blocksSelection: Bool { pending != nil }
    func record(_ selection: Pending) { pending = selection }
    func confirmed() { pending = nil }
    func recover(allowNavigation: Bool = true, isCancelled: () -> Bool = { false },
                 directRead: (Pending) -> Bool, reopenAndRead: (Pending) -> Bool) -> Bool {
        guard let pending else { return true }
        guard !isCancelled() else { return false }
        let settled = directRead(pending)
            || (allowNavigation && !isCancelled() && reopenAndRead(pending))
        guard settled, !isCancelled() else { return false }
        self.pending = nil
        return true
    }
}

public enum AirPlayRouteSwitchResult: Equatable, Sendable {
    case alreadyActive(deviceUID: String)
    case switchedViaHAL(deviceUID: String)
    case switchedViaControlCenter(deviceUID: String, targetName: String)
    case switchedViaSystemSettings(deviceUID: String, targetName: String)
    case needsAccessibilityPermission(targetName: String)
    case cancelled
    case failed(String)

    public var succeeded: Bool { activeDeviceUID != nil }
    public var activeDeviceUID: String? {
        switch self {
        case .alreadyActive(let uid), .switchedViaHAL(let uid),
             .switchedViaControlCenter(let uid, _), .switchedViaSystemSettings(let uid, _): return uid
        case .needsAccessibilityPermission, .cancelled, .failed: return nil
        }
    }
}

public enum AirPlayRouteSwitchError: Error, CustomStringConvertible, Sendable {
    case deviceNotFound(String)
    case halSetDefaultFailed(OSStatus)
    case routeNotConfirmed
    case previousSelectionUnsettled
    case cancelled

    public var description: String {
        switch self {
        case .deviceNotFound(let uid): return L10n.fmt(.routeDeviceNotFoundFormat, uid)
        case .halSetDefaultFailed(let status): return L10n.fmt(.routeHALSetDefaultFailedFormat, HALProber.statusString(status))
        case .routeNotConfirmed: return "The requested output did not become the active system output."
        case .previousSelectionUnsettled: return "A previous native output selection is still unconfirmed. Complete that selection in the system output picker before retrying."
        case .cancelled: return "Output switching was cancelled."
        }
    }
}

/// One monotonic budget includes every AX call, discovery retry and confirmation read.
struct RouteSwitchStage {
    let deadline: TimeInterval
    private let now: () -> TimeInterval
    private let sleep: (TimeInterval) -> Void
    private let isCancelled: () -> Bool

    init(timeout: TimeInterval, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         sleep: @escaping (TimeInterval) -> Void = Thread.sleep(forTimeInterval:),
         isCancelled: @escaping () -> Bool = { false }) {
        self.now = now
        self.sleep = sleep
        self.isCancelled = isCancelled
        self.deadline = now() + max(0, timeout.isFinite ? timeout : 0)
    }

    var remaining: TimeInterval { isCancelled() ? 0 : max(0, deadline - now()) }
    var hasExpired: Bool { remaining <= 0 }

    func pause(_ seconds: TimeInterval) {
        let end = min(deadline, now() + max(0, seconds))
        // Short, bounded sleeps make cancellation prompt without spinning on the UI thread.
        while !hasExpired, now() < end { sleep(min(0.05, end - now())) }
    }

    func poll<T>(for seconds: TimeInterval, every interval: TimeInterval, _ attempt: () -> T?) -> T? {
        let end = min(deadline, now() + max(0, seconds))
        while !hasExpired, now() < end {
            let value = attempt()
            // A late or cancelled result is never authoritative.
            guard !hasExpired, now() < end else { return nil }
            if let value { return value }
            pause(min(max(interval, 0.001), end - now()))
        }
        return nil
    }

    func selectOutput(searchFor seconds: TimeInterval, press: () -> Bool, confirmedUID: () -> String?) -> String? {
        guard poll(for: seconds, every: 0.30, { press() ? true : nil }) == true else { return nil }
        return poll(for: 5.5, every: 0.15, confirmedUID)
    }
}

struct RouteConfirmation {
    private var previousUID: String?
    mutating func observe(_ uid: String?, otherReceiverSelected: Bool = false) -> String? {
        guard let uid, !otherReceiverSelected else { previousUID = nil; return nil }
        defer { previousUID = uid }
        return previousUID == uid ? uid : nil
    }
}

/// Uses only CoreAudio and user-authorized public Accessibility APIs. A generic "AirPlay" HAL
/// endpoint is a route handle, not a HomePod identity; its currently selected AX row must be checked.
public enum AirPlayRouteSwitcher {
    private static let switchQueue = DispatchQueue(label: "com.airsync.route-switcher", qos: .userInitiated)
    private static let requests = RouteSwitchRequests()
    // Accessed exclusively on switchQueue. An uncertain native write is retained as a read-only
    // barrier, so a cancelled/timed-out AX action can never overlap a later automatic route write.
    private final class Runtime: @unchecked Sendable { let barrier = RouteSelectionBarrier<PendingSelection>() }
    private struct PendingSelection { let app: AXUIElement; let target: AirPlayRouteTarget }
    private static let runtime = Runtime()

    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let opts = ["AXTrustedCheckOptionPrompt" as CFString: kCFBooleanTrue!] as CFDictionary
            return AXIsProcessTrustedWithOptions(opts)
        }
        return AXIsProcessTrusted()
    }

    @available(*, deprecated, message: "Use switchToLocalOutputAsync so HAL confirmation does not block the UI.")
    public static func switchToLocalOutput(uid: String) -> Result<AudioDeviceID, AirPlayRouteSwitchError> {
        let cancellation = RouteSwitchCancellation()
        requests.begin(cancellation)
        defer { requests.finish(cancellation) }
        return switchQueue.sync { switchLocalSync(uid: uid, cancellation: cancellation) }
    }

    public static func switchToLocalOutputAsync(uid: String, cancellation: RouteSwitchCancellation = RouteSwitchCancellation()) async -> Result<AudioDeviceID, AirPlayRouteSwitchError> {
        requests.begin(cancellation)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                switchQueue.async {
                    let result = switchLocalSync(uid: uid, cancellation: cancellation)
                    requests.finish(cancellation)
                    continuation.resume(returning: cancellation.isCancelled ? .failure(.cancelled) : result)
                }
            }
        } onCancel: { cancellation.cancel() }
    }

    private static func switchLocalSync(uid: String, cancellation: RouteSwitchCancellation) -> Result<AudioDeviceID, AirPlayRouteSwitchError> {
        guard !cancellation.isCancelled else { return .failure(.cancelled) }
        guard drainPendingSelection(cancellation: cancellation) else { return .failure(.previousSelectionUnsettled) }
        guard let deviceID = HALProber.findLiveOutputDevice(uid: uid) else { return .failure(.deviceNotFound(uid)) }
        guard !cancellation.isCancelled else { return .failure(.cancelled) }
        let current = HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice)
        if current != deviceID {
            let status = HALProber.setDefaultOutputDevice(deviceID)
            guard status == noErr else { return .failure(.halSetDefaultFailed(status)) }
        }
        let stage = RouteSwitchStage(timeout: 0.75, isCancelled: { cancellation.isCancelled })
        let confirmed = stage.poll(for: 0.75, every: 0.05) { () -> AudioDeviceID? in
            guard HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice) == deviceID,
                  HALProber.isLiveOutputDevice(deviceID),
                  HALProber.getString(deviceID, selector: kAudioDevicePropertyDeviceUID).0 == uid else { return nil }
            return deviceID
        }
        if cancellation.isCancelled { return .failure(.cancelled) }
        return confirmed.map { .success($0) } ?? .failure(.routeNotConfirmed)
    }

    static func equalTargetNames(_ a: String, _ b: String) -> Bool {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return a.trimmingCharacters(in: .whitespacesAndNewlines)
            .compare(b.trimmingCharacters(in: .whitespacesAndNewlines), options: options, locale: Locale(identifier: "en_US_POSIX")) == .orderedSame
    }

    /// Exact labels and explicit known type suffixes only; "Living Room 2" is not "Living Room".
    public static func matchesTargetName(_ candidate: String, targetName: String) -> Bool {
        let c = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = targetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty, !t.isEmpty else { return false }
        if equalTargetNames(c, t) { return true }
        let suffixes = [" (HomePod)", "（HomePod）", " (AirPlay)", "（AirPlay）", ", AirPlay", "，AirPlay", " - AirPlay", " · AirPlay", ", 隔空播放", "，隔空播放"]
        return suffixes.contains { equalTargetNames(c, t + $0) }
    }

    @available(*, deprecated, message: "Pass AirPlayRouteTarget with a discovered HomePod identity.")
    public static func switchToHomePod(preferredHALUID: String? = nil, preferredTargetName: String? = nil,
                                     promptAccessibilityIfNeeded: Bool = true,
                                     onLog: (@Sendable (String) -> Void)? = nil) async -> AirPlayRouteSwitchResult {
        .failed("Select a discovered HomePod before switching; an AirPlay HAL UID alone does not identify its receiver.")
    }

    public static func switchToHomePod(target: AirPlayRouteTarget,
                                     cancellation: RouteSwitchCancellation = RouteSwitchCancellation(),
                                     promptAccessibilityIfNeeded: Bool = true,
                                     onLog: (@Sendable (String) -> Void)? = nil) async -> AirPlayRouteSwitchResult {
        await resolveHomePodRoute(target: target, cancellation: cancellation,
                                  promptAccessibilityIfNeeded: promptAccessibilityIfNeeded,
                                  allowSelection: true, openPickerIfNeeded: true, onLog: onLog)
    }

    /// Observe the selected row and live AirPlay output without selecting a receiver or prompting for access.
    public static func confirmHomePod(target: AirPlayRouteTarget,
                                     cancellation: RouteSwitchCancellation = RouteSwitchCancellation(),
                                     openPickerIfNeeded: Bool = true) async -> AirPlayRouteSwitchResult {
        await resolveHomePodRoute(target: target, cancellation: cancellation,
                                  promptAccessibilityIfNeeded: false, allowSelection: false,
                                  openPickerIfNeeded: openPickerIfNeeded, onLog: nil)
    }

    private static func resolveHomePodRoute(target: AirPlayRouteTarget, cancellation: RouteSwitchCancellation,
                                            promptAccessibilityIfNeeded: Bool, allowSelection: Bool, openPickerIfNeeded: Bool,
                                            onLog: (@Sendable (String) -> Void)?) async -> AirPlayRouteSwitchResult {
        requests.begin(cancellation)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                switchQueue.async {
                    let result = switchHomePodSync(target: target, cancellation: cancellation,
                                                  promptAccessibilityIfNeeded: promptAccessibilityIfNeeded,
                                                  allowSelection: allowSelection, openPickerIfNeeded: openPickerIfNeeded,
                                                  onLog: onLog)
                    requests.finish(cancellation)
                    continuation.resume(returning: cancellation.isCancelled ? .cancelled : result)
                }
            }
        } onCancel: { cancellation.cancel() }
    }

    private static func switchHomePodSync(target: AirPlayRouteTarget, cancellation: RouteSwitchCancellation,
                                         promptAccessibilityIfNeeded: Bool, allowSelection: Bool, openPickerIfNeeded: Bool,
                                         onLog: (@Sendable (String) -> Void)?) -> AirPlayRouteSwitchResult {
        guard !cancellation.isCancelled else { return .cancelled }
        guard drainPendingSelection(allowNavigation: openPickerIfNeeded, cancellation: cancellation) else {
            return .failed(AirPlayRouteSwitchError.previousSelectionUnsettled.description)
        }
        guard !cancellation.isCancelled else { return .cancelled }
        if let error = target.validationError { return .failed(error) }
        let name = target.device.name
        if !allowSelection && activeAirPlayDefaultOutputUID() == nil {
            return .failed(AirPlayRouteSwitchError.routeNotConfirmed.description)
        }
        // HAL uses a generic reusable AirPlay endpoint on current macOS. Never select first(AirPlay)
        // or accept any active AirPlay device, including a preferred UID from a previous receiver.
        guard isAccessibilityTrusted(prompt: promptAccessibilityIfNeeded) else {
            return cancellation.isCancelled ? .cancelled : .needsAccessibilityPermission(targetName: name)
        }
        if !allowSelection {
            let stage = RouteSwitchStage(timeout: 2.0, isCancelled: { cancellation.isCancelled })
            for bundleID in ["com.apple.systempreferences", "com.apple.controlcenter"] {
                if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                    let element = AXUIElementCreateApplication(app.processIdentifier)
                    if let uid = confirmRoute(in: element, target: target, stage: stage, timeout: 0.8) {
                        return .alreadyActive(deviceUID: uid)
                    }
                }
            }
            if !openPickerIfNeeded { return .failed(AirPlayRouteSwitchError.routeNotConfirmed.description) }
        }
        onLog?(L10n.fmt(.routeActivatingViaCCLogFormat, name))
        let controlCenter = switchViaControlCenter(target: target, cancellation: cancellation,
                                                   onLog: onLog, allowSelection: allowSelection)
        guard !cancellation.isCancelled else { return .cancelled }
        if let uid = controlCenter.uid {
            return controlCenter.alreadySelected ? .alreadyActive(deviceUID: uid) : .switchedViaControlCenter(deviceUID: uid, targetName: name)
        }
        // An action that timed out may still complete in macOS. Never issue another selection
        // through a different strategy after any accepted/indeterminate route write.
        if controlCenter.selectionIssued || controlCenter.ambiguous {
            return .failed(controlCenter.ambiguous ? "The output selector contains multiple matching receiver rows." : L10n.fmt(.routeAutoSwitchFailedFormat, name))
        }
        onLog?(L10n.fmt(.routeFallbackToSettingsLogFormat, name))
        let settings = switchViaSystemSettings(target: target, cancellation: cancellation,
                                               onLog: onLog, allowSelection: allowSelection)
        guard !cancellation.isCancelled else { return .cancelled }
        if let uid = settings.uid {
            return settings.alreadySelected ? .alreadyActive(deviceUID: uid) : .switchedViaSystemSettings(deviceUID: uid, targetName: name)
        }
        return .failed(settings.ambiguous ? "The output selector contains multiple matching receiver rows." : L10n.fmt(.routeAutoSwitchFailedFormat, name))
    }

    private static func activeAirPlayDefaultOutputUID() -> String? {
        let id = HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice)
        guard id != kAudioObjectUnknown, HALProber.isLiveOutputDevice(id),
              HALProber.getUInt32(id, selector: kAudioDevicePropertyTransportType).0 == kAudioDeviceTransportTypeAirPlay else { return nil }
        return HALProber.getString(id, selector: kAudioDevicePropertyDeviceUID).0
    }

    private struct RouteUIOutcome {
        var uid: String?
        var selectionIssued = false
        var alreadySelected = false
        var ambiguous = false
    }

    private static func switchViaControlCenter(target: AirPlayRouteTarget, cancellation: RouteSwitchCancellation,
                                              onLog: (@Sendable (String) -> Void)?,
                                              allowSelection: Bool = true, stageOverride: RouteSwitchStage? = nil) -> RouteUIOutcome {
        let stage = stageOverride ?? RouteSwitchStage(timeout: 8.15, isCancelled: { cancellation.isCancelled })
        guard !stage.hasExpired,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.controlcenter").first else { return RouteUIOutcome() }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        guard let bar = axElement(appElement, kAXExtrasMenuBarAttribute, stage),
              let items = axChildren(bar, stage), !items.isEmpty else { return RouteUIOutcome() }
        let sound = items.first {
            let meta = axMetadataString($0, stage).lowercased()
            return ["sound", "声音", "聲音", "サウンド", "사운드"].contains { meta.contains($0) }
        }
        let bento = items.first {
            let meta = axMetadataString($0, stage).lowercased()
            return ["bentobox", "control center", "控制中心", "コントロールセンター", "제어 센터"].contains { meta.contains($0) }
        }
        guard let opener = sound ?? bento, !stage.hasExpired else { return RouteUIOutcome() }
        // Reuse an already open picker, rather than toggling it closed.
        let existingWindows = axWindows(appElement, stage) ?? []
        let openedHere = existingWindows.isEmpty
        if openedHere, performAction(opener, kAXPressAction, stage) != .success { return RouteUIOutcome() }
        // The system owns these windows. We release AX references when this call returns;
        // closing any current window could instead close UI the user opened after our action.
        if openedHere { stage.pause(0.40) }
        if sound == nil, let windows = axWindows(appElement, stage) {
            let match = matchingClickableElements(in: windows, targetName: target.device.name, stage: stage)
            if match.elements.isEmpty, !match.truncated,
               let trigger = findSoundPanelTrigger(in: windows, stage: stage) {
                _ = performAction(trigger, kAXPressAction, stage)
                stage.pause(0.45)
            }
        }
        return selectAndConfirm(in: appElement, target: target, searchSeconds: 1.8, stage: stage, allowSelection: allowSelection) {
            onLog?(L10n.fmt(.routeSelectedCCItemLogFormat, target.device.name))
        }
    }

    private static func switchViaSystemSettings(target: AirPlayRouteTarget, cancellation: RouteSwitchCancellation,
                                               onLog: (@Sendable (String) -> Void)?, allowSelection: Bool) -> RouteUIOutcome {
        let stage = RouteSwitchStage(timeout: 12.75, isCancelled: { cancellation.isCancelled })
        guard !stage.hasExpired, let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") else { return RouteUIOutcome() }
        let deadline = stage.deadline
        DispatchQueue.main.async {
            guard !cancellation.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else { return }
            NSWorkspace.shared.open(url)
        }
        let appElement = stage.poll(for: 4.0, every: 0.20) { () -> AXUIElement? in
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first else { return nil }
            let element = AXUIElementCreateApplication(app.processIdentifier)
            guard let windows = axWindows(element, stage), !windows.isEmpty else { return nil }
            return element
        }
        guard let appElement else { return RouteUIOutcome() }
        if let windows = axWindows(appElement, stage), let tab = findOutputTab(in: windows, stage: stage) {
            if selectedState(tab, stage) != true { _ = performAction(tab, kAXPressAction, stage); stage.pause(0.25) }
        }
        // Do not terminate System Settings: running state is not ownership of the user's process.
        return selectAndConfirm(in: appElement, target: target, searchSeconds: 3.0, stage: stage,
                                allowSelection: allowSelection) {
            onLog?(L10n.fmt(.routeSelectedSettingsRowLogFormat, target.device.name))
        }
    }

    private static func selectAndConfirm(in app: AXUIElement, target: AirPlayRouteTarget,
                                         searchSeconds: Double, stage: RouteSwitchStage,
                                         allowSelection: Bool = true, onSelection: () -> Void) -> RouteUIOutcome {
        var outcome = RouteUIOutcome()
        let found = stage.poll(for: searchSeconds, every: 0.30) { () -> RowMatches? in
            guard target.validationError == nil, let windows = axWindows(app, stage) else { return nil }
            let matches = matchingClickableElements(in: windows, targetName: target.device.name, stage: stage)
            return matches.truncated || !matches.elements.isEmpty ? matches : nil
        }
        guard let found else { return outcome }
        outcome.ambiguous = found.elements.count > 1 || found.truncated
        guard !outcome.ambiguous, !stage.hasExpired, let row = found.elements.first,
              target.validationError == nil else { return outcome }
        outcome.alreadySelected = selectedState(row, stage) == true
        if !outcome.alreadySelected {
            guard allowSelection else { return outcome }
            outcome.selectionIssued = selectElement(row, stage)
            guard outcome.selectionIssued else { return outcome }
            runtime.barrier.record(PendingSelection(app: app, target: target))
            onSelection()
        }
        outcome.uid = confirmRoute(in: app, target: target, stage: stage)
        if outcome.uid != nil {
            runtime.barrier.confirmed()
        } else if outcome.selectionIssued {
            // A submitted native operation cannot be cancelled. Keep the worker serialized while
            // observing it with a fresh, read-only budget, even when the caller no longer wants it.
            // Its result remains cancelled/failed; this only drains the route-write barrier.
            _ = drainPendingSelection(allowNavigation: false)
        }
        return outcome
    }

    private static func confirmRoute(in app: AXUIElement, target: AirPlayRouteTarget,
                                     stage: RouteSwitchStage, timeout: TimeInterval = 5.5) -> String? {
        var confirmation = RouteConfirmation()
        return stage.poll(for: timeout, every: 0.15) { () -> String? in
            guard target.validationError == nil, let before = activeAirPlayDefaultOutputUID(),
                  let windows = axWindows(app, stage) else { return confirmation.observe(nil) }
            // Reacquire the row: a retained AX object from a replaced picker is not a snapshot proof.
            let otherNames = target.currentDiscoveredDevices.filter { $0.id != target.device.id }.map(\.name)
            let matches = matchingClickableElements(in: windows, targetName: target.device.name, stage: stage, otherTargetNames: otherNames)
            guard !matches.truncated, matches.elements.count == 1,
                  selectedState(matches.elements[0], stage) == true,
                  let after = activeAirPlayDefaultOutputUID(), before == after else {
                return confirmation.observe(nil)
            }
            return confirmation.observe(after, otherReceiverSelected: matches.otherReceiverSelected)
        }
    }

    private static func drainPendingSelection(allowNavigation: Bool = true,
                                              cancellation: RouteSwitchCancellation? = nil) -> Bool {
        let isCancelled = { cancellation?.isCancelled ?? false }
        let drain = RouteSwitchStage(timeout: 5.5, isCancelled: isCancelled)
        return runtime.barrier.recover(allowNavigation: allowNavigation, isCancelled: isCancelled, directRead: { pending in
            confirmRoute(in: pending.app, target: pending.target, stage: drain,
                         timeout: allowNavigation ? 1.0 : 5.5) != nil
        }, reopenAndRead: { pending in
            // A subsequent explicit request may reopen the dismissed picker for observation.
            // Cancelled/expired work itself never opens UI while draining its submitted action.
            // Reopening a picker for observation is
            // safe; selecting any receiver while a native request is uncertain is not.
            let observed = switchViaControlCenter(target: pending.target,
                                                  cancellation: cancellation ?? RouteSwitchCancellation(),
                                                  onLog: nil, allowSelection: false, stageOverride: drain)
            return observed.uid != nil
        })
    }

    // MARK: - Bounded AX messaging

    /// Timeout is per AXUIElement instance, not inherited by its children. Set it on EVERY object.
    private static func prepare(_ element: AXUIElement, _ stage: RouteSwitchStage) -> Bool {
        let remaining = stage.remaining
        guard remaining > 0 else { return false }
        return AXUIElementSetMessagingTimeout(element, Float(min(0.25, remaining))) == .success && !stage.hasExpired
    }

    private static func axAttribute(_ element: AXUIElement, _ attribute: String, _ stage: RouteSwitchStage) -> CFTypeRef? {
        guard prepare(element, stage) else { return nil }
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return status == .success && !stage.hasExpired ? value : nil
    }
    private static func axElement(_ element: AXUIElement, _ attribute: String, _ stage: RouteSwitchStage) -> AXUIElement? {
        guard let value = axAttribute(element, attribute, stage), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }
    private static func axString(_ element: AXUIElement, _ attribute: String, _ stage: RouteSwitchStage) -> String? {
        guard let value = axAttribute(element, attribute, stage) else { return nil }
        if let string = value as? String { return string }
        return (value as? NSAttributedString)?.string
    }
    private static func axChildren(_ element: AXUIElement, _ stage: RouteSwitchStage) -> [AXUIElement]? {
        axAttribute(element, kAXChildrenAttribute, stage) as? [AXUIElement]
    }
    private static func axWindows(_ element: AXUIElement, _ stage: RouteSwitchStage) -> [AXUIElement]? {
        axAttribute(element, kAXWindowsAttribute, stage) as? [AXUIElement]
    }
    private static func axMetadataString(_ element: AXUIElement, _ stage: RouteSwitchStage) -> String {
        [kAXIdentifierAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXValueAttribute]
            .compactMap { axString(element, $0, stage) }.joined(separator: " ")
    }
    private static func axActions(_ element: AXUIElement, _ stage: RouteSwitchStage) -> [String] {
        guard prepare(element, stage) else { return [] }
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success, !stage.hasExpired else { return [] }
        return names as? [String] ?? []
    }
    private static func performAction(_ element: AXUIElement, _ action: String, _ stage: RouteSwitchStage) -> AXError {
        guard prepare(element, stage) else { return .cannotComplete }
        return AXUIElementPerformAction(element, action as CFString)
    }
    private static func selectedState(_ element: AXUIElement, _ stage: RouteSwitchStage) -> Bool? {
        if let value = axAttribute(element, kAXSelectedAttribute, stage) as? NSNumber,
           let selected = exactSelectionState(value) { return selected }
        let role = axString(element, kAXRoleAttribute, stage) ?? ""
        if role == kAXCheckBoxRole || role == kAXRadioButtonRole,
           let value = axAttribute(element, kAXValueAttribute, stage) as? NSNumber { return exactSelectionState(value) }
        return nil
    }

    static func exactSelectionState(_ value: NSNumber) -> Bool? {
        let number = value.doubleValue
        guard number == 0 || number == 1 else { return nil }
        return number == 1
    }

    /// True means exactly one selection was submitted and may have taken effect. Unsupported
    /// operations may fall back; a timeout is terminal and must never cause a second click.
    private static func selectElement(_ element: AXUIElement, _ stage: RouteSwitchStage) -> Bool {
        guard !stage.hasExpired else { return false }
        if axString(element, kAXRoleAttribute, stage) == kAXRowRole {
            guard prepare(element, stage) else { return false }
            let status = AXUIElementSetAttributeValue(element, kAXSelectedAttribute as CFString, kCFBooleanTrue)
            if selectionMayHaveExecuted(status) { return true }
            if status != .attributeUnsupported && status != .notImplemented { return false }
        }
        guard prepare(element, stage) else { return false }
        return selectionMayHaveExecuted(AXUIElementPerformAction(element, kAXPressAction as CFString))
    }

    static func selectionMayHaveExecuted(_ status: AXError) -> Bool {
        status == .success || status == .cannotComplete
    }

    private static func findSoundPanelTrigger(in roots: [AXUIElement], stage: RouteSwitchStage) -> AXUIElement? {
        var queue = roots.map { ($0, 0) }
        var index = 0
        var best: AXUIElement?
        while index < queue.count, index < 500, !stage.hasExpired {
            let (element, depth) = queue[index]; index += 1
            let role = axString(element, kAXRoleAttribute, stage) ?? ""
            let meta = axMetadataString(element, stage).lowercased()
            if role != kAXSliderRole && role != kAXStaticTextRole, axActions(element, stage).contains(kAXPressAction) {
                if ["sound-output", "audio-output", "sound-airplay"].contains(where: { meta.contains($0) }) { return element }
                let isSound = ["sound", "声音", "聲音", "サウンド", "사운드"].contains { meta.contains($0) }
                let isVolume = ["volume", "音量", "음량", "mute", "静音", "靜音", "消音", "소리 끔"].contains { meta.contains($0) }
                if isSound && !isVolume { best = element }
            }
            if depth < 12, let children = axChildren(element, stage) { queue.append(contentsOf: children.map { ($0, depth + 1) }) }
        }
        return stage.hasExpired ? nil : best
    }

    private static func findOutputTab(in roots: [AXUIElement], stage: RouteSwitchStage) -> AXUIElement? {
        var queue = roots.map { ($0, 0) }
        var index = 0
        while index < queue.count, index < 500, !stage.hasExpired {
            let (element, depth) = queue[index]; index += 1
            let role = axString(element, kAXRoleAttribute, stage) ?? ""
            if [kAXRadioButtonRole, kAXButtonRole, "AXTabButton"].contains(role) {
                let title = axString(element, kAXTitleAttribute, stage) ?? axString(element, kAXDescriptionAttribute, stage) ?? ""
                if ["Output", "输出", "輸出", "出力", "출력"].contains(where: { equalTargetNames(title, $0) }) { return element }
            }
            if depth < 12, let children = axChildren(element, stage) { queue.append(contentsOf: children.map { ($0, depth + 1) }) }
        }
        return nil
    }

    private struct RowMatches {
        var elements: [AXUIElement] = []
        var truncated = false
        var otherReceiverSelected = false
    }
    private static func matchingClickableElements(in roots: [AXUIElement], targetName: String, stage: RouteSwitchStage,
                                                  otherTargetNames: [String] = []) -> RowMatches {
        var queue: [(AXUIElement, Int, AXUIElement?, Bool)] = roots.map { ($0, 0, nil, false) }
        var index = 0
        var matches = RowMatches()
        var otherRows: [AXUIElement] = []
        while index < queue.count, index < 700, !stage.hasExpired {
            let (element, depth, ancestor, ancestorIsRow) = queue[index]; index += 1
            let role = axString(element, kAXRoleAttribute, stage) ?? ""
            let isSelectable = [kAXRowRole, kAXCheckBoxRole, kAXButtonRole, kAXRadioButtonRole, kAXMenuItemRole].contains(role)
            // A row owns its nested text/buttons; don't count its title and child label twice.
            let isRow = role == kAXRowRole
            let nearest = ancestorIsRow ? ancestor : (isSelectable ? element : ancestor)
            let ownerIsRow = ancestorIsRow || isRow
            let labels = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].compactMap { axString(element, $0, stage) }
            if labels.contains(where: { matchesTargetName($0, targetName: targetName) }), let nearest,
               !matches.elements.contains(where: { CFEqual($0, nearest) }) { matches.elements.append(nearest) }
            if let nearest, labels.contains(where: { label in otherTargetNames.contains { matchesTargetName(label, targetName: $0) } }),
               !otherRows.contains(where: { CFEqual($0, nearest) }) { otherRows.append(nearest) }
            if let children = axChildren(element, stage), !children.isEmpty {
                if depth < 14, queue.count + children.count <= 700 {
                    queue.append(contentsOf: children.map { ($0, depth + 1, nearest, ownerIsRow) })
                } else { matches.truncated = true }
            }
        }
        if index < queue.count || stage.hasExpired { matches.truncated = true }
        if !matches.truncated { matches.otherReceiverSelected = otherRows.contains { selectedState($0, stage) == true } }
        return matches
    }
}
