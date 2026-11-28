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

private struct EchoGuardState {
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

    private var mirrorHardwareVolumeToLocal: Bool
    private var balanceOffset: Float32
    private var primaryMutedIndependently: Bool = false
    private var lastMirroredMuteToLocal: Bool = false
    private var primarySilencedForLocalOnly: Bool
    private var preLocalOnlyPrimaryMuted: Bool?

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

    private var registeredListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var active = false

    /// Legacy callback kept for backwards compatibility (fired with `(primaryVolume, shouldMirrorMuteToLocal)`).
    public var onVolumeStateChanged: (@Sendable (Float32, Bool) -> Void)?
    /// Detailed bidirectional callback fired on every hardware or user-initiated volume/mute update.
    public var onDetailedVolumeChanged: (@Sendable (VolumeSnapshot) -> Void)?

    public init(
        primaryDeviceID: AudioDeviceID,
        localDeviceID: AudioDeviceID,
        mirrorHardwareVolumeToLocal: Bool = true,
        initialBalanceOffset: Float32 = 0.0,
        initialPrimarySilencedForLocalOnly: Bool = false
    ) {
        self.primaryDeviceID = primaryDeviceID
        self.localDeviceID = localDeviceID
        self.mirrorHardwareVolumeToLocal = mirrorHardwareVolumeToLocal
        self.balanceOffset = VolumeSyncMath.clampOffset(initialBalanceOffset)
        self.primarySilencedForLocalOnly = initialPrimarySilencedForLocalOnly
        if initialPrimarySilencedForLocalOnly {
            self.primaryMutedIndependently = true
        }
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
    }

    public var currentLocalVolume: Float32 {
        hasLocalVolume.load(ordering: .acquiring)
            ? Float32(bitPattern: localVolumeBits.load(ordering: .acquiring))
            : 0.0
    }

    public var isLocalMuted: Bool {
        localMutedAtomic.load(ordering: .acquiring)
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
        let localOnlySilence = primarySilencedForLocalOnly
        lock.unlock()

        let hasP = hasPrimaryVolume.load(ordering: .acquiring)
        let pVol = hasP ? Float32(bitPattern: primaryVolumeBits.load(ordering: .acquiring)) : 0.0
        let pMuted = primaryMutedAtomic.load(ordering: .acquiring)
        let hasL = hasLocalVolume.load(ordering: .acquiring)
        let lVol = hasL ? Float32(bitPattern: localVolumeBits.load(ordering: .acquiring)) : 0.0
        let lMuted = localMutedAtomic.load(ordering: .acquiring)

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

    public func start() {
        lock.lock()
        guard !active else {
            lock.unlock()
            return
        }
        active = true

        savedLocalVolume = Self.readVolumeStatic(localDeviceID)
        savedLocalMuted = Self.readMuteStatic(localDeviceID)
        hasSavedLocal = true
        if let lv = savedLocalVolume {
            localVolumeBits.store(lv.bitPattern, ordering: .releasing)
            hasLocalVolume.store(true, ordering: .releasing)
        }
        if let lm = savedLocalMuted {
            localMutedAtomic.store(lm, ordering: .releasing)
        }

        registerVolumeAndMuteListenersLocked(deviceID: primaryDeviceID) { [weak self] in
            self?.handlePrimaryHardwareChange()
        }
        if localDeviceID != primaryDeviceID {
            registerVolumeAndMuteListenersLocked(deviceID: localDeviceID) { [weak self] in
                self?.handleLocalHardwareChange()
            }
        }
        let startLocalOnly = primarySilencedForLocalOnly
        if startLocalOnly {
            preLocalOnlyPrimaryMuted = Self.readMuteStatic(primaryDeviceID) ?? false
            let now = CFAbsoluteTimeGetCurrent()
            primaryEcho.recordMuteWrite(true, now: now)
            localEcho.recordMuteWrite(false, now: now)
            primaryMutedIndependently = true
            lastMirroredMuteToLocal = false
        }
        lock.unlock()

        if startLocalOnly {
            _ = Self.writeMuteStatic(primaryDeviceID, muted: true)
            _ = Self.writeMuteStatic(localDeviceID, muted: false)
            primaryMutedAtomic.store(true, ordering: .releasing)
            localMutedAtomic.store(false, ordering: .releasing)
        }

        // Initial read & sync
        syncFromPrimary(initialSync: true)
    }

    public func stopAndRestore() {
        stop(restoreLocalHardware: true)
    }

    public func stop(restoreLocalHardware: Bool) {
        ioLock.lock()
        lock.lock()
        guard active else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        active = false
        let listeners = registeredListeners
        registeredListeners.removeAll()
        let shouldRestore = restoreLocalHardware && mirrorHardwareVolumeToLocal && hasSavedLocal
        let restoreVol = savedLocalVolume
        let restoreMute = savedLocalMuted
        hasSavedLocal = false
        lock.unlock()

        for (objID, var addr, block) in listeners {
            AudioObjectRemovePropertyListenerBlock(objID, &addr, queue, block)
        }

        if shouldRestore {
            Self.restoreHardwareState(localDeviceID, volume: restoreVol, muted: restoreMute)
        }
        ioLock.unlock()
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
        guard active else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let off = balanceOffset
        let now = CFAbsoluteTimeGetCurrent()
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
            _ = Self.writeMuteStatic(primaryDeviceID, muted: false)
            _ = Self.writeMuteStatic(localDeviceID, muted: false)
            primaryMutedAtomic.store(false, ordering: .releasing)
            localMutedAtomic.store(false, ordering: .releasing)
        }
        _ = Self.writeVolumeStatic(primaryDeviceID, value: pTarget)
        _ = Self.writeVolumeStatic(localDeviceID, value: lTarget)

        primaryVolumeBits.store(pTarget.bitPattern, ordering: .releasing)
        hasPrimaryVolume.store(true, ordering: .releasing)
        localVolumeBits.store(lTarget.bitPattern, ordering: .releasing)
        hasLocalVolume.store(true, ordering: .releasing)
        ioLock.unlock()

        let snap = currentSnapshot()
        legacyCb?(snap.primaryVolume, snap.shouldMirrorMuteToLocal)
        detailCb?(snap)
    }

