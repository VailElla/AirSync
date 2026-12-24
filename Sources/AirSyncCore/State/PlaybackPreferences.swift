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
