import CoreAudio
import Foundation

/// One automatic attempt per default-output selection, even if HAL reuses the AirPlay UID.
/// A failed attempt, explicit stop or cancellation must survive subsequent device-list refreshes.
public struct AirPlayAutoStart: Sendable {
    public private(set) var enabled: Bool
    private var handledRevision: UInt64?

    public init(enabled: Bool) { self.enabled = enabled }

    public mutating func setEnabled(_ enabled: Bool) {
        if enabled && !self.enabled { handledRevision = nil }
        self.enabled = enabled
    }

    public mutating func suppress(revision: UInt64) {
        handledRevision = revision
    }

    public func shouldInspect(revision: UInt64, localAvailable: Bool) -> Bool {
        enabled && localAvailable && handledRevision != revision
    }

    /// Both an identified HomePod and an unbound system AirPlay route are eligible.
    /// Only the caller's fresh route check may supply a receiver-specific profile.
    public mutating func claim(inspectedRevision: UInt64, currentRevision: UInt64,
                               localAvailable: Bool) -> Bool {
        guard inspectedRevision == currentRevision,
              shouldInspect(revision: currentRevision, localAvailable: localAvailable) else { return false }
        suppress(revision: currentRevision)
        return true
    }
}

/// The local output is selected by HAL UID, never by display name or enumeration order.
public struct LocalOutputSelection: Codable, Equatable, Sendable {
    public static let speakers = "BuiltInSpeakerDevice"
    public let uid: String
    public let name: String
    public var includeSpeakers: Bool

    public init(uid: String = Self.speakers, name: String = "Mac", includeSpeakers: Bool = false) {
        self.uid = uid
        self.name = name
        self.includeSpeakers = includeSpeakers
    }

    public func usesAdditionalSpeakers(mode: RoutingMode, listening: OutputListeningMode) -> Bool {
        includeSpeakers && !uid.isEmpty && uid != Self.speakers && mode != .p2MutedFanOut && listening == .dualSync
    }

    /// Keep the original Mac preferences. A newly selected headset starts at its own volume.
    public func preferenceKey(_ key: String) -> String {
        uid == Self.speakers ? key : key + "." + uid
    }
}

/// Ordered by selection, independent of HAL enumeration. An empty list means AirPlay only.
public struct SyncOutputs: Equatable, Sendable {
    public private(set) var members: [LocalOutputSelection] = []

    public init(_ saved: [LocalOutputSelection]) {
        for device in saved where !device.uid.isEmpty && !contains(device.uid) {
            members.append(LocalOutputSelection(uid: device.uid, name: device.name))
        }
    }

    public init(migrating legacy: LocalOutputSelection) {
        self.init(legacy.includeSpeakers ? [legacy, LocalOutputSelection()] : [legacy])
    }

    /// Filtering only changes presentation. A selected output must always be removable.
    public func isVisible(uid: String, transport: UInt32, showVirtual: Bool) -> Bool {
        showVirtual || contains(uid) || (transport != kAudioDeviceTransportTypeVirtual
            && transport != kAudioDeviceTransportTypeAggregate)
    }

    public func contains(_ uid: String) -> Bool { members.contains { $0.uid == uid } }

    public mutating func set(_ device: LocalOutputSelection, enabled: Bool) {
        if !enabled { members.removeAll { $0.uid == device.uid } }
        else if !device.uid.isEmpty && !contains(device.uid) { members.append(device) }
    }

    /// Retain the running clock when a previously disconnected member returns.
    public func primary(available: Set<String>, current: String?) -> LocalOutputSelection? {
        if let current, available.contains(current), let live = members.first(where: { $0.uid == current }) {
            return live
        }
        return members.first { available.contains($0.uid) } ?? members.first
    }

    public func additional(available: Set<String>, primary: String, mode: RoutingMode,
                           listening: OutputListeningMode) -> Set<String> {
        guard mode != .p2MutedFanOut, listening == .dualSync, contains(primary),
              available.contains(primary) else { return [] }
        return Set(members.map(\.uid)).intersection(available).subtracting([primary])
    }
}

/// One local clock's signed alignment. The ring floor and trim bounds depend on
/// this output's actual engine mode and rate, not on the first selected device.
public struct OutputDelay: Equatable, Sendable {
    public let baseMs: Double
    public let trimMs: Double
    public let mode: RoutingMode
    public let sampleRate: Double

    public init(baseMs: Double, trimMs: Double, mode: RoutingMode, sampleRate: Double) {
        self.baseMs = baseMs
        self.trimMs = trimMs
        self.mode = mode
        self.sampleRate = sampleRate
    }

    public init(_ snapshot: DualOutputTelemetry) {
        self.init(baseMs: snapshot.baseDelayMs, trimMs: snapshot.manualTrimMs,
                  mode: snapshot.mode, sampleRate: snapshot.sampleRate)
    }

    public var trimRange: ClosedRange<Double>? {
        guard baseMs.isFinite, trimMs.isFinite, sampleRate.isFinite, sampleRate > 0 else { return nil }
        let minimum = mode == .p2MutedFanOut ? -3000
            : DualOutputEngine.minimumLocalDelayMs(mode: mode, sampleRate: sampleRate)
        // Keep the half-ms grid anchored at zero even near the ring buffer floor.
        let lower = max(-50, ceil((minimum - baseMs) * 2) / 2)
        let upper = min(50, floor((3000 - baseMs) * 2) / 2)
        return lower < upper ? lower...upper : nil
    }

    public var isRealizable: Bool {
        abs(trimMs) <= 50 && DualOutputEngine.isDelayRealizable(
            mode: mode, sampleRate: sampleRate, signedDelayMs: baseMs + trimMs)
    }
}

/// Concurrent drags on different devices must not supersede one another.
public struct OutputDelayEdits {
    private var next: UInt64 = 0
    private var pending: [String: UInt64] = [:]

    public init() {}

    public mutating func begin(for uid: String) -> UInt64 {
        next &+= 1
        pending[uid] = next
        return next
    }

    public mutating func accept(_ token: UInt64, for uid: String) -> Bool {
        guard pending[uid] == token else { return false }
        pending[uid] = nil
        return true
    }

    public mutating func cancel(for uid: String) { pending[uid] = nil }
    public mutating func cancelAll() { pending.removeAll() }
}
