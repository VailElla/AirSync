import Foundation

/// A calibration belongs to one physical receiver, one HAL route and one output format.
/// Stream latency is deliberately excluded: the measured residual is added to the live HAL estimate.
public struct CalibrationProfileContext: Codable, Equatable, Sendable {
    public let receiverIdentity: String
    public let homePodUID: String
    public let localUID: String
    public let mode: RoutingMode
    public let homePodSampleRate: Double
    public let localSampleRate: Double
    public let homePodChannels: Int
    public let localChannels: Int
    public let homePodBufferFrames: UInt32
    public let localBufferFrames: UInt32
    public let algorithmVersion: Int

    public init(receiverIdentity: String, homePodUID: String, localUID: String, mode: RoutingMode,
                homePodSampleRate: Double, localSampleRate: Double,
                homePodChannels: Int, localChannels: Int,
                homePodBufferFrames: UInt32, localBufferFrames: UInt32, algorithmVersion: Int = 1) {
        self.receiverIdentity = receiverIdentity
        self.homePodUID = homePodUID
        self.localUID = localUID
        self.mode = mode
        self.homePodSampleRate = homePodSampleRate
        self.localSampleRate = localSampleRate
        self.homePodChannels = homePodChannels
        self.localChannels = localChannels
        self.homePodBufferFrames = homePodBufferFrames
        self.localBufferFrames = localBufferFrames
        self.algorithmVersion = algorithmVersion
    }

    public init(receiverIdentity: String, mode: RoutingMode, homepod: HALDeviceInfo, local: HALDeviceInfo) {
        self.init(receiverIdentity: receiverIdentity, homePodUID: homepod.uid, localUID: local.uid, mode: mode,
                  homePodSampleRate: homepod.nominalSampleRate, localSampleRate: local.nominalSampleRate,
                  homePodChannels: homepod.outputChannels, localChannels: local.outputChannels,
                  homePodBufferFrames: homepod.bufferFrameSizeOutput ?? 0,
                  localBufferFrames: local.bufferFrameSizeOutput ?? 0)
    }

    var isValid: Bool {
        !receiverIdentity.isEmpty && !homePodUID.isEmpty && !localUID.isEmpty && homePodUID != localUID
            && homePodSampleRate.isFinite && homePodSampleRate > 0
            && localSampleRate.isFinite && localSampleRate > 0
            && homePodChannels > 0 && localChannels > 0
            && homePodBufferFrames > 0 && localBufferFrames > 0 && algorithmVersion == 1
    }

    func isSamePairAndMode(as other: Self) -> Bool {
        receiverIdentity == other.receiverIdentity && homePodUID == other.homePodUID
            && localUID == other.localUID && mode == other.mode
    }
}

/// Control-plane persistence only; never called by an audio callback.
/// The lock protects read/modify/write transactions, including callers outside the menu bar actor.
public final class CalibrationProfileStore: @unchecked Sendable {
    public static let storageKey = "airsync.calibrationProfiles.v1"
    public static let maximumAge: TimeInterval = 30 * 24 * 60 * 60
    private struct Record: Codable {
        let context: CalibrationProfileContext
        let offsetMs: Double
        let measuredAt: Date
    }
    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func offset(for context: CalibrationProfileContext, now: Date = Date()) -> Double? {
        guard context.isValid else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return records().last(where: { $0.context == context && valid($0, now: now) })?.offsetMs
    }

    @discardableResult
    public func save(offsetMs: Double, for context: CalibrationProfileContext, now: Date = Date()) -> Bool {
        guard context.isValid, offsetMs.isFinite, abs(offsetMs) <= 3000,
              now.timeIntervalSince1970.isFinite else { return false }
        lock.lock()
        defer { lock.unlock() }
        var current = records().filter { $0.context != context && valid($0, now: now) }
        current.append(Record(context: context, offsetMs: offsetMs, measuredAt: now))
        // Bound preference growth when devices and formats change repeatedly.
        let retained = Array(current.suffix(32))
        guard let data = try? JSONEncoder().encode(retained) else { return false }
        defaults.set(data, forKey: Self.storageKey)
        return true
    }

    /// Forget all format variants of this pair/mode after a disconnect, wake, or explicit reset.
    public func invalidate(_ context: CalibrationProfileContext) {
        lock.lock()
        defer { lock.unlock() }
        let retained = records().filter { !$0.context.isSamePairAndMode(as: context) }
        if let data = try? JSONEncoder().encode(retained) {
            defaults.set(data, forKey: Self.storageKey)
        } else {
            defaults.removeObject(forKey: Self.storageKey)
        }
    }

    private func records() -> [Record] {
        guard let data = defaults.data(forKey: Self.storageKey), data.count <= 256_000,
              let records = try? JSONDecoder().decode([Record].self, from: data) else { return [] }
        return records
    }

    private func valid(_ record: Record, now: Date) -> Bool {
        let age = now.timeIntervalSince(record.measuredAt)
        return record.context.isValid && record.offsetMs.isFinite && abs(record.offsetMs) <= 3000
            && age.isFinite && age >= 0 && age <= Self.maximumAge
    }
}
