import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// Pure, deterministic volume synchronization math shared by `VolumeFollower`, `SystemVolumeController`, and unit tests.
public enum VolumeSyncMath {
    @inline(__always)
    public static func clampUnit(_ value: Float32) -> Float32 {
        guard value.isFinite else { return 0.0 }
        return max(0.0, min(1.0, value))
    }

    @inline(__always)
    public static func clampOffset(_ offset: Float32) -> Float32 {
        guard offset.isFinite else { return 0.0 }
        return max(-1.0, min(1.0, offset))
    }

    /// Computes relative offset (`local - primary`) in `[-1.0, +1.0]`.
    public static func balanceOffset(primary: Float32, local: Float32) -> Float32 {
        clampOffset(clampUnit(local) - clampUnit(primary))
    }

    /// Computes displayed master volume from available speaker volumes.
    public static func masterVolume(primary: Float32?, local: Float32?) -> Float32 {
        switch (primary, local) {
        case (let p?, let l?):
            return clampUnit((clampUnit(p) + clampUnit(l)) * 0.5)
        case (let p?, nil):
            return clampUnit(p)
        case (nil, let l?):
            return clampUnit(l)
        case (nil, nil):
            return 0.0
        }
    }

    /// Splits a master volume slider value into `(primary, local)` while preserving `balanceOffset = local - primary`.
    /// Extreme ends (`<= 0.001` and `>= 0.999`) cleanly reach full silence or full output on both speakers.
    public static func splitMasterVolume(_ master: Float32, balanceOffset: Float32) -> (primary: Float32, local: Float32) {
        let m = clampUnit(master)
        let off = clampOffset(balanceOffset)
        if m <= 0.001 {
            return (0.0, 0.0)
        }
        if m >= 0.999 {
            return (1.0, 1.0)
        }
        let half = off * 0.5
        return (clampUnit(m - half), clampUnit(m + half))
    }

    /// Computes mirrored local hardware volume when primary (HomePod) changes externally (e.g. macOS volume keys).
    public static func mirroredLocalVolume(fromPrimary primary: Float32, balanceOffset: Float32) -> Float32 {
        let p = clampUnit(primary)
        if p <= 0.0001 {
            return 0.0
        }
        return clampUnit(p + clampOffset(balanceOffset))
    }
}

/// Snapshot of real-time hardware volume & mute states across HomePod (primary) and Mac (local).
public struct VolumeSnapshot: Equatable, Sendable {
    public let primaryAvailable: Bool
    public let primaryVolume: Float32
    public let primaryMuted: Bool
    public let localAvailable: Bool
    public let localVolume: Float32
    public let localMuted: Bool
    public let masterVolume: Float32
    public let syncEnabled: Bool
    public let balanceOffset: Float32
    /// True when a primary mute event should also mute the DSP local path (`localGainSmoother`),
    /// and false when the user explicitly muted HomePod alone while keeping Mac playing.
    public let shouldMirrorMuteToLocal: Bool
    /// True while HomePod is intentionally kept mounted & muted for instant zero-disconnect Mac-only passthrough.
    public let primarySilencedForLocalOnly: Bool

    func mutesLocalPlayback(softwareMuted: Bool) -> Bool {
        softwareMuted || localMuted || (syncEnabled && shouldMirrorMuteToLocal)
    }

    public init(
        primaryAvailable: Bool,
        primaryVolume: Float32,
        primaryMuted: Bool,
        localAvailable: Bool,
        localVolume: Float32,
        localMuted: Bool,
        masterVolume: Float32,
        syncEnabled: Bool,
        balanceOffset: Float32,
        shouldMirrorMuteToLocal: Bool,
        primarySilencedForLocalOnly: Bool = false
    ) {
        self.primaryAvailable = primaryAvailable
        self.primaryVolume = primaryVolume
        self.primaryMuted = primaryMuted
        self.localAvailable = localAvailable
        self.localVolume = localVolume
        self.localMuted = localMuted
        self.masterVolume = masterVolume
        self.syncEnabled = syncEnabled
        self.balanceOffset = balanceOffset
        self.shouldMirrorMuteToLocal = shouldMirrorMuteToLocal
        self.primarySilencedForLocalOnly = primarySilencedForLocalOnly
    }
}

/// Only the main follower classifies system changes. Other taps share AirPlay but
/// must never write to it, or treat an independent AirPlay slider edit as a key press.
public enum GroupVolumeChange: Sendable, Equatable {
    case external(volume: Float?, mute: Bool?)
    case master(level: Float, primary: Float)
    case rebase(primary: Float)
    case mute(Bool)
    case match(primary: Float)

    func targets(offset: Float) -> (volume: Float?, mute: Bool?) {
        switch self {
        case let .external(volume, mute):
            return (volume.map { VolumeSyncMath.mirroredLocalVolume(fromPrimary: $0, balanceOffset: offset) }, mute)
        case let .master(level, primary):
            let value: Float = level <= 0.001 ? 0 : level >= 0.999 ? 1 : VolumeSyncMath.clampUnit(primary + offset)
            return (value, level > 0.001 ? false : nil)
        case let .mute(muted): return (nil, muted)
        case .match(let primary): return (VolumeSyncMath.clampUnit(primary), nil)
        case .rebase: return (nil, nil)
        }
    }
}

struct EchoGuardState {
    var expectedVolume: Float32?
    var volumeUntil: Double = 0
    var expectedMute: Bool?
    var muteUntil: Double = 0

    mutating func recordVolumeWrite(_ value: Float32, now: Double, window: Double = 0.35) {
        expectedVolume = value
        volumeUntil = now + window
    }

    mutating func recordMuteWrite(_ muted: Bool, now: Double, window: Double = 0.35) {
        expectedMute = muted
        muteUntil = now + window
    }

    func matchesVolumeEcho(_ value: Float32, now: Double) -> Bool {
        guard now <= volumeUntil, let exp = expectedVolume else { return false }
        return abs(value - exp) <= 0.025
    }

    func matchesMuteEcho(_ muted: Bool, now: Double) -> Bool {
        guard now <= muteUntil, let exp = expectedMute else { return false }
        return muted == exp
    }
}

/// HAL frequently coalesces volume and mute notifications. Only a property that actually
/// changed may overwrite independent speaker controls; an unrelated notification is not intent.
struct VolumeMirrorDecision: Equatable {
    let volume: Bool
    let mute: Bool

    init(previousVolume: Float32?, previousMute: Bool?, volume: Float32?, mute: Bool?,
         initial: Bool, volumeEcho: Bool, muteEcho: Bool, independentlyMuted: Bool) {
        let volumeChanged = volume.map { value in
            previousVolume.map { abs(value - $0) > 0.0001 } ?? true
        } ?? false
        let muteChanged = mute.map { $0 != previousMute } ?? false
        let wasSilent = (previousMute ?? false) || (previousVolume.map { $0 <= 0.0001 } ?? false)
        let isSilent = (mute ?? previousMute ?? false) || (volume.map { $0 <= 0.0001 } ?? false)
        self.volume = volume != nil && (initial || (volumeChanged && !volumeEcho))
        self.mute = !(independentlyMuted && (mute ?? previousMute ?? false)) && (
            initial || (muteChanged && !muteEcho)
            || (volumeChanged && !volumeEcho && wasSilent != isSilent)
        )
    }
}

/// Uses the raw hardware mute, which is independent of a volume of zero.
struct PrimaryMuteOverride {
    private(set) var previousMute: Bool?
    var isActive: Bool { previousMute != nil }

    mutating func silence(read: () -> Bool?, write: (Bool) -> Bool) -> Bool {
        guard let muted = read() else { return false }
        if previousMute == nil { previousMute = muted }
        return muted || write(true)
    }

    mutating func restore(read: () -> Bool?, write: (Bool) -> Bool) -> Bool {
        guard let previousMute else { return true }
        guard read() == previousMute || write(previousMute) else { return false }
        self.previousMute = nil
        return true
    }
}