    /// Mutes or unmutes BOTH HomePod and Mac synchronously.
    public func setSyncedMasterMute(_ muted: Bool) {
        ioLock.lock()
        lock.lock()
        guard active else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        primaryEcho.recordMuteWrite(muted, now: now)
        localEcho.recordMuteWrite(muted, now: now)
        primaryMutedIndependently = false
        lastMirroredMuteToLocal = muted
        let legacyCb = onVolumeStateChanged
        let detailCb = onDetailedVolumeChanged
        lock.unlock()

        _ = Self.writeMuteStatic(primaryDeviceID, muted: muted)
        _ = Self.writeMuteStatic(localDeviceID, muted: muted)
        primaryMutedAtomic.store(muted, ordering: .releasing)
        localMutedAtomic.store(muted, ordering: .releasing)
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
        guard active else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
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
            _ = Self.writeMuteStatic(primaryDeviceID, muted: false)
            primaryMutedAtomic.store(false, ordering: .releasing)
        }
        _ = Self.writeVolumeStatic(primaryDeviceID, value: clamped)
        primaryVolumeBits.store(clamped.bitPattern, ordering: .releasing)
        hasPrimaryVolume.store(true, ordering: .releasing)
        ioLock.unlock()

        let snap = currentSnapshot()
        legacyCb?(snap.primaryVolume, snap.shouldMirrorMuteToLocal)
        detailCb?(snap)
    }

    /// Mutes or unmutes HomePod ONLY without muting Mac (works cleanly because Process Tap is pre-mute!).
    public func setPrimaryMuteIndependent(_ muted: Bool) {
        ioLock.lock()
        lock.lock()
        guard active else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        primaryEcho.recordMuteWrite(muted, now: now)
        primaryMutedIndependently = muted
        // Explicitly do NOT mirror independent HomePod mute onto Mac!
        lastMirroredMuteToLocal = false
        let legacyCb = onVolumeStateChanged
        let detailCb = onDetailedVolumeChanged
        lock.unlock()

        _ = Self.writeMuteStatic(primaryDeviceID, muted: muted)
        primaryMutedAtomic.store(muted, ordering: .releasing)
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
        let now = CFAbsoluteTimeGetCurrent()
        let unmute = clamped > 0.001 && isLocalMuted
        localEcho.recordVolumeWrite(clamped, now: now)
        if unmute {
            localEcho.recordMuteWrite(false, now: now)
        }
        let primaryVol = hasPrimaryVolume.load(ordering: .acquiring) ? currentPrimaryVolume : clamped
        balanceOffset = VolumeSyncMath.balanceOffset(primary: primaryVol, local: clamped)
        let detailCb = onDetailedVolumeChanged
        lock.unlock()

        if unmute {
            _ = Self.writeMuteStatic(localDeviceID, muted: false)
            localMutedAtomic.store(false, ordering: .releasing)
        }
        _ = Self.writeVolumeStatic(localDeviceID, value: clamped)
        localVolumeBits.store(clamped.bitPattern, ordering: .releasing)
        hasLocalVolume.store(true, ordering: .releasing)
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
        let now = CFAbsoluteTimeGetCurrent()
        localEcho.recordMuteWrite(muted, now: now)
        let detailCb = onDetailedVolumeChanged
        lock.unlock()

        _ = Self.writeMuteStatic(localDeviceID, muted: muted)
        localMutedAtomic.store(muted, ordering: .releasing)
        ioLock.unlock()

        detailCb?(currentSnapshot())
    }

    /// Enters or exits zero-disconnect Mac-only mode: keeps HomePod mounted & muted while
    /// forwarding hardware volume keys to Mac speakers, and cleanly restores HomePod's previous
    /// mute state upon exiting.
    public func setPrimarySilencedForLocalOnly(_ enabled: Bool) {
        ioLock.lock()
        lock.lock()
        guard active else {
            primarySilencedForLocalOnly = enabled
            if enabled { primaryMutedIndependently = true }
            lock.unlock()
            ioLock.unlock()
            return
        }
        guard primarySilencedForLocalOnly != enabled else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        let legacyCb = onVolumeStateChanged
        let detailCb = onDetailedVolumeChanged

        if enabled {
            preLocalOnlyPrimaryMuted = isPrimaryMuted
            primarySilencedForLocalOnly = true
            primaryMutedIndependently = true
            lastMirroredMuteToLocal = false
            primaryEcho.recordMuteWrite(true, now: now)
            localEcho.recordMuteWrite(false, now: now)
            lock.unlock()

            _ = Self.writeMuteStatic(primaryDeviceID, muted: true)
            _ = Self.writeMuteStatic(localDeviceID, muted: false)
            primaryMutedAtomic.store(true, ordering: .releasing)
            localMutedAtomic.store(false, ordering: .releasing)
            ioLock.unlock()
        } else {
            let restoreMuted = preLocalOnlyPrimaryMuted ?? false
            preLocalOnlyPrimaryMuted = nil
            primarySilencedForLocalOnly = false
            primaryMutedIndependently = restoreMuted
            lastMirroredMuteToLocal = false
            primaryEcho.recordMuteWrite(restoreMuted, now: now)
            lock.unlock()

            _ = Self.writeMuteStatic(primaryDeviceID, muted: restoreMuted)
            primaryMutedAtomic.store(restoreMuted, ordering: .releasing)
            ioLock.unlock()
        }

        let snap = currentSnapshot()
        legacyCb?(snap.primaryVolume, snap.shouldMirrorMuteToLocal)
        detailCb?(snap)
    }

    /// Restores HomePod hardware mute state if this follower silenced HomePod for Mac-only passthrough.
    /// Call before stopping/tearing down so stopping or quitting never leaves HomePod stuck muted.
    public func restorePrimaryMuteIfSilencedForLocalOnly() {
        ioLock.lock()
        lock.lock()
        guard primarySilencedForLocalOnly else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let restoreMuted = preLocalOnlyPrimaryMuted ?? false
        preLocalOnlyPrimaryMuted = nil
        primarySilencedForLocalOnly = false
        primaryMutedIndependently = false
        primaryEcho.recordMuteWrite(restoreMuted, now: CFAbsoluteTimeGetCurrent())
        lock.unlock()

        _ = Self.writeMuteStatic(primaryDeviceID, muted: restoreMuted)
        primaryMutedAtomic.store(restoreMuted, ordering: .releasing)
        ioLock.unlock()
    }

    /// Resets balance offset to 0 and aligns Mac hardware volume equal to HomePod volume.
    public func alignEqualToPrimary() {
        ioLock.lock()
        lock.lock()
        guard active else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let target = hasPrimaryVolume.load(ordering: .acquiring)
            ? currentPrimaryVolume
            : currentLocalVolume
        let now = CFAbsoluteTimeGetCurrent()
        balanceOffset = 0.0
        localEcho.recordVolumeWrite(target, now: now)
        let detailCb = onDetailedVolumeChanged
        lock.unlock()

        _ = Self.writeVolumeStatic(localDeviceID, value: target)
        localVolumeBits.store(target.bitPattern, ordering: .releasing)
        hasLocalVolume.store(true, ordering: .releasing)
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
        var registeredAnyVol = false
        for (sel, elem) in volSelectors {
            var addr = HALProber.address(sel, scope: kAudioObjectPropertyScopeOutput, element: elem)
            if AudioObjectHasProperty(deviceID, &addr) {
                let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
                if AudioObjectAddPropertyListenerBlock(deviceID, &addr, queue, block) == noErr {
                    registeredListeners.append((deviceID, addr, block))
                    registeredAnyVol = true
                }
                if sel == kAudioDevicePropertyVolumeScalar && elem == kAudioObjectPropertyElementMain && registeredAnyVol {
                    break
                }
            }
        }

        for elem in [kAudioObjectPropertyElementMain, 1] as [AudioObjectPropertyElement] {
            var muteAddr = HALProber.address(
                kAudioDevicePropertyMute,
                scope: kAudioObjectPropertyScopeOutput,
                element: elem
            )
            if AudioObjectHasProperty(deviceID, &muteAddr) {
                let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
                if AudioObjectAddPropertyListenerBlock(deviceID, &muteAddr, queue, block) == noErr {
                    registeredListeners.append((deviceID, muteAddr, block))
                }
                if elem == kAudioObjectPropertyElementMain { break }
            }
        }
    }

    private func handlePrimaryHardwareChange() {
        syncFromPrimary(initialSync: false)
    }

    private func handleLocalHardwareChange() {
        ioLock.lock()
        lock.lock()
        guard active else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        let echoGuard = localEcho
        let detailCb = onDetailedVolumeChanged
        lock.unlock()

        let readVol = Self.readVolumeStatic(localDeviceID)
        let readMuted = Self.readMuteStatic(localDeviceID)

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
            localMutedAtomic.store(m, ordering: .releasing)
        }
        ioLock.unlock()
        detailCb?(currentSnapshot())
    }

    private func syncFromPrimary(initialSync: Bool) {
        ioLock.lock()
        lock.lock()
        guard active else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let mirror = mirrorHardwareVolumeToLocal
        let off = balanceOffset
        let echoGuard = primaryEcho
        let independentMute = primaryMutedIndependently
        let localOnlySilence = primarySilencedForLocalOnly
        let now = CFAbsoluteTimeGetCurrent()
        let legacyCb = onVolumeStateChanged
        let detailCb = onDetailedVolumeChanged
        lock.unlock()

        let readVol = Self.readVolumeStatic(primaryDeviceID)
        let readMuted = Self.readMuteStatic(primaryDeviceID)

        // CRITICAL SAFETY GUARD: if primary device disconnected or transiently failed to report volume,
        // NEVER default to 1.0 (full blast)! Retain previous known volume and avoid overwriting local volume.
        guard let vol = readVol else {
            if let muted = readMuted {
                let isMuteEcho = !initialSync && echoGuard.matchesMuteEcho(muted, now: now)
                primaryMutedAtomic.store(muted, ordering: .releasing)
                if !localOnlySilence && mirror && !isMuteEcho && !(independentMute && muted) {
                    lock.lock()
                    localEcho.recordMuteWrite(muted, now: now)
                    primaryMutedIndependently = false
                    lastMirroredMuteToLocal = muted
                    lock.unlock()
                    _ = Self.writeMuteStatic(localDeviceID, muted: muted)
                    localMutedAtomic.store(muted, ordering: .releasing)
                }
                ioLock.unlock()
                let snap = currentSnapshot()
                legacyCb?(snap.primaryVolume, snap.shouldMirrorMuteToLocal)
                detailCb?(snap)
                return
            }
            ioLock.unlock()
            return
        }

        let muted = readMuted ?? false
        let effectiveMuted = muted || vol <= 0.0001
        let isVolEcho = !initialSync && echoGuard.matchesVolumeEcho(vol, now: now)
        let isMuteEcho = !initialSync && echoGuard.matchesMuteEcho(muted, now: now)

        primaryVolumeBits.store(vol.bitPattern, ordering: .releasing)
        hasPrimaryVolume.store(true, ordering: .releasing)

        // In zero-disconnect Mac-only passthrough mode, keyboard volume keys (F11/F12) target the muted
        // DefaultOutputDevice (AirPlay) and macOS automatically clears AirPlay's mute flag on Volume Up.
        // Forward those volume steps directly to Mac speakers while immediately keeping HomePod silent!
        if localOnlySilence {
            if !initialSync && !muted && !isMuteEcho {
                lock.lock()
                primaryEcho.recordMuteWrite(true, now: now)
                lock.unlock()
                _ = Self.writeMuteStatic(primaryDeviceID, muted: true)
            }
            primaryMutedAtomic.store(true, ordering: .releasing)

            if initialSync || !isVolEcho {
                let localTarget = VolumeSyncMath.mirroredLocalVolume(fromPrimary: vol, balanceOffset: off)
                lock.lock()
                localEcho.recordVolumeWrite(localTarget, now: now)
                lastMirroredMuteToLocal = false
                lock.unlock()
                _ = Self.writeVolumeStatic(localDeviceID, value: localTarget)
                localVolumeBits.store(localTarget.bitPattern, ordering: .releasing)
                hasLocalVolume.store(true, ordering: .releasing)
            }
            ioLock.unlock()
            let snap = currentSnapshot()
            legacyCb?(snap.primaryVolume, false)
            detailCb?(snap)
            return
        }

        primaryMutedAtomic.store(effectiveMuted, ordering: .releasing)

        // Mirror external changes (e.g. macOS keyboard volume/mute keys, HomePod touch, Control Center)
        // while NEVER fighting AirSync's own independent HomePod slider or independent HomePod mute!
        let shouldMirrorVol = mirror && (initialSync || !isVolEcho)
        let shouldMirrorMute = mirror && (initialSync || !isMuteEcho) && !(independentMute && muted)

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
                _ = Self.writeMuteStatic(localDeviceID, muted: false)
                localMutedAtomic.store(false, ordering: .releasing)
            }
            if shouldMirrorVol {
                _ = Self.writeVolumeStatic(localDeviceID, value: localTarget)
                localVolumeBits.store(localTarget.bitPattern, ordering: .releasing)
                hasLocalVolume.store(true, ordering: .releasing)
            }
            if shouldMirrorMute && effectiveMuted {
                _ = Self.writeMuteStatic(localDeviceID, muted: true)
                localMutedAtomic.store(true, ordering: .releasing)
            }
        }
        ioLock.unlock()

        let snap = currentSnapshot()
        legacyCb?(snap.primaryVolume, snap.shouldMirrorMuteToLocal)
        detailCb?(snap)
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
        for elem in [kAudioObjectPropertyElementMain, 1] as [AudioObjectPropertyElement] {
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

    @discardableResult
    private static func writeMuteStatic(_ deviceID: AudioDeviceID, muted: Bool) -> Bool {
        var m: UInt32 = muted ? 1 : 0
        var mainAddr = HALProber.address(
            kAudioDevicePropertyMute,
            scope: kAudioObjectPropertyScopeOutput,
            element: kAudioObjectPropertyElementMain
        )
        var settable: DarwinBoolean = false
        if AudioObjectHasProperty(deviceID, &mainAddr),
           AudioObjectIsPropertySettable(deviceID, &mainAddr, &settable) == noErr,
           settable.boolValue {
            if AudioObjectSetPropertyData(deviceID, &mainAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &m) == noErr {
                return true
            }
        }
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
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    public var onSnapshotChanged: (@Sendable (VolumeSnapshot) -> Void)?

    public init(syncEnabled: Bool = true, balanceOffset: Float32 = 0.0) {
        self.syncEnabled = syncEnabled
        self.balanceOffset = VolumeSyncMath.clampOffset(balanceOffset)
    }

    deinit {
        stop()
    }

    public func configure(
        primaryDeviceID: AudioDeviceID?,
        localDeviceID: AudioDeviceID?,
        syncEnabled: Bool,
        balanceOffset: Float32? = nil,
        isEngineActive: Bool
    ) {
        ioLock.lock()
        lock.lock()
        let newPrimary = primaryDeviceID ?? kAudioObjectUnknown
        let newLocal = localDeviceID ?? kAudioObjectUnknown
        let devicesChanged = (newPrimary != self.primaryDeviceID || newLocal != self.localDeviceID)
        self.primaryDeviceID = newPrimary
        self.localDeviceID = newLocal
        self.syncEnabled = syncEnabled
        if let off = balanceOffset {
            self.balanceOffset = VolumeSyncMath.clampOffset(off)
        }
        self.isEngineActive = isEngineActive
        let oldListeners = devicesChanged ? listeners : []
        if devicesChanged {
            listeners.removeAll()
        }
        lock.unlock()

        if devicesChanged {
            for (objID, var addr, block) in oldListeners {
                AudioObjectRemovePropertyListenerBlock(objID, &addr, queue, block)
            }
            lock.lock()
            if newPrimary != kAudioObjectUnknown {
                registerListenersLocked(deviceID: newPrimary, isPrimary: true)
            }
            if newLocal != kAudioObjectUnknown && newLocal != newPrimary {
                registerListenersLocked(deviceID: newLocal, isPrimary: false)
            }
            lock.unlock()
        }

        let snap = readAndStoreLockedSnapshot()
        ioLock.unlock()
        onSnapshotChanged?(snap)
    }

    public func stop() {
        ioLock.lock()
        lock.lock()
        let old = listeners
        listeners.removeAll()
        primaryDeviceID = kAudioObjectUnknown
        localDeviceID = kAudioObjectUnknown
        lock.unlock()
        for (objID, var addr, block) in old {
            AudioObjectRemovePropertyListenerBlock(objID, &addr, queue, block)
        }
        ioLock.unlock()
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
        let pID = primaryDeviceID
        let lID = localDeviceID
        let hasP = (pID != kAudioObjectUnknown)
        let hasL = (lID != kAudioObjectUnknown)
        let off = balanceOffset
        let now = CFAbsoluteTimeGetCurrent()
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
            if unmute { _ = VolumeFollower.writeHardwareMute(pID, muted: false) }
            _ = VolumeFollower.writeHardwareVolume(pID, volume: pTarget)
        }
        if hasL {
            if unmute { _ = VolumeFollower.writeHardwareMute(lID, muted: false) }
            _ = VolumeFollower.writeHardwareVolume(lID, volume: lTarget)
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
        let snap = makeSnapshotLocked()
        lock.unlock()
        ioLock.unlock()
        onSnapshotChanged?(snap)
    }

    public func setMasterMute(_ muted: Bool) {
        ioLock.lock()
        lock.lock()
        let pID = primaryDeviceID
        let lID = localDeviceID
        let now = CFAbsoluteTimeGetCurrent()
        if pID != kAudioObjectUnknown { primaryEcho.recordMuteWrite(muted, now: now) }
        if lID != kAudioObjectUnknown { localEcho.recordMuteWrite(muted, now: now) }
        lock.unlock()

        if pID != kAudioObjectUnknown { _ = VolumeFollower.writeHardwareMute(pID, muted: muted) }
        if lID != kAudioObjectUnknown { _ = VolumeFollower.writeHardwareMute(lID, muted: muted) }

        lock.lock()
        if pID != kAudioObjectUnknown { primaryMuted = muted }
        if lID != kAudioObjectUnknown { localMuted = muted }
        let snap = makeSnapshotLocked()
        lock.unlock()
        ioLock.unlock()
        onSnapshotChanged?(snap)
    }

    public func setPrimaryVolume(_ value: Float32) {
        let clamped = VolumeSyncMath.clampUnit(value)
        ioLock.lock()
        lock.lock()
        let pID = primaryDeviceID
        guard pID != kAudioObjectUnknown else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        let unmute = clamped > 0.001 && primaryMuted
        primaryEcho.recordVolumeWrite(clamped, now: now)
        if unmute { primaryEcho.recordMuteWrite(false, now: now) }
        lock.unlock()

        if unmute { _ = VolumeFollower.writeHardwareMute(pID, muted: false) }
        _ = VolumeFollower.writeHardwareVolume(pID, volume: clamped)

        lock.lock()
        primaryAvailable = true
        primaryVolume = clamped
        if unmute { primaryMuted = false }
        if localAvailable {
            balanceOffset = VolumeSyncMath.balanceOffset(primary: clamped, local: localVolume)
        }
        let snap = makeSnapshotLocked()
        lock.unlock()
        ioLock.unlock()
        onSnapshotChanged?(snap)
    }

    public func setPrimaryMute(_ muted: Bool) {
        ioLock.lock()
        lock.lock()
        let pID = primaryDeviceID
        guard pID != kAudioObjectUnknown else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        primaryEcho.recordMuteWrite(muted, now: CFAbsoluteTimeGetCurrent())
        lock.unlock()

        _ = VolumeFollower.writeHardwareMute(pID, muted: muted)

        lock.lock()
        primaryMuted = muted
        let snap = makeSnapshotLocked()
        lock.unlock()
        ioLock.unlock()
        onSnapshotChanged?(snap)
    }

    public func setLocalVolume(_ value: Float32) {
        let clamped = VolumeSyncMath.clampUnit(value)
        ioLock.lock()
        lock.lock()
        let lID = localDeviceID
        guard lID != kAudioObjectUnknown else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        let unmute = clamped > 0.001 && localMuted
        localEcho.recordVolumeWrite(clamped, now: now)
        if unmute { localEcho.recordMuteWrite(false, now: now) }
        lock.unlock()

        if unmute { _ = VolumeFollower.writeHardwareMute(lID, muted: false) }
        _ = VolumeFollower.writeHardwareVolume(lID, volume: clamped)

        lock.lock()
        localAvailable = true
        localVolume = clamped
        if unmute { localMuted = false }
        if primaryAvailable {
            balanceOffset = VolumeSyncMath.balanceOffset(primary: primaryVolume, local: clamped)
        }
        let snap = makeSnapshotLocked()
        lock.unlock()
        ioLock.unlock()
        onSnapshotChanged?(snap)
    }

    public func setLocalMute(_ muted: Bool) {
        ioLock.lock()
        lock.lock()
        let lID = localDeviceID
        guard lID != kAudioObjectUnknown else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        localEcho.recordMuteWrite(muted, now: CFAbsoluteTimeGetCurrent())
        lock.unlock()

        _ = VolumeFollower.writeHardwareMute(lID, muted: muted)

        lock.lock()
        localMuted = muted
        let snap = makeSnapshotLocked()
        lock.unlock()
        ioLock.unlock()
        onSnapshotChanged?(snap)
    }

    public func alignEqual() {
        ioLock.lock()
        lock.lock()
        let pID = primaryDeviceID
        let lID = localDeviceID
        guard pID != kAudioObjectUnknown, lID != kAudioObjectUnknown else {
            lock.unlock()
            ioLock.unlock()
            return
        }
        let target = primaryAvailable ? primaryVolume : localVolume
        balanceOffset = 0.0
        localEcho.recordVolumeWrite(target, now: CFAbsoluteTimeGetCurrent())
        lock.unlock()

        _ = VolumeFollower.writeHardwareVolume(lID, volume: target)

        lock.lock()
        localAvailable = true
        localVolume = target
        let snap = makeSnapshotLocked()
        lock.unlock()
        ioLock.unlock()
        onSnapshotChanged?(snap)
    }

    // MARK: - Private Helpers

    private func registerListenersLocked(deviceID: AudioDeviceID, isPrimary: Bool) {
        let volSelectors: [(AudioObjectPropertySelector, AudioObjectPropertyElement)] = [
            (kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyElementMain),
            (kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyElementMain),
            (kAudioDevicePropertyVolumeScalar, 1),
            (kAudioDevicePropertyVolumeScalar, 2),
        ]
        var registeredAnyVol = false
        for (sel, elem) in volSelectors {
            var addr = HALProber.address(sel, scope: kAudioObjectPropertyScopeOutput, element: elem)
            if AudioObjectHasProperty(deviceID, &addr) {
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    self?.handleHardwareEvent(isPrimary: isPrimary)
                }
                if AudioObjectAddPropertyListenerBlock(deviceID, &addr, queue, block) == noErr {
                    listeners.append((deviceID, addr, block))
                    registeredAnyVol = true
                }
                if sel == kAudioDevicePropertyVolumeScalar && elem == kAudioObjectPropertyElementMain && registeredAnyVol {
                    break
                }
            }
        }

        for elem in [kAudioObjectPropertyElementMain, 1] as [AudioObjectPropertyElement] {
            var muteAddr = HALProber.address(kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput, element: elem)
            if AudioObjectHasProperty(deviceID, &muteAddr) {
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    self?.handleHardwareEvent(isPrimary: isPrimary)
                }
                if AudioObjectAddPropertyListenerBlock(deviceID, &muteAddr, queue, block) == noErr {
                    listeners.append((deviceID, muteAddr, block))
                }
                if elem == kAudioObjectPropertyElementMain { break }
            }
        }
    }

    private func handleHardwareEvent(isPrimary: Bool) {
        ioLock.lock()
        lock.lock()
        let engineActive = isEngineActive
        let sync = syncEnabled
        let pID = primaryDeviceID
        let lID = localDeviceID
        let off = balanceOffset
        let pEcho = primaryEcho
        let now = CFAbsoluteTimeGetCurrent()
        lock.unlock()

        // While DualOutputEngine is active, VolumeFollower owns hardware mirroring; we only stay passive.
        if engineActive {
            let snap = readAndStoreLockedSnapshot()
            ioLock.unlock()
            onSnapshotChanged?(snap)
            return
        }

        if isPrimary && pID != kAudioObjectUnknown {
            let hw = VolumeFollower.readHardwareState(pID)
            let isDefaultHP = (HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice) == pID)
            if let v = hw.volume {
                let muted = (hw.muted ?? false) || v <= 0.0001
                let volEcho = pEcho.matchesVolumeEcho(v, now: now)
                let muteEcho = pEcho.matchesMuteEcho(hw.muted ?? false, now: now)
                // When idle and HomePod is Default Output with Sync ON, mirror external keyboard volume keys to Mac too.
                if sync && isDefaultHP && lID != kAudioObjectUnknown && (!volEcho || !muteEcho) {
                    let targetLocal = VolumeSyncMath.mirroredLocalVolume(fromPrimary: v, balanceOffset: off)
                    lock.lock()
                    if !volEcho { localEcho.recordVolumeWrite(targetLocal, now: now) }
                    if !muteEcho { localEcho.recordMuteWrite(muted, now: now) }
                    lock.unlock()
                    if !muteEcho && !muted { _ = VolumeFollower.writeHardwareMute(lID, muted: false) }
                    if !volEcho { _ = VolumeFollower.writeHardwareVolume(lID, volume: targetLocal) }
                    if !muteEcho && muted { _ = VolumeFollower.writeHardwareMute(lID, muted: true) }
                }
            }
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

        let pState: (volume: Float32?, muted: Bool?) = (pID != kAudioObjectUnknown)
            ? VolumeFollower.readHardwareState(pID)
            : (volume: nil, muted: nil)
        let lState: (volume: Float32?, muted: Bool?) = (lID != kAudioObjectUnknown)
            ? VolumeFollower.readHardwareState(lID)
            : (volume: nil, muted: nil)

        lock.lock()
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
        VolumeSnapshot(
            primaryAvailable: primaryAvailable,
            primaryVolume: primaryVolume,
            primaryMuted: primaryMuted,
            localAvailable: localAvailable,
            localVolume: localVolume,
            localMuted: localMuted,
            masterVolume: VolumeSyncMath.masterVolume(
                primary: primaryAvailable ? primaryVolume : nil,
                local: localAvailable ? localVolume : nil
            ),
            syncEnabled: syncEnabled,
            balanceOffset: balanceOffset,
            shouldMirrorMuteToLocal: syncEnabled && primaryMuted
        )
    }
}
