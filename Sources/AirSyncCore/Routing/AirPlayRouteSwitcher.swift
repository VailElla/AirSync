import AirSyncRouteReader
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

public enum AirPlayRouteSwitchResult: Equatable, Sendable {
    case alreadyActive(deviceUID: String)
    case identifiedSystemReceiver(deviceUID: String)
    case currentSystemAirPlay(deviceUID: String)
    case manuallyConfirmed(deviceUID: String)
    case switchedViaHAL(deviceUID: String)
    case switchedViaControlCenter(deviceUID: String, targetName: String)
    case switchedViaSystemSettings(deviceUID: String, targetName: String)
    case needsAccessibilityPermission(targetName: String)
    case cancelled
    case failed(String)

    public var succeeded: Bool { activeDeviceUID != nil }
    public var activeDeviceUID: String? {
        switch self {
        case .alreadyActive(let uid), .identifiedSystemReceiver(let uid), .currentSystemAirPlay(let uid), .manuallyConfirmed(let uid), .switchedViaHAL(let uid),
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

/// One monotonic budget for the route confirmation reads.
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

}

/// Observes the selected system output. Only an explicit switch to a local device writes HAL.
public enum AirPlayRouteSwitcher {
    private static let switchQueue = DispatchQueue(label: "com.airsync.route-switcher", qos: .userInitiated)
    private static let requests = RouteSwitchRequests()
    @available(*, deprecated, message: "Route confirmation no longer uses Accessibility.")
    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool { false }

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
        await confirmHomePod(target: target, cancellation: cancellation)
    }

    private static func isGenericOutputName(_ name: String) -> Bool {
        ["", "AirPlay", "HomePod", "隔空播放", "隔空播放裝置", "AirPlay Output"].contains { equalTargetNames(name, $0) }
    }

    /// Name-only proof. A generic label requires separate peer evidence or the user's confirmation.
    public static func canConfirmOutput(named outputName: String, target: AirPlayRouteTarget,
                                        userConfirmed: Bool) -> Bool {
        guard target.validationError == nil else { return false }
        if isGenericOutputName(outputName) { return userConfirmed }
        return matchesTargetName(outputName, targetName: target.device.name)
    }

    static func classifyCurrentOutput(uid: String, name: String?, systemReceiverIDs: [String]?,
                                      target: AirPlayRouteTarget?, userConfirmed: Bool,
                                      followSystem: Bool) -> AirPlayRouteSwitchResult? {
        let unbound: AirPlayRouteSwitchResult? = followSystem && !userConfirmed ? .currentSystemAirPlay(deviceUID: uid) : nil
        guard let target, target.validationError == nil else { return unbound }
        if let ids = systemReceiverIDs, !ids.isEmpty {
            // Preserve multiple/unknown members. A routable group is not proof of one receiver.
            guard ids.count == 1 else { return unbound }
            if let observed = BonjourAirPlayDevice.normalizedDeviceID(ids[0]) {
                // Opaque identifiers are not directly comparable with a Bonjour deviceid.
                if observed.count == 12 && observed.allSatisfy(\.isHexDigit) {
                    return observed == target.device.deviceID ? .identifiedSystemReceiver(deviceUID: uid) : unbound
                }
            }
        }
        if let name, canConfirmOutput(named: name, target: target, userConfirmed: userConfirmed) {
            return userConfirmed ? .manuallyConfirmed(deviceUID: uid) : .alreadyActive(deviceUID: uid)
        }
        return unbound
    }

    public static func confirmHomePod(target: AirPlayRouteTarget,
                                     cancellation: RouteSwitchCancellation = RouteSwitchCancellation(),
                                     openPickerIfNeeded: Bool = false, userConfirmed: Bool = false) async -> AirPlayRouteSwitchResult {
        await inspectCurrentAirPlay(target: target, cancellation: cancellation, userConfirmed: userConfirmed, followSystem: false)
    }

    /// A following session can use a live HAL endpoint without assigning it any physical identity.
    public static func inspectCurrentAirPlay(target: AirPlayRouteTarget?, cancellation: RouteSwitchCancellation,
                                            userConfirmed: Bool, followSystem: Bool) async -> AirPlayRouteSwitchResult {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                switchQueue.async {
                    let stage = RouteSwitchStage(timeout: 1, isCancelled: { cancellation.isCancelled })
                    var previousID: AudioDeviceID?
                    var previousResult: AirPlayRouteSwitchResult?
                    let confirmed = stage.poll(for: 1, every: 0.12) { () -> AirPlayRouteSwitchResult? in
                        let deviceID = HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice)
                        guard HALProber.getUInt32(deviceID, selector: kAudioDevicePropertyTransportType).0 == kAudioDeviceTransportTypeAirPlay,
                              HALProber.isLiveOutputDevice(deviceID),
                              let uid = HALProber.getString(deviceID, selector: kAudioDevicePropertyDeviceUID).0, !uid.isEmpty,
                              target?.preferredHALUID.map({ $0 == uid }) ?? true else {
                            previousID = nil
                            previousResult = nil
                            return nil
                        }
                        let ids = target != nil ? ASCurrentSystemAudioReceiverIDs() : nil
                        let name = HALProber.getString(deviceID, selector: kAudioObjectPropertyName).0
                        let proof = classifyCurrentOutput(uid: uid, name: name, systemReceiverIDs: ids,
                                                          target: target, userConfirmed: userConfirmed, followSystem: followSystem)
                        defer { previousID = deviceID; previousResult = proof }
                        guard previousID == deviceID, proof == previousResult,
                              HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice) == deviceID
                        else { return nil }
                        return proof
                    }
                    let result = confirmed ?? .failed(target?.validationError ?? "The current AirPlay receiver was not confirmed.")
                    continuation.resume(returning: cancellation.isCancelled ? .cancelled : result)
                }
            }
        } onCancel: { cancellation.cancel() }
    }
}
