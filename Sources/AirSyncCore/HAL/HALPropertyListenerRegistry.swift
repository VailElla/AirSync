import CoreAudio
import Foundation

/// Owns the exact block/queue required to remove a HAL listener, even after its
/// controller has gone away. Never used from an audio IOProc.
///
/// Different live observers may watch the same property. A retired registration
/// whose removal failed blocks every new observer of that property until cleanup
/// succeeds, preventing repeated stop/start from accumulating orphaned listeners.
final class HALPropertyListenerRegistry: @unchecked Sendable {
    static let shared = HALPropertyListenerRegistry()

    struct Key: Hashable {
        let objectID: AudioObjectID
        let selector: AudioObjectPropertySelector
        let scope: AudioObjectPropertyScope
        let element: AudioObjectPropertyElement
    }

    final class Registration: @unchecked Sendable {
        let token = UUID()
        let owner: UUID
        let objectID: AudioObjectID
        let address: AudioObjectPropertyAddress
        let queue: DispatchQueue
        let block: AudioObjectPropertyListenerBlock
        let key: Key
        // Protected by the registry lock, never read by the callback itself.
        var retired = false
        var lastStatus: OSStatus = noErr

        init(owner: UUID, objectID: AudioObjectID, address: AudioObjectPropertyAddress,
             queue: DispatchQueue, block: @escaping AudioObjectPropertyListenerBlock) {
            self.owner = owner
            self.objectID = objectID
            self.address = address
            self.queue = queue
            self.block = block
            self.key = Key(objectID: objectID, selector: address.mSelector,
                           scope: address.mScope, element: address.mElement)
        }
    }

    typealias Operation = @Sendable (Registration) -> OSStatus
    private let lock = NSLock()
    private let recoveryQueue = DispatchQueue(label: "com.airsync.hal-listener-cleanup", qos: .utility)
    private let addOperation: Operation
    private let removeOperation: Operation
    private let retryDelays: [TimeInterval]
    private var records: [UUID: Registration] = [:]
    private var recoveryScheduled = false
    private var recoveryAttempt = 0

    init(add: @escaping Operation = { registration in
        var address = registration.address
        return AudioObjectAddPropertyListenerBlock(registration.objectID, &address,
                                                   registration.queue, registration.block)
    }, remove: @escaping Operation = { registration in
        var address = registration.address
        return AudioObjectRemovePropertyListenerBlock(registration.objectID, &address,
                                                      registration.queue, registration.block)
    }, retryDelays: [TimeInterval] = [0.1, 0.5, 2.0]) {
        self.addOperation = add
        self.removeOperation = remove
        self.retryDelays = retryDelays
    }

    func register(owner: UUID, objectID: AudioObjectID, address: AudioObjectPropertyAddress,
                  queue: DispatchQueue, block: @escaping AudioObjectPropertyListenerBlock)
        -> (token: UUID?, status: OSStatus) {
        lock.lock()
        defer { lock.unlock() }
        let registration = Registration(owner: owner, objectID: objectID, address: address, queue: queue, block: block)
        for pending in records.values.filter({ $0.key == registration.key && $0.retired }) {
            _ = removeRecordLocked(pending)
        }
        if let conflicting = records.values.first(where: {
            $0.key == registration.key && ($0.retired || $0.owner == owner)
        }) {
            return (nil, conflicting.lastStatus == noErr ? kAudioHardwareIllegalOperationError : conflicting.lastStatus)
        }
        let status = addOperation(registration)
        guard status == noErr else { return (nil, status) }
        records[registration.token] = registration
        return (registration.token, noErr)
    }

    @discardableResult
    func remove(_ tokens: [UUID]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var newRetirement = false
        for token in tokens {
            guard let registration = records[token] else { continue }
            newRetirement = newRetirement || !registration.retired
            registration.retired = true
            _ = removeRecordLocked(registration)
        }
        if newRetirement { recoveryAttempt = 0 }
        scheduleRecoveryLocked()
        return tokens.allSatisfy { records[$0] == nil }
    }

    func contains(_ token: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return records[token] != nil
    }

    func removalError(for tokens: [UUID]) -> OSStatus? {
        lock.lock()
        defer { lock.unlock() }
        return tokens.compactMap { records[$0]?.lastStatus }.first { $0 != noErr }
    }

    var retainedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return records.count
    }

    /// Also used by injected HAL failure regressions; bounded and independent of owner lifetime.
    func retryPendingRemovals() {
        lock.lock()
        defer { lock.unlock() }
        for registration in records.values.filter({ $0.retired }) {
            _ = removeRecordLocked(registration)
        }
    }

    private func removeRecordLocked(_ registration: Registration) -> Bool {
        for _ in 0..<3 {
            let status = removeOperation(registration)
            registration.lastStatus = status
            if status == noErr || status == kAudioHardwareBadObjectError || status == kAudioHardwareBadDeviceError {
                records.removeValue(forKey: registration.token)
                return true
            }
        }
        return false
    }

    private func scheduleRecoveryLocked() {
        guard records.values.contains(where: { $0.retired }), !recoveryScheduled,
              recoveryAttempt < retryDelays.count else { return }
        let delay = retryDelays[recoveryAttempt]
        recoveryAttempt += 1
        recoveryScheduled = true
        recoveryQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.retryPendingRemovals()
            self.lock.lock()
            self.recoveryScheduled = false
            self.scheduleRecoveryLocked()
            self.lock.unlock()
        }
    }
}