/// Tracks primary (HomePod/AirPlay) and local (Mac) hardware volume & mute, supporting both
/// synchronized master/keyboard control (with optional balance offset) and independent per-speaker control.
///
/// Proven on macOS 27.2 hardware: `CATapDescription` Process Tap delivers PRE-VOLUME, PRE-MUTE PCM.
/// Therefore mirroring HomePod hardware volume/mute onto `BuiltInSpeakerDevice` yields zero `vol²`
/// double-attenuation, guarantees silence when muted via keyboard Mute key, AND allows muting HomePod
/// alone while Mac continues playing cleanly.
public final class VolumeFollower: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.airsync.volume-follower", qos: .utility)
    private let lock = NSLock()
    /// Serializes hardware volume/mute writes between listener callbacks, UI actions, and `stop(restoreLocalHardware:)`.
    /// Lock ordering invariant: ALWAYS acquire `ioLock` before `lock` (never `lock` -> `ioLock`).
    private let ioLock = NSLock()
    private let primaryDeviceID: AudioDeviceID
    private let localDeviceID: AudioDeviceID
    private let isPrimaryRouteCurrent: @Sendable () -> Bool

    private var mirrorHardwareVolumeToLocal: Bool
    private var balanceOffset: Float32
    private var primaryMutedIndependently: Bool = false
    private var lastMirroredMuteToLocal: Bool = false
    private var primaryMuteOverride = PrimaryMuteOverride()

    private var savedLocalVolume: Float32?
    private var savedLocalMuted: Bool?
    private var hasSavedLocal = false

    private var primaryEcho = EchoGuardState()
    private var localEcho = EchoGuardState()

    private let primaryVolumeBits = Atomic<UInt32>(Float32(0.0).bitPattern)
    private let hasPrimaryVolume = Atomic<Bool>(false)
    private let primaryMutedAtomic = Atomic<Bool>(false)
    private let localVolumeBits = Atomic<UInt32>(Float32(0.0).bitPattern)
    private let hasLocalVolume = Atomic<Bool>(false)
    private let localMutedAtomic = Atomic<Bool>(false)
    // Only used when a live output cannot apply a mute in hardware.
    private let localMuteFallback = Atomic<Bool>(false)

    private let listenerOwner = UUID()
    private let listenerRegistry = HALPropertyListenerRegistry.shared
    private var registeredListeners: [UUID] = []
    private var listenerFailure: OSStatus?
    private var active = false
    private var listenerGeneration: UInt64 = 0
    private var lastPrimaryHardwareVolume: Float32?
    private var lastPrimaryHardwareMute: Bool?
    private var savedLocalUID: String?
    private var boundPrimaryUID: String?

    /// Legacy callback kept for backwards compatibility (fired with `(primaryVolume, shouldMirrorMuteToLocal)`).
    public var onVolumeStateChanged: (@Sendable (Float32, Bool) -> Void)?
    /// Detailed bidirectional callback fired on every hardware or user-initiated volume/mute update.
    public var onDetailedVolumeChanged: (@Sendable (VolumeSnapshot) -> Void)?
    var onExternalVolumeChange: (@Sendable (GroupVolumeChange) -> Void)?
    var onLocalOnlyMuteLost: (@Sendable () -> Void)?
    var onPrimaryMuteRestoreSkipped: (@Sendable () -> Void)?

    public init(
        primaryDeviceID: AudioDeviceID,
        localDeviceID: AudioDeviceID,
        mirrorHardwareVolumeToLocal: Bool = true,
        initialBalanceOffset: Float32 = 0.0,
        isPrimaryRouteCurrent: @escaping @Sendable () -> Bool = { true }
    ) {
        self.primaryDeviceID = primaryDeviceID
        self.localDeviceID = localDeviceID
        self.mirrorHardwareVolumeToLocal = mirrorHardwareVolumeToLocal
        self.balanceOffset = VolumeSyncMath.clampOffset(initialBalanceOffset)
        self.isPrimaryRouteCurrent = isPrimaryRouteCurrent
    }

    deinit {
        stopAndRestore()
    }

    // MARK: - Public Static Hardware Helpers

    public static func readHardwareState(_ deviceID: AudioDeviceID) -> (volume: Float32?, muted: Bool?) {
        guard deviceID != kAudioObjectUnknown else { return (nil, nil) }
        return (readVolumeStatic(deviceID), readMuteStatic(deviceID))
    }

    @discardableResult
    public static func writeHardwareVolume(_ deviceID: AudioDeviceID, volume: Float32) -> Bool {
        guard deviceID != kAudioObjectUnknown else { return false }
        return writeVolumeStatic(deviceID, value: VolumeSyncMath.clampUnit(volume))
    }

    @discardableResult
    public static func writeHardwareMute(_ deviceID: AudioDeviceID, muted: Bool) -> Bool {
        guard deviceID != kAudioObjectUnknown else { return false }
        return writeMuteStatic(deviceID, muted: muted)
    }

    public static func restoreHardwareState(_ deviceID: AudioDeviceID, volume: Float32?, muted: Bool?) {
        guard deviceID != kAudioObjectUnknown else { return }
        // Unmute BEFORE restoring volume if originally unmuted so CoreAudio doesn't clamp volume to 0.
        if muted == false {
            _ = writeMuteStatic(deviceID, muted: false)
            if let v = volume {
                _ = writeVolumeStatic(deviceID, value: v)
            }
        } else {
            if let v = volume {
                _ = writeVolumeStatic(deviceID, value: v)
            }
            if let m = muted {
                _ = writeMuteStatic(deviceID, muted: m)
            }
        }
    }

    // MARK: - Live State Readers

    public var currentPrimaryVolume: Float32 {
        hasPrimaryVolume.load(ordering: .acquiring)
            ? Float32(bitPattern: primaryVolumeBits.load(ordering: .acquiring))
            : 0.0
    }

    public var isPrimaryMuted: Bool {
        primaryMutedAtomic.load(ordering: .acquiring)
            || (hasPrimaryVolume.load(ordering: .acquiring) && currentPrimaryVolume <= 0.0001)
    }

    public var currentLocalVolume: Float32 {
        hasLocalVolume.load(ordering: .acquiring)
            ? Float32(bitPattern: localVolumeBits.load(ordering: .acquiring))
            : 0.0
    }

    public var isLocalMuted: Bool {
        localMuteFallback.load(ordering: .acquiring) || localMutedAtomic.load(ordering: .acquiring)
            || (hasLocalVolume.load(ordering: .acquiring) && currentLocalVolume <= 0.0001)
    }

    public var isMirrorEnabled: Bool {
        lock.lock()
        let v = mirrorHardwareVolumeToLocal
        lock.unlock()
        return v
    }

    public var currentBalanceOffset: Float32 {
        lock.lock()
        let v = balanceOffset
        lock.unlock()
        return v
    }

    public func currentSnapshot() -> VolumeSnapshot {
        lock.lock()
        let sync = mirrorHardwareVolumeToLocal
        let off = balanceOffset
        let mirrorMute = lastMirroredMuteToLocal
        let localOnlySilence = primaryMuteOverride.isActive
        lock.unlock()

        let hasP = hasPrimaryVolume.load(ordering: .acquiring)
        let pVol = hasP ? Float32(bitPattern: primaryVolumeBits.load(ordering: .acquiring)) : 0.0
        let pMuted = primaryMutedAtomic.load(ordering: .acquiring) || (hasP && pVol <= 0.0001)
        let hasL = hasLocalVolume.load(ordering: .acquiring)
        let lVol = hasL ? Float32(bitPattern: localVolumeBits.load(ordering: .acquiring)) : 0.0
        let lMuted = localMuteFallback.load(ordering: .acquiring) || localMutedAtomic.load(ordering: .acquiring) || (hasL && lVol <= 0.0001)

        return VolumeSnapshot(
            primaryAvailable: hasP,
            primaryVolume: pVol,
            primaryMuted: pMuted,
            localAvailable: hasL,
            localVolume: lVol,
            localMuted: lMuted,
            masterVolume: VolumeSyncMath.masterVolume(primary: hasP ? pVol : nil, local: hasL ? lVol : nil),
            syncEnabled: sync,
            balanceOffset: off,
            shouldMirrorMuteToLocal: mirrorMute,
            primarySilencedForLocalOnly: localOnlySilence
        )
    }

    // MARK: - Lifecycle

    public var lastListenerError: OSStatus? {
        lock.lock()
        defer { lock.unlock() }
        return listenerFailure
    }

    public var didCleanlyStop: Bool {
        ioLock.lock()
        defer { ioLock.unlock() }
        lock.lock()
        let stopped = !active
        let tokens = registeredListeners
        lock.unlock()
        return stopped && !tokens.contains { listenerRegistry.contains($0) }
    }

    @discardableResult
    public func start() -> Bool { (try? start(silencingPrimary: false).get()) != nil }

    func start(silencingPrimary: Bool) -> Result<Void, DualOutputError> {
        ioLock.lock()
        lock.lock()
        guard !active else {
            lock.unlock()
            ioLock.unlock()
            return .success(())
        }
        let previous = registeredListeners
        lock.unlock()
        guard listenerRegistry.remove(previous) else {
            lock.lock()
            listenerFailure = listenerRegistry.removalError(for: previous)
            lock.unlock()
            ioLock.unlock()
            return .failure(.monitoringFailed)
        }
        lock.lock()
        registeredListeners.removeAll()
        listenerFailure = nil
        active = true
        listenerGeneration &+= 1
        let generation = listenerGeneration
        primaryEcho = EchoGuardState()
        localEcho = EchoGuardState()
        lastPrimaryHardwareVolume = nil
        lastPrimaryHardwareMute = nil
        primaryMutedIndependently = false
        lastMirroredMuteToLocal = false
        savedLocalUID = HALProber.getString(localDeviceID, selector: kAudioDevicePropertyDeviceUID).0
        boundPrimaryUID = HALProber.getString(primaryDeviceID, selector: kAudioDevicePropertyDeviceUID).0

        savedLocalVolume = Self.readVolumeStatic(localDeviceID)
        savedLocalMuted = Self.readMuteStatic(localDeviceID)
        hasSavedLocal = true
        hasPrimaryVolume.store(false, ordering: .releasing)
        hasLocalVolume.store(savedLocalVolume != nil, ordering: .releasing)
        localMuteFallback.store(false, ordering: .releasing)
        localMutedAtomic.store(savedLocalMuted ?? false, ordering: .releasing)
        if let lv = savedLocalVolume {
            localVolumeBits.store(lv.bitPattern, ordering: .releasing)
            hasLocalVolume.store(true, ordering: .releasing)
        }
        if let lm = savedLocalMuted {
            localMutedAtomic.store(lm, ordering: .releasing)
        }

        registerVolumeAndMuteListenersLocked(deviceID: primaryDeviceID) { [weak self] in
            self?.syncFromPrimary(initialSync: false, generation: generation)
        }
        if localDeviceID != primaryDeviceID {
            registerVolumeAndMuteListenersLocked(deviceID: localDeviceID) { [weak self] in
                self?.handleLocalHardwareChange(generation: generation)
            }
        }
        let registered = listenerFailure == nil
        let tokens = registeredListeners
        if !registered {
            active = false
            listenerGeneration &+= 1
            hasSavedLocal = false
        }
        lock.unlock()

        guard registered else {
            _ = listenerRegistry.remove(tokens)
            lock.lock()
            registeredListeners = tokens.filter { listenerRegistry.contains($0) }
            lock.unlock()
            ioLock.unlock()
            return .failure(.monitoringFailed)
        }
        if silencingPrimary && !updatePrimaryMuteOverride(true) {
            lock.withLock { active = false }
            ioLock.unlock()
            return .failure(.homePodMuteUnavailable)
        }
        ioLock.unlock()
        // Initial read & sync belongs to this lifecycle, even if stop/start raced the unlock.
        syncFromPrimary(initialSync: !silencingPrimary, generation: generation)
        return .success(())
    }

    @discardableResult
    public func stopAndRestore() -> Bool {
        stop(restoreLocalHardware: true)
    }

    @discardableResult
    public func stop(restoreLocalHardware: Bool) -> Bool {
        ioLock.lock()
        lock.lock()
        guard active || !registeredListeners.isEmpty || primaryMuteOverride.isActive else {
            lock.unlock()
            ioLock.unlock()
            return true
        }
        active = false
        listenerGeneration &+= 1
        let listeners = registeredListeners
        let shouldRestore = restoreLocalHardware && hasSavedLocal
        let restoreVol = savedLocalVolume
        let restoreMute = savedLocalMuted
        hasSavedLocal = false
        hasPrimaryVolume.store(false, ordering: .releasing)
        hasLocalVolume.store(false, ordering: .releasing)
        lock.unlock()

        var restoredPrimary = true
        if lock.withLock({ primaryMuteOverride.isActive }) {
            if canWritePrimaryMuteOverride() {
                restoredPrimary = updatePrimaryMuteOverride(false)
            } else {
                // A generic AirPlay UID can now point to a different receiver. Leave that route alone.
                let skipped = lock.withLock {
                    let skipped = primaryMuteOverride.previousMute == false
                    primaryMuteOverride = PrimaryMuteOverride()
                    return skipped
                }
                if skipped { onPrimaryMuteRestoreSkipped?() }
            }
        }

        let removed = listenerRegistry.remove(listeners)
        lock.lock()
        registeredListeners = listeners.filter { listenerRegistry.contains($0) }
        if !removed { listenerFailure = listenerRegistry.removalError(for: listeners) }
        lock.unlock()

        if shouldRestore, let savedLocalUID,
           HALProber.getString(localDeviceID, selector: kAudioDevicePropertyDeviceUID).0 == savedLocalUID {
            Self.restoreHardwareState(localDeviceID, volume: restoreVol, muted: restoreMute)
        }
        ioLock.unlock()
        return removed && restoredPrimary
    }

    // MARK: - Interactive Volume Controls (Live Synced + Independent)

    /// Live-toggles volume sync mode without restarting the audio pipeline.
    /// Captures the current `(local - primary)` balance offset when turning sync ON so speaker levels never jump.
    public func setMirrorEnabled(_ enabled: Bool) {
        ioLock.lock()
        lock.lock()
        let wasActive = active
        mirrorHardwareVolumeToLocal = enabled
        if enabled {
            if hasPrimaryVolume.load(ordering: .acquiring) && hasLocalVolume.load(ordering: .acquiring) {
                balanceOffset = VolumeSyncMath.balanceOffset(primary: currentPrimaryVolume, local: currentLocalVolume)
            }
            if !primaryMutedIndependently {
                lastMirroredMuteToLocal = isPrimaryMuted
            }
        } else {
            lastMirroredMuteToLocal = false
        }
        let legacyCb = onVolumeStateChanged
        let detailCb = onDetailedVolumeChanged
        lock.unlock()
        ioLock.unlock()

        guard wasActive else { return }
        let snap = currentSnapshot()
        legacyCb?(snap.primaryVolume, snap.shouldMirrorMuteToLocal)
        detailCb?(snap)
    }

    /// Controls BOTH HomePod and Mac simultaneously while preserving any user-configured balance offset.
    public func setSyncedMasterVolume(_ master: Float32) {
        ioLock.lock()
        lock.lock()
        guard active, !primaryMuteOverride.isActive else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let off = balanceOffset
        let now = ProcessInfo.processInfo.systemUptime
        let (pTarget, lTarget) = VolumeSyncMath.splitMasterVolume(master, balanceOffset: off)
        let unmute = master > 0.001

        primaryEcho.recordVolumeWrite(pTarget, now: now)
        localEcho.recordVolumeWrite(lTarget, now: now)
        if unmute {
            primaryEcho.recordMuteWrite(false, now: now)
            localEcho.recordMuteWrite(false, now: now)
            primaryMutedIndependently = false
            lastMirroredMuteToLocal = false
        } else {
            lastMirroredMuteToLocal = true
        }
        let legacyCb = onVolumeStateChanged
        let detailCb = onDetailedVolumeChanged
        lock.unlock()

        if unmute {
            writePrimaryMute(false)
            writeLocalMute(false)

        }
        writePrimaryVolume(pTarget)
        writeLocalVolume(lTarget)

        ioLock.unlock()

        let snap = currentSnapshot()
        legacyCb?(snap.primaryVolume, snap.shouldMirrorMuteToLocal)
        detailCb?(snap)
    }

    /// Mutes or unmutes BOTH HomePod and Mac synchronously.
    public func setSyncedMasterMute(_ muted: Bool) {
        ioLock.lock()
        lock.lock()
        guard active, !primaryMuteOverride.isActive else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        primaryEcho.recordMuteWrite(muted, now: now)
        localEcho.recordMuteWrite(muted, now: now)
        primaryMutedIndependently = false
        lastMirroredMuteToLocal = muted
        let legacyCb = onVolumeStateChanged
        let detailCb = onDetailedVolumeChanged
        lock.unlock()

        writePrimaryMute(muted)
        writeLocalMute(muted)

        ioLock.unlock()

        let snap = currentSnapshot()
        legacyCb?(snap.primaryVolume, snap.shouldMirrorMuteToLocal)
        detailCb?(snap)
    }

    /// Adjusts HomePod hardware volume independently (updating balance offset without overwriting Mac).
    public func setPrimaryVolumeIndependent(_ value: Float32) {
        let clamped = VolumeSyncMath.clampUnit(value)
        ioLock.lock()
        lock.lock()
        guard active, !primaryMuteOverride.isActive else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let unmute = clamped > 0.001 && isPrimaryMuted
        primaryEcho.recordVolumeWrite(clamped, now: now)
        if unmute {
            primaryEcho.recordMuteWrite(false, now: now)
            primaryMutedIndependently = false
        }
        let localVol = hasLocalVolume.load(ordering: .acquiring) ? currentLocalVolume : clamped
        balanceOffset = VolumeSyncMath.balanceOffset(primary: clamped, local: localVol)
        let legacyCb = onVolumeStateChanged
        let detailCb = onDetailedVolumeChanged
        lock.unlock()

        if unmute {
            writePrimaryMute(false)

        }
        writePrimaryVolume(clamped)

        ioLock.unlock()

        let snap = currentSnapshot()
        legacyCb?(snap.primaryVolume, snap.shouldMirrorMuteToLocal)
        detailCb?(snap)
    }

    /// Mutes or unmutes HomePod ONLY without muting Mac (works cleanly because Process Tap is pre-mute!).
    public func setPrimaryMuteIndependent(_ muted: Bool) {
        ioLock.lock()
        lock.lock()
        guard active, !primaryMuteOverride.isActive else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        primaryEcho.recordMuteWrite(muted, now: now)
        primaryMutedIndependently = muted
        // Explicitly do NOT mirror independent HomePod mute onto Mac!
        lastMirroredMuteToLocal = false
        let legacyCb = onVolumeStateChanged
        let detailCb = onDetailedVolumeChanged
        lock.unlock()

        writePrimaryMute(muted)

        ioLock.unlock()

        let snap = currentSnapshot()
        legacyCb?(snap.primaryVolume, snap.shouldMirrorMuteToLocal)
        detailCb?(snap)
    }

    /// Adjusts Mac hardware volume independently (updating balance offset without touching HomePod).
    public func setLocalVolumeIndependent(_ value: Float32) {
        let clamped = VolumeSyncMath.clampUnit(value)
        ioLock.lock()
        lock.lock()
        guard active else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let unmute = clamped > 0.001 && isLocalMuted
        localEcho.recordVolumeWrite(clamped, now: now)
        if unmute {
            localEcho.recordMuteWrite(false, now: now)
            lastMirroredMuteToLocal = false
            primaryMutedIndependently = isPrimaryMuted
        }
        let primaryVol = hasPrimaryVolume.load(ordering: .acquiring) ? currentPrimaryVolume : clamped
        balanceOffset = VolumeSyncMath.balanceOffset(primary: primaryVol, local: clamped)
        let detailCb = onDetailedVolumeChanged
        lock.unlock()

        if unmute {
            writeLocalMute(false)

        }
        writeLocalVolume(clamped)

        ioLock.unlock()

        detailCb?(currentSnapshot())
    }

    /// Mutes or unmutes Mac hardware independently without affecting HomePod.
    public func setLocalMuteIndependent(_ muted: Bool) {
        ioLock.lock()
        lock.lock()
        guard active else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        localEcho.recordMuteWrite(muted, now: now)
        if !muted {
            lastMirroredMuteToLocal = false
            primaryMutedIndependently = isPrimaryMuted
        }
        let detailCb = onDetailedVolumeChanged
        lock.unlock()

        writeLocalMute(muted)

        ioLock.unlock()

        detailCb?(currentSnapshot())
    }

    /// A mode change takes effect only after a readback from the current default output.
    func setPrimarySilencedForLocalOnly(_ enabled: Bool) -> Bool {
        let (applied, cleanupFailed, generation) = ioLock.withLock {
            let (active, generation) = lock.withLock { (self.active, listenerGeneration) }
            guard active else { return (false, false, generation) }
            let wasEnabled = lock.withLock { primaryMuteOverride.isActive }
            if enabled == wasEnabled { return (true, false, generation) }
            let applied = updatePrimaryMuteOverride(enabled)
            let cleanupFailed = !applied && enabled && !updatePrimaryMuteOverride(false)
            return (applied, cleanupFailed, generation)
        }
        if applied { syncFromPrimary(initialSync: false, generation: generation) }
        if cleanupFailed { onLocalOnlyMuteLost?() }
        return applied
    }

    /// Called with ioLock held. The original mute is retained if the write or its readback fails.
    private func updatePrimaryMuteOverride(_ enabled: Bool) -> Bool {
        var change = lock.withLock { primaryMuteOverride }
        let originalMute = change.previousMute
        let applied = enabled
            ? change.silence(read: readPrimaryMainMute, write: writeConfirmedPrimaryMainMute)
            : change.restore(read: readPrimaryMainMute, write: writeConfirmedPrimaryMainMute)
        lock.withLock {
            primaryMuteOverride = change
            if applied {
                let muted = enabled || originalMute == true
                primaryMutedIndependently = muted
                lastMirroredMuteToLocal = false
                lastPrimaryHardwareMute = muted
                primaryEcho.recordMuteWrite(muted, now: ProcessInfo.processInfo.systemUptime)
                primaryMutedAtomic.store(muted, ordering: .releasing)
            }
        }
        return applied
    }

    private func canWritePrimaryMuteOverride() -> Bool {
        isPrimaryRouteCurrent()
            && HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice) == primaryDeviceID
            && boundPrimaryUID != nil
            && HALProber.getString(primaryDeviceID, selector: kAudioDevicePropertyDeviceUID).0 == boundPrimaryUID
    }

    private func readPrimaryMainMute() -> Bool? {
        guard canWritePrimaryMuteOverride() else { return nil }
        return HALProber.getUInt32(primaryDeviceID, selector: kAudioDevicePropertyMute,
                                   scope: kAudioDevicePropertyScopeOutput).0.map { $0 != 0 }
    }

    private func writeConfirmedPrimaryMainMute(_ muted: Bool) -> Bool {
        guard canWritePrimaryMuteOverride(), Self.writeMainMute(primaryDeviceID, muted: muted) else { return false }
        return readPrimaryMainMute() == muted
    }

    /// Resets balance offset to 0 and aligns Mac hardware volume equal to HomePod volume.
    /// A group command changes only this follower's local endpoint. Preserve the
    /// offset across clipping and silence. Never synthesize a missing volume reading.
    func applyGroupChange(_ change: GroupVolumeChange) {
        ioLock.lock()
        guard isPrimaryRouteCurrent(), lock.withLock({ active && !primaryMuteOverride.isActive }) else {
            ioLock.unlock()
            return
        }
        let snapshot = currentSnapshot()
        if case .rebase(let primary) = change {
            if snapshot.localAvailable && primary.isFinite {
                lock.withLock { balanceOffset = VolumeSyncMath.balanceOffset(primary: primary, local: snapshot.localVolume) }
            }
            ioLock.unlock()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let target = change.targets(offset: snapshot.balanceOffset)
        if case .match = change, snapshot.localAvailable {
            lock.withLock { balanceOffset = 0 }
        }
        if let value = target.volume, snapshot.localAvailable {
            lock.withLock { localEcho.recordVolumeWrite(value, now: now) }
            writeLocalVolume(value)
        }
        if let muted = target.mute {
            lock.withLock { localEcho.recordMuteWrite(muted, now: now) }
            writeLocalMute(muted)
        }
        ioLock.unlock()
        onDetailedVolumeChanged?(currentSnapshot())
    }

    public func alignEqualToPrimary() {
        ioLock.lock()
        lock.lock()
        guard active, !primaryMuteOverride.isActive else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let target = hasPrimaryVolume.load(ordering: .acquiring)
            ? currentPrimaryVolume
            : currentLocalVolume
        let now = ProcessInfo.processInfo.systemUptime
        balanceOffset = 0.0
        localEcho.recordVolumeWrite(target, now: now)
        let detailCb = onDetailedVolumeChanged
        lock.unlock()

        writeLocalVolume(target)

        ioLock.unlock()

        detailCb?(currentSnapshot())
    }

    // MARK: - CoreAudio Listener Handling

    private func registerVolumeAndMuteListenersLocked(
        deviceID: AudioDeviceID,
        handler: @escaping @Sendable () -> Void
    ) {
        guard deviceID != kAudioObjectUnknown else { return }

        // Prefer VirtualMainVolume ('vmvc') + VolumeScalar (main / ch1 / ch2)
        let volSelectors: [(AudioObjectPropertySelector, AudioObjectPropertyElement)] = [
            (kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyElementMain),
            (kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyElementMain),
            (kAudioDevicePropertyVolumeScalar, 1),
            (kAudioDevicePropertyVolumeScalar, 2),
        ]
        for (sel, elem) in volSelectors {
            var addr = HALProber.address(sel, scope: kAudioObjectPropertyScopeOutput, element: elem)
            if AudioObjectHasProperty(deviceID, &addr) {
                let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
                let registration = listenerRegistry.register(owner: listenerOwner, objectID: deviceID,
                                                             address: addr, queue: queue, block: block)
                if let token = registration.token { registeredListeners.append(token) }
                else { listenerFailure = registration.status }
            }
        }

        for elem in [kAudioObjectPropertyElementMain, 1, 2] as [AudioObjectPropertyElement] {
            var muteAddr = HALProber.address(
                kAudioDevicePropertyMute,
                scope: kAudioObjectPropertyScopeOutput,
                element: elem
            )
            if AudioObjectHasProperty(deviceID, &muteAddr) {
                let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
                let registration = listenerRegistry.register(owner: listenerOwner, objectID: deviceID,
                                                             address: muteAddr, queue: queue, block: block)
                if let token = registration.token {
                    registeredListeners.append(token)
                    if elem == kAudioObjectPropertyElementMain { break }
                } else { listenerFailure = registration.status }
            }
        }
    }

    private func handleLocalHardwareChange(generation: UInt64?) {
        ioLock.lock()
        lock.lock()
        guard active, generation == nil || generation == listenerGeneration else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let echoGuard = localEcho
        let detailCb = onDetailedVolumeChanged
        lock.unlock()

        guard let savedLocalUID,
              HALProber.getString(localDeviceID, selector: kAudioDevicePropertyDeviceUID).0 == savedLocalUID else {
            hasLocalVolume.store(false, ordering: .releasing)
            ioLock.unlock()
            return
        }
        let readVol = Self.readVolumeStatic(localDeviceID)
        let readMuted = Self.readMuteStatic(localDeviceID)
        hasLocalVolume.store(readVol != nil, ordering: .releasing)

        if let v = readVol {
            localVolumeBits.store(v.bitPattern, ordering: .releasing)
            hasLocalVolume.store(true, ordering: .releasing)
            if !echoGuard.matchesVolumeEcho(v, now: now) && hasPrimaryVolume.load(ordering: .acquiring) {
                lock.lock()
                balanceOffset = VolumeSyncMath.balanceOffset(primary: currentPrimaryVolume, local: v)
                lock.unlock()
            }
        }
        if let m = readMuted {
            let wasMuted = localMutedAtomic.exchange(m, ordering: .acquiringAndReleasing)
            if m { localMuteFallback.store(false, ordering: .releasing) }
            if wasMuted && !m && !echoGuard.matchesMuteEcho(false, now: now) {
                lock.withLock { lastMirroredMuteToLocal = false }
            }
        }
        ioLock.unlock()
        detailCb?(currentSnapshot())
    }

    private func syncFromPrimary(initialSync: Bool, generation: UInt64? = nil) {
        ioLock.lock()
        lock.lock()
        guard active, generation == nil || generation == listenerGeneration else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let mirror = mirrorHardwareVolumeToLocal
        let off = balanceOffset
        let echoGuard = primaryEcho
        let independentMute = primaryMutedIndependently
        let localOnly = primaryMuteOverride.isActive
        let previousVolume = lastPrimaryHardwareVolume
        let previousMute = lastPrimaryHardwareMute
        let now = ProcessInfo.processInfo.systemUptime
        let legacyCb = onVolumeStateChanged
        let detailCb = onDetailedVolumeChanged
        lock.unlock()

        guard let boundPrimaryUID,
              HALProber.getString(primaryDeviceID, selector: kAudioDevicePropertyDeviceUID).0 == boundPrimaryUID else {
            hasPrimaryVolume.store(false, ordering: .releasing)
            ioLock.unlock()
            return
        }
        let readVol = Self.readVolumeStatic(primaryDeviceID)
        let readMuted = localOnly ? readPrimaryMainMute() : Self.readMuteStatic(primaryDeviceID)
        hasPrimaryVolume.store(readVol != nil, ordering: .releasing)
        let decision = VolumeMirrorDecision(
            previousVolume: previousVolume, previousMute: previousMute, volume: readVol, mute: readMuted,
            initial: initialSync,
            volumeEcho: readVol.map { echoGuard.matchesVolumeEcho($0, now: now) } ?? false,
            muteEcho: readMuted.map { echoGuard.matchesMuteEcho($0, now: now) } ?? false,
            independentlyMuted: independentMute
        )
        lock.lock()
        if let readVol { lastPrimaryHardwareVolume = readVol }
        if let readMuted { lastPrimaryHardwareMute = readMuted }
        lock.unlock()

        if localOnly {
            let stillSelected = canWritePrimaryMuteOverride()
            let muted = stillSelected && (readMuted == true || writeConfirmedPrimaryMainMute(true))
            primaryMutedAtomic.store(muted, ordering: .releasing)
            if muted, let vol = readVol {
                primaryVolumeBits.store(vol.bitPattern, ordering: .releasing)
                if previousVolume != nil && decision.volume {
                    let localTarget = VolumeSyncMath.mirroredLocalVolume(fromPrimary: vol, balanceOffset: off)
                    lock.withLock { localEcho.recordVolumeWrite(localTarget, now: now) }
                    writeLocalVolume(localTarget)
                }
            }
            ioLock.unlock()
            let snap = currentSnapshot()
            legacyCb?(snap.primaryVolume, false)
            detailCb?(snap)
            if stillSelected && !muted { onLocalOnlyMuteLost?() }
            return
        }

        // CRITICAL SAFETY GUARD: if primary device disconnected or transiently failed to report volume,
        // NEVER default to 1.0 (full blast)! Retain previous known volume and avoid overwriting local volume.
        guard let vol = readVol else {
            if let muted = readMuted {
                primaryMutedAtomic.store(muted, ordering: .releasing)
                if mirror && decision.mute {
                    lock.lock()
                    localEcho.recordMuteWrite(muted, now: now)
                    primaryMutedIndependently = false
                    lastMirroredMuteToLocal = muted
                    lock.unlock()
                    writeLocalMute(muted)

                }
                ioLock.unlock()
                if mirror && decision.mute && !initialSync {
                    onExternalVolumeChange?(.external(volume: nil, mute: muted))
                }
                let snap = currentSnapshot()
                legacyCb?(snap.primaryVolume, snap.shouldMirrorMuteToLocal)
                detailCb?(snap)
                return
            }
            ioLock.unlock()
            return
        }

        let muted = readMuted ?? previousMute ?? false
        let effectiveMuted = muted || vol <= 0.0001

        primaryVolumeBits.store(vol.bitPattern, ordering: .releasing)
        hasPrimaryVolume.store(true, ordering: .releasing)

        primaryMutedAtomic.store(effectiveMuted, ordering: .releasing)

        // Mirror external changes (e.g. macOS keyboard volume/mute keys, HomePod touch, Control Center)
        // while NEVER fighting AirSync's own independent HomePod slider or independent HomePod mute!
        let shouldMirrorVol = mirror && decision.volume
        let shouldMirrorMute = mirror && decision.mute

        if shouldMirrorVol || shouldMirrorMute {
            let localTarget = VolumeSyncMath.mirroredLocalVolume(fromPrimary: vol, balanceOffset: off)
            lock.lock()
            if shouldMirrorVol {
                localEcho.recordVolumeWrite(localTarget, now: now)
            }
            if shouldMirrorMute {
                localEcho.recordMuteWrite(effectiveMuted, now: now)
                if !initialSync {
                    primaryMutedIndependently = false
                }
                lastMirroredMuteToLocal = effectiveMuted
            }
            lock.unlock()

            if shouldMirrorMute && !effectiveMuted {
                writeLocalMute(false)

            }
            if shouldMirrorVol {
                writeLocalVolume(localTarget)

            }
            if shouldMirrorMute && effectiveMuted {
                writeLocalMute(true)

            }
        }
        ioLock.unlock()
        if !initialSync && (shouldMirrorVol || shouldMirrorMute) {
            onExternalVolumeChange?(.external(volume: shouldMirrorVol ? vol : nil,
                                             mute: shouldMirrorMute ? effectiveMuted : nil))
        } else if !initialSync && !mirror && decision.volume {
            onExternalVolumeChange?(.rebase(primary: vol))
        }

        let snap = currentSnapshot()
        legacyCb?(snap.primaryVolume, snap.shouldMirrorMuteToLocal)
        detailCb?(snap)
    }

    // Call only under ioLock. A failed HAL write must never be published as a successful state change.
    private func writePrimaryVolume(_ value: Float32) {
        guard let boundPrimaryUID,
              HALProber.getString(primaryDeviceID, selector: kAudioDevicePropertyDeviceUID).0 == boundPrimaryUID else {
            hasPrimaryVolume.store(false, ordering: .releasing)
            return
        }
        let succeeded = Self.writeVolumeStatic(primaryDeviceID, value: value)
        let actual = succeeded ? value : Self.readVolumeStatic(primaryDeviceID)
        hasPrimaryVolume.store(actual != nil, ordering: .releasing)
        if let actual { primaryVolumeBits.store(actual.bitPattern, ordering: .releasing) }
    }

    private func writeLocalVolume(_ value: Float32) {
        guard let savedLocalUID,
              HALProber.getString(localDeviceID, selector: kAudioDevicePropertyDeviceUID).0 == savedLocalUID else {
            hasLocalVolume.store(false, ordering: .releasing)
            return
        }
        let succeeded = Self.writeVolumeStatic(localDeviceID, value: value)
        let actual = succeeded ? value : Self.readVolumeStatic(localDeviceID)
        hasLocalVolume.store(actual != nil, ordering: .releasing)
        if let actual { localVolumeBits.store(actual.bitPattern, ordering: .releasing) }
    }

    private func writePrimaryMute(_ muted: Bool) {
        guard let boundPrimaryUID,
              HALProber.getString(primaryDeviceID, selector: kAudioDevicePropertyDeviceUID).0 == boundPrimaryUID else {
            hasPrimaryVolume.store(false, ordering: .releasing)
            return
        }
        let succeeded = Self.writeMuteStatic(primaryDeviceID, muted: muted)
        if let actual = succeeded ? muted : Self.readMuteStatic(primaryDeviceID) {
            primaryMutedAtomic.store(actual, ordering: .releasing)
        }
    }

    private func writeLocalMute(_ muted: Bool) {
        guard let savedLocalUID,
              HALProber.getString(localDeviceID, selector: kAudioDevicePropertyDeviceUID).0 == savedLocalUID else {
            hasLocalVolume.store(false, ordering: .releasing)
            return
        }
        let succeeded = Self.writeMuteStatic(localDeviceID, muted: muted)
        let actual = succeeded ? muted : Self.readMuteStatic(localDeviceID)
        localMuteFallback.store(muted && actual != true, ordering: .releasing)
        if let actual { localMutedAtomic.store(actual, ordering: .releasing) }
    }

    // MARK: - Static CoreAudio Volume / Mute Accessors

    private static func readVolumeStatic(_ deviceID: AudioDeviceID) -> Float32? {
        // VirtualMainVolume ('vmvc') matches macOS Control Center / keyboard volume curve and works on multi-channel DACs.
        if let v = HALProber.getFloat32(
            deviceID,
            selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            scope: kAudioObjectPropertyScopeOutput,
            element: kAudioObjectPropertyElementMain
        ).0 {
            return VolumeSyncMath.clampUnit(v)
        }
        for elem in [kAudioObjectPropertyElementMain, 1, 2] as [AudioObjectPropertyElement] {
            if let v = HALProber.getFloat32(
                deviceID,
                selector: kAudioDevicePropertyVolumeScalar,
                scope: kAudioObjectPropertyScopeOutput,
                element: elem
            ).0 {
                return VolumeSyncMath.clampUnit(v)
            }
        }
        return nil
    }

    private static func readMuteStatic(_ deviceID: AudioDeviceID) -> Bool? {
        for elem in [kAudioObjectPropertyElementMain, 1, 2] as [AudioObjectPropertyElement] {
            if let m = HALProber.getUInt32(
                deviceID,
                selector: kAudioDevicePropertyMute,
                scope: kAudioObjectPropertyScopeOutput,
                element: elem
            ).0 {
                return m != 0
            }
        }
        return nil
    }

    @discardableResult
    private static func writeVolumeStatic(_ deviceID: AudioDeviceID, value: Float32) -> Bool {
        var v = VolumeSyncMath.clampUnit(value)

        // 1. Try VirtualMainVolume ('vmvc') first (works uniformly on AirPlay, BuiltInSpeaker, and stereo-pair DACs)
        var vmvcAddr = HALProber.address(
            kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            scope: kAudioObjectPropertyScopeOutput,
            element: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        if AudioObjectHasProperty(deviceID, &vmvcAddr),
           AudioObjectIsPropertySettable(deviceID, &vmvcAddr, &settable) == noErr,
           settable.boolValue {
            if AudioObjectSetPropertyData(deviceID, &vmvcAddr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v) == noErr {
                return true
            }
        }

        // 2. Main element VolumeScalar
        var mainAddr = HALProber.address(
            kAudioDevicePropertyVolumeScalar,
            scope: kAudioObjectPropertyScopeOutput,
            element: kAudioObjectPropertyElementMain
        )
        settable = false
        if AudioObjectHasProperty(deviceID, &mainAddr),
           AudioObjectIsPropertySettable(deviceID, &mainAddr, &settable) == noErr,
           settable.boolValue {
            if AudioObjectSetPropertyData(deviceID, &mainAddr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v) == noErr {
                return true
            }
        }

        // 3. Fallback for devices exposing per-channel volume scalars (elements 1 & 2)
        var wroteAny = false
        for ch: AudioObjectPropertyElement in [1, 2] {
            var chAddr = HALProber.address(
                kAudioDevicePropertyVolumeScalar,
                scope: kAudioObjectPropertyScopeOutput,
                element: ch
            )
            var chSettable: DarwinBoolean = false
            if AudioObjectHasProperty(deviceID, &chAddr),
               AudioObjectIsPropertySettable(deviceID, &chAddr, &chSettable) == noErr,
               chSettable.boolValue {
                if AudioObjectSetPropertyData(deviceID, &chAddr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v) == noErr {
                    wroteAny = true
                }
            }
        }
        return wroteAny
    }

    private static func writeMainMute(_ deviceID: AudioDeviceID, muted: Bool) -> Bool {
        var m: UInt32 = muted ? 1 : 0
        var mainAddr = HALProber.address(
            kAudioDevicePropertyMute,
            scope: kAudioObjectPropertyScopeOutput,
            element: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        return AudioObjectHasProperty(deviceID, &mainAddr)
            && AudioObjectIsPropertySettable(deviceID, &mainAddr, &settable) == noErr
            && settable.boolValue
            && AudioObjectSetPropertyData(deviceID, &mainAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &m) == noErr
    }

    @discardableResult
    private static func writeMuteStatic(_ deviceID: AudioDeviceID, muted: Bool) -> Bool {
        if writeMainMute(deviceID, muted: muted) { return true }
        var m: UInt32 = muted ? 1 : 0
        var wroteAny = false
        for ch: AudioObjectPropertyElement in [1, 2] {
            var chAddr = HALProber.address(
                kAudioDevicePropertyMute,
                scope: kAudioObjectPropertyScopeOutput,
                element: ch
            )
            var chSettable: DarwinBoolean = false
            if AudioObjectHasProperty(deviceID, &chAddr),
               AudioObjectIsPropertySettable(deviceID, &chAddr, &chSettable) == noErr,
               chSettable.boolValue {
                if AudioObjectSetPropertyData(deviceID, &chAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &m) == noErr {
                    wroteAny = true
                }
            }
        }
        return wroteAny
    }
}

/// Always-on idle system volume controller for the MenuBar UI so users can monitor & adjust
/// HomePod, Mac, and Synced Master hardware volumes even when dual-output sync is stopped.
/// When `DualOutputEngine` is running, the UI delegates active writes to `DualOutputEngine`
/// and pauses idle hardware mirroring so there is always a single write authority.
public final class SystemVolumeController: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.airsync.system-volume-controller", qos: .utility)
    private let lock = NSLock()
    private let ioLock = NSLock()

    private var primaryDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var localDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var syncEnabled: Bool = true
    private var balanceOffset: Float32 = 0.0
    private var isEngineActive: Bool = false

    private var primaryAvailable: Bool = false
    private var primaryVolume: Float32 = 0.0
    private var primaryMuted: Bool = false
    private var localAvailable: Bool = false
    private var localVolume: Float32 = 0.0
    private var localMuted: Bool = false

    private var primaryEcho = EchoGuardState()
    private var localEcho = EchoGuardState()
    private var listenerGeneration: UInt64 = 0
    private var primaryUID: String?
    private var localUID: String?
    private var lastPrimaryHardwareVolume: Float32?
    private var lastPrimaryHardwareMute: Bool?
    private var lastLocalHardwareVolume: Float32?
    private var primaryMutedIndependently = false
    private let listenerOwner = UUID()
    private let listenerRegistry = HALPropertyListenerRegistry.shared
    private var listeners: [UUID] = []
    private var listenerFailure: OSStatus?

    public var onSnapshotChanged: (@Sendable (VolumeSnapshot) -> Void)?

    public init(syncEnabled: Bool = true, balanceOffset: Float32 = 0.0) {
        self.syncEnabled = syncEnabled
        self.balanceOffset = VolumeSyncMath.clampOffset(balanceOffset)
    }

    deinit {
        stop()
    }

    public var lastListenerError: OSStatus? {
        lock.lock()
        defer { lock.unlock() }
        return listenerFailure
    }

    @discardableResult
    public func configure(
        primaryDeviceID: AudioDeviceID?,
        localDeviceID: AudioDeviceID?,
        syncEnabled: Bool,
        balanceOffset: Float32? = nil,
        isEngineActive: Bool
    ) -> Bool {
        ioLock.lock()
        lock.lock()
        let newPrimary = primaryDeviceID ?? kAudioObjectUnknown
        let newLocal = localDeviceID ?? kAudioObjectUnknown
        let newPrimaryUID = newPrimary == kAudioObjectUnknown ? nil
            : HALProber.getString(newPrimary, selector: kAudioDevicePropertyDeviceUID).0
        let newLocalUID = newLocal == kAudioObjectUnknown ? nil
            : HALProber.getString(newLocal, selector: kAudioDevicePropertyDeviceUID).0
        let devicesChanged = newPrimary != self.primaryDeviceID || newLocal != self.localDeviceID
            || newPrimaryUID != primaryUID || newLocalUID != localUID
        let listenersChanged = devicesChanged || isEngineActive != self.isEngineActive || listenerFailure != nil
        primaryUID = newPrimaryUID
        localUID = newLocalUID
        if listenersChanged { listenerGeneration &+= 1 }
        if devicesChanged {
            primaryEcho = EchoGuardState()
            localEcho = EchoGuardState()
            lastPrimaryHardwareVolume = nil
            lastPrimaryHardwareMute = nil
            lastLocalHardwareVolume = nil
            primaryMutedIndependently = false
        }
        self.primaryDeviceID = newPrimary
        self.localDeviceID = newLocal
        self.syncEnabled = syncEnabled
        if let off = balanceOffset {
            self.balanceOffset = VolumeSyncMath.clampOffset(off)
        }
        self.isEngineActive = isEngineActive
        let oldListeners = listenersChanged ? listeners : []
        lock.unlock()

        if listenersChanged {
            let removed = listenerRegistry.remove(oldListeners)
            lock.lock()
            listeners = oldListeners.filter { listenerRegistry.contains($0) }
            listenerFailure = removed ? nil : (listenerRegistry.removalError(for: oldListeners) ?? kAudioHardwareUnspecifiedError)
            if removed && !isEngineActive && newPrimary != kAudioObjectUnknown {
                registerListenersLocked(deviceID: newPrimary, isPrimary: true)
            }
            if removed && !isEngineActive && newLocal != kAudioObjectUnknown && newLocal != newPrimary {
                registerListenersLocked(deviceID: newLocal, isPrimary: false)
            }
            let failedTokens = listenerFailure == nil ? [] : listeners
            if listenerFailure != nil { listenerGeneration &+= 1 }
            lock.unlock()
            // A partially installed observation set must never continue mirroring.
            if !failedTokens.isEmpty { _ = listenerRegistry.remove(failedTokens) }
        }

        let snap = readAndStoreLockedSnapshot()
        lock.lock()
        let configured = listenerFailure == nil
        lock.unlock()
        ioLock.unlock()
        onSnapshotChanged?(snap)
        return configured
    }

    @discardableResult
    public func stop() -> Bool {
        ioLock.lock()
        lock.lock()
        listenerGeneration &+= 1
        let old = listeners
        primaryAvailable = false
        localAvailable = false
        primaryVolume = 0
        localVolume = 0
        primaryMuted = false
        localMuted = false
        primaryUID = nil
        localUID = nil
        lastPrimaryHardwareVolume = nil
        lastPrimaryHardwareMute = nil
        lastLocalHardwareVolume = nil
        primaryEcho = EchoGuardState()
        localEcho = EchoGuardState()
        primaryDeviceID = kAudioObjectUnknown
        localDeviceID = kAudioObjectUnknown
        lock.unlock()
        let removed = listenerRegistry.remove(old)
        lock.lock()
        listeners = old.filter { listenerRegistry.contains($0) }
        listenerFailure = removed ? nil : (listenerRegistry.removalError(for: old) ?? kAudioHardwareUnspecifiedError)
        lock.unlock()
        ioLock.unlock()
        return removed
    }

    public func currentSnapshot() -> VolumeSnapshot {
        lock.lock()
        let snap = makeSnapshotLocked()
        lock.unlock()
        return snap
    }

    public func setSyncEnabled(_ enabled: Bool) {
        ioLock.lock()
        lock.lock()
        syncEnabled = enabled
        if enabled && primaryAvailable && localAvailable {
            balanceOffset = VolumeSyncMath.balanceOffset(primary: primaryVolume, local: localVolume)
        }
        let snap = makeSnapshotLocked()
        lock.unlock()
        ioLock.unlock()
        onSnapshotChanged?(snap)
    }

    public func setMasterVolume(_ master: Float32) {
        ioLock.lock()
        lock.lock()
        guard !isEngineActive, listenerFailure == nil else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        var writeFailed = false
        let pID = primaryDeviceID
        let lID = localDeviceID
        let hasP = (pID != kAudioObjectUnknown)
        let hasL = (lID != kAudioObjectUnknown)
        let off = balanceOffset
        let now = ProcessInfo.processInfo.systemUptime
        let clamped = VolumeSyncMath.clampUnit(master)
        let unmute = clamped > 0.001

        let pTarget: Float32
        let lTarget: Float32
        if hasP && hasL {
            (pTarget, lTarget) = VolumeSyncMath.splitMasterVolume(clamped, balanceOffset: off)
        } else {
            pTarget = clamped
            lTarget = clamped
        }
        if hasP {
            primaryEcho.recordVolumeWrite(pTarget, now: now)
            if unmute { primaryEcho.recordMuteWrite(false, now: now) }
        }
        if hasL {
            localEcho.recordVolumeWrite(lTarget, now: now)
            if unmute { localEcho.recordMuteWrite(false, now: now) }
        }
        lock.unlock()

        if hasP {
            if unmute { writeFailed = !writeBoundHardwareMute(pID, muted: false) || writeFailed }
            writeFailed = !writeBoundHardwareVolume(pID, volume: pTarget) || writeFailed
        }
        if hasL {
            if unmute { writeFailed = !writeBoundHardwareMute(lID, muted: false) || writeFailed }
            writeFailed = !writeBoundHardwareVolume(lID, volume: lTarget) || writeFailed
        }

        lock.lock()
        if hasP {
            primaryAvailable = true
            primaryVolume = pTarget
            if unmute { primaryMuted = false }
        }
        if hasL {
            localAvailable = true
            localVolume = lTarget
            if unmute { localMuted = false }
        }
        let acceptedSnapshot = makeSnapshotLocked()
        lock.unlock()
        let snap = writeFailed ? readAndStoreLockedSnapshot() : acceptedSnapshot
        ioLock.unlock()
        onSnapshotChanged?(snap)
    }

    public func setMasterMute(_ muted: Bool) {
        ioLock.lock()
        lock.lock()
        guard !isEngineActive, listenerFailure == nil else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        var writeFailed = false
        let pID = primaryDeviceID
        let lID = localDeviceID
        let now = ProcessInfo.processInfo.systemUptime
        primaryMutedIndependently = false
        if pID != kAudioObjectUnknown { primaryEcho.recordMuteWrite(muted, now: now) }
        if lID != kAudioObjectUnknown { localEcho.recordMuteWrite(muted, now: now) }
        lock.unlock()

        if pID != kAudioObjectUnknown { writeFailed = !writeBoundHardwareMute(pID, muted: muted) || writeFailed }
        if lID != kAudioObjectUnknown { writeFailed = !writeBoundHardwareMute(lID, muted: muted) || writeFailed }

        lock.lock()
        if pID != kAudioObjectUnknown { primaryMuted = muted }
        if lID != kAudioObjectUnknown { localMuted = muted }
        let acceptedSnapshot = makeSnapshotLocked()
        lock.unlock()
        let snap = writeFailed ? readAndStoreLockedSnapshot() : acceptedSnapshot
        ioLock.unlock()
        onSnapshotChanged?(snap)
    }

    public func setPrimaryVolume(_ value: Float32) {
        let clamped = VolumeSyncMath.clampUnit(value)
        ioLock.lock()
        lock.lock()
        guard !isEngineActive, listenerFailure == nil else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        var writeFailed = false
        let pID = primaryDeviceID
        guard pID != kAudioObjectUnknown else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let unmute = clamped > 0.001 && primaryMuted
        primaryEcho.recordVolumeWrite(clamped, now: now)
        if unmute { primaryEcho.recordMuteWrite(false, now: now) }
        lock.unlock()

        if unmute { writeFailed = !writeBoundHardwareMute(pID, muted: false) || writeFailed }
        writeFailed = !writeBoundHardwareVolume(pID, volume: clamped) || writeFailed

        lock.lock()
        primaryAvailable = true
        primaryVolume = clamped
        if unmute { primaryMuted = false }
        if localAvailable {
            balanceOffset = VolumeSyncMath.balanceOffset(primary: clamped, local: localVolume)
        }
        let acceptedSnapshot = makeSnapshotLocked()
        lock.unlock()
        let snap = writeFailed ? readAndStoreLockedSnapshot() : acceptedSnapshot
        ioLock.unlock()
        onSnapshotChanged?(snap)
    }

    public func setPrimaryMute(_ muted: Bool) {
        ioLock.lock()
        lock.lock()
        guard !isEngineActive, listenerFailure == nil else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        var writeFailed = false
        let pID = primaryDeviceID
        guard pID != kAudioObjectUnknown else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        primaryEcho.recordMuteWrite(muted, now: ProcessInfo.processInfo.systemUptime)
        primaryMutedIndependently = muted
        lock.unlock()

        writeFailed = !writeBoundHardwareMute(pID, muted: muted) || writeFailed

        lock.lock()
        primaryMuted = muted
        let acceptedSnapshot = makeSnapshotLocked()
        lock.unlock()
        let snap = writeFailed ? readAndStoreLockedSnapshot() : acceptedSnapshot
        ioLock.unlock()
        onSnapshotChanged?(snap)
    }

    public func setLocalVolume(_ value: Float32) {
        let clamped = VolumeSyncMath.clampUnit(value)
        ioLock.lock()
        lock.lock()
        guard !isEngineActive, listenerFailure == nil else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        var writeFailed = false
        let lID = localDeviceID
        guard lID != kAudioObjectUnknown else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let unmute = clamped > 0.001 && localMuted
        localEcho.recordVolumeWrite(clamped, now: now)
        if unmute { localEcho.recordMuteWrite(false, now: now) }
        lock.unlock()

        if unmute { writeFailed = !writeBoundHardwareMute(lID, muted: false) || writeFailed }
        writeFailed = !writeBoundHardwareVolume(lID, volume: clamped) || writeFailed

        lock.lock()
        localAvailable = true
        localVolume = clamped
        if unmute { localMuted = false }
        if primaryAvailable {
            balanceOffset = VolumeSyncMath.balanceOffset(primary: primaryVolume, local: clamped)
        }
        let acceptedSnapshot = makeSnapshotLocked()
        lock.unlock()
        let snap = writeFailed ? readAndStoreLockedSnapshot() : acceptedSnapshot
        ioLock.unlock()
        onSnapshotChanged?(snap)
    }

    public func setLocalMute(_ muted: Bool) {
        ioLock.lock()
        lock.lock()
        guard !isEngineActive, listenerFailure == nil else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        var writeFailed = false
        let lID = localDeviceID
        guard lID != kAudioObjectUnknown else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        localEcho.recordMuteWrite(muted, now: ProcessInfo.processInfo.systemUptime)
        lock.unlock()

        writeFailed = !writeBoundHardwareMute(lID, muted: muted) || writeFailed

        lock.lock()
        localMuted = muted
        let acceptedSnapshot = makeSnapshotLocked()
        lock.unlock()
        let snap = writeFailed ? readAndStoreLockedSnapshot() : acceptedSnapshot
        ioLock.unlock()
        onSnapshotChanged?(snap)
    }

    public func alignEqual() {
        ioLock.lock()
        lock.lock()
        guard !isEngineActive, listenerFailure == nil else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        var writeFailed = false
        let pID = primaryDeviceID
        let lID = localDeviceID
        guard pID != kAudioObjectUnknown, lID != kAudioObjectUnknown else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let target = primaryAvailable ? primaryVolume : localVolume
        balanceOffset = 0.0
        localEcho.recordVolumeWrite(target, now: ProcessInfo.processInfo.systemUptime)
        lock.unlock()

        writeFailed = !writeBoundHardwareVolume(lID, volume: target) || writeFailed

        lock.lock()
        localAvailable = true
        localVolume = target
        let acceptedSnapshot = makeSnapshotLocked()
        lock.unlock()
        let snap = writeFailed ? readAndStoreLockedSnapshot() : acceptedSnapshot
        ioLock.unlock()
        onSnapshotChanged?(snap)
    }

    // MARK: - Private Helpers

    // ioLock is held by every caller. Verify the bound UID immediately before a write because
    // CoreAudio may reuse an AudioObjectID after unplug/reconnect before the next UI refresh.
    private func matchesBoundDevice(_ deviceID: AudioDeviceID) -> Bool {
        let expected = deviceID == primaryDeviceID ? primaryUID : localUID
        guard deviceID != kAudioObjectUnknown, let expected else { return false }
        return HALProber.getString(deviceID, selector: kAudioDevicePropertyDeviceUID).0 == expected
    }

    private func writeBoundHardwareVolume(_ deviceID: AudioDeviceID, volume: Float32) -> Bool {
        guard matchesBoundDevice(deviceID) else { return false }
        return VolumeFollower.writeHardwareVolume(deviceID, volume: volume)
    }

    private func writeBoundHardwareMute(_ deviceID: AudioDeviceID, muted: Bool) -> Bool {
        guard matchesBoundDevice(deviceID) else { return false }
        return VolumeFollower.writeHardwareMute(deviceID, muted: muted)
    }

    private func registerListenersLocked(deviceID: AudioDeviceID, isPrimary: Bool) {
        let generation = listenerGeneration
        let volSelectors: [(AudioObjectPropertySelector, AudioObjectPropertyElement)] = [
            (kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyElementMain),
            (kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyElementMain),
            (kAudioDevicePropertyVolumeScalar, 1),
            (kAudioDevicePropertyVolumeScalar, 2),
        ]
        for (sel, elem) in volSelectors {
            var addr = HALProber.address(sel, scope: kAudioObjectPropertyScopeOutput, element: elem)
            if AudioObjectHasProperty(deviceID, &addr) {
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    self?.handleHardwareEvent(isPrimary: isPrimary, generation: generation)
                }
                let registration = listenerRegistry.register(owner: listenerOwner, objectID: deviceID,
                                                             address: addr, queue: queue, block: block)
                if let token = registration.token { listeners.append(token) }
                else { listenerFailure = registration.status }
            }
        }

        for elem in [kAudioObjectPropertyElementMain, 1, 2] as [AudioObjectPropertyElement] {
            var muteAddr = HALProber.address(kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput, element: elem)
            if AudioObjectHasProperty(deviceID, &muteAddr) {
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    self?.handleHardwareEvent(isPrimary: isPrimary, generation: generation)
                }
                let registration = listenerRegistry.register(owner: listenerOwner, objectID: deviceID,
                                                             address: muteAddr, queue: queue, block: block)
                if let token = registration.token {
                    listeners.append(token)
                    if elem == kAudioObjectPropertyElementMain { break }
                } else { listenerFailure = registration.status }
            }
        }
    }

    private func handleHardwareEvent(isPrimary: Bool, generation: UInt64) {
        ioLock.lock()
        lock.lock()
        guard generation == listenerGeneration, listenerFailure == nil else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let engineActive = isEngineActive
        let sync = syncEnabled
        let pID = primaryDeviceID
        let lID = localDeviceID
        let off = balanceOffset
        let pEcho = primaryEcho
        let lEcho = localEcho
        let previousVolume = lastPrimaryHardwareVolume
        let previousMute = lastPrimaryHardwareMute
        let previousLocalVolume = lastLocalHardwareVolume
        let independentMute = primaryMutedIndependently
        let now = ProcessInfo.processInfo.systemUptime
        lock.unlock()

        // While DualOutputEngine is active, VolumeFollower owns hardware mirroring; we only stay passive.
        if engineActive {
            let snap = readAndStoreLockedSnapshot()
            ioLock.unlock()
            onSnapshotChanged?(snap)
            return
        }

        if isPrimary && matchesBoundDevice(pID) {
            let hw = VolumeFollower.readHardwareState(pID)
            let isDefaultHP = (HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice) == pID)
            if let v = hw.volume {
                let muted = (hw.muted ?? false) || v <= 0.0001
                let decision = VolumeMirrorDecision(
                    previousVolume: previousVolume, previousMute: previousMute,
                    volume: v, mute: hw.muted, initial: false,
                    volumeEcho: pEcho.matchesVolumeEcho(v, now: now),
                    muteEcho: hw.muted.map { pEcho.matchesMuteEcho($0, now: now) } ?? false,
                    independentlyMuted: independentMute
                )
                // When idle and HomePod is Default Output with Sync ON, mirror external keyboard volume keys to Mac too.
                if sync && isDefaultHP && lID != kAudioObjectUnknown && (decision.volume || decision.mute) {
                    let targetLocal = VolumeSyncMath.mirroredLocalVolume(fromPrimary: v, balanceOffset: off)
                    lock.lock()
                    if decision.volume { localEcho.recordVolumeWrite(targetLocal, now: now) }
                    if decision.mute { localEcho.recordMuteWrite(muted, now: now) }
                    lock.unlock()
                    if decision.mute && !muted { _ = writeBoundHardwareMute(lID, muted: false) }
                    if decision.volume { _ = writeBoundHardwareVolume(lID, volume: targetLocal) }
                    if decision.mute && muted { _ = writeBoundHardwareMute(lID, muted: true) }
                }
            }
        }

        if !isPrimary, matchesBoundDevice(lID),
           let local = VolumeFollower.readHardwareState(lID).volume,
           previousLocalVolume.map({ abs(local - $0) > 0.0001 }) ?? true,
           !lEcho.matchesVolumeEcho(local, now: now), let primary = previousVolume {
            lock.lock()
            balanceOffset = VolumeSyncMath.balanceOffset(primary: primary, local: local)
            lock.unlock()
        }
        let snap = readAndStoreLockedSnapshot()
        ioLock.unlock()
        onSnapshotChanged?(snap)
    }

    private func readAndStoreLockedSnapshot() -> VolumeSnapshot {
        lock.lock()
        let pID = primaryDeviceID
        let lID = localDeviceID
        lock.unlock()

        let pState: (volume: Float32?, muted: Bool?) = matchesBoundDevice(pID)
            ? VolumeFollower.readHardwareState(pID)
            : (volume: nil, muted: nil)
        let lState: (volume: Float32?, muted: Bool?) = matchesBoundDevice(lID)
            ? VolumeFollower.readHardwareState(lID)
            : (volume: nil, muted: nil)

        lock.lock()
        if let value = pState.volume { lastPrimaryHardwareVolume = value }
        if let value = pState.muted { lastPrimaryHardwareMute = value }
        if let value = lState.volume { lastLocalHardwareVolume = value }
        if let pv = pState.volume {
            primaryAvailable = true
            primaryVolume = pv
            primaryMuted = (pState.muted ?? false) || pv <= 0.0001
        } else {
            primaryAvailable = false
            primaryMuted = pState.muted ?? false
        }
        if let lv = lState.volume {
            localAvailable = true
            localVolume = lv
            localMuted = (lState.muted ?? false) || lv <= 0.0001
        } else {
            localAvailable = false
            localMuted = lState.muted ?? false
        }
        let snap = makeSnapshotLocked()
        lock.unlock()
        return snap
    }

    private func makeSnapshotLocked() -> VolumeSnapshot {
        let hasPrimary = primaryAvailable && listenerFailure == nil
        let hasLocal = localAvailable && listenerFailure == nil
        return VolumeSnapshot(
            primaryAvailable: hasPrimary,
            primaryVolume: primaryVolume,
            primaryMuted: primaryMuted,
            localAvailable: hasLocal,
            localVolume: localVolume,
            localMuted: localMuted,
            masterVolume: VolumeSyncMath.masterVolume(
                primary: hasPrimary ? primaryVolume : nil,
                local: hasLocal ? localVolume : nil
            ),
            syncEnabled: syncEnabled,
            balanceOffset: balanceOffset,
            shouldMirrorMuteToLocal: syncEnabled && primaryMuted
        )
    }
}
