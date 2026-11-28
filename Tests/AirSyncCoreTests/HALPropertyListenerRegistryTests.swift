import CoreAudio
import Foundation
import XCTest
@testable import AirSyncCore

final class HALPropertyListenerRegistryTests: XCTestCase {
    private final class FakeHAL: @unchecked Sendable {
        private let lock = NSLock()
        private var addCountStorage = 0
        private var removeCountStorage = 0
        private var failuresRemaining = 0
        private var persistentStatus: OSStatus = noErr
        private var active: [UUID: HALPropertyListenerRegistry.Registration] = [:]
        private var exactRemovalStorage = true

        func failRemovals(count: Int = 0, status: OSStatus = noErr) {
            lock.lock()
            failuresRemaining = count
            persistentStatus = status
            lock.unlock()
        }

        func add(_ registration: HALPropertyListenerRegistry.Registration) -> OSStatus {
            lock.lock()
            defer { lock.unlock() }
            addCountStorage += 1
            active[registration.token] = registration
            return noErr
        }

        func remove(_ registration: HALPropertyListenerRegistry.Registration) -> OSStatus {
            lock.lock()
            defer { lock.unlock() }
            removeCountStorage += 1
            exactRemovalStorage = exactRemovalStorage && active[registration.token] === registration
            if failuresRemaining > 0 {
                failuresRemaining -= 1
                return kAudioHardwareUnspecifiedError
            }
            if persistentStatus != noErr { return persistentStatus }
            active.removeValue(forKey: registration.token)
            return noErr
        }

        var counts: (adds: Int, removes: Int, exactRemoval: Bool) {
            lock.lock()
            defer { lock.unlock() }
            return (addCountStorage, removeCountStorage, exactRemovalStorage)
        }
    }

    private let address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
                                                     mScope: kAudioObjectPropertyScopeOutput,
                                                     mElement: kAudioObjectPropertyElementMain)

    private func makeRegistry(_ hal: FakeHAL) -> HALPropertyListenerRegistry {
        // Manual recovery makes injected failure tests deterministic and never touches HAL.
        HALPropertyListenerRegistry(add: { hal.add($0) }, remove: { hal.remove($0) }, retryDelays: [])
    }

    func testTransientRemovalRetriesExactRegistrationAndReleasesIt() throws {
        let hal = FakeHAL()
        let registry = makeRegistry(hal)
        let token = try XCTUnwrap(registry.register(owner: UUID(), objectID: 42, address: address,
                                                   queue: .global()) { _, _ in }.token)
        hal.failRemovals(count: 2)
        XCTAssertTrue(registry.remove([token]))
        XCTAssertEqual(hal.counts.removes, 3)
        XCTAssertTrue(hal.counts.exactRemoval)
        XCTAssertEqual(registry.retainedCount, 0)
    }

    func testFailedRemovalSurvivesOwnerLifetimeAndBlocksCrossOwnerDuplicates() throws {
        let hal = FakeHAL()
        let registry = makeRegistry(hal)
        let retired = try XCTUnwrap(registry.register(owner: UUID(), objectID: 42, address: address,
                                                     queue: .global()) { _, _ in }.token)
        hal.failRemovals(status: kAudioHardwareUnspecifiedError)
        XCTAssertFalse(registry.remove([retired]))
        XCTAssertTrue(registry.contains(retired))
        XCTAssertEqual(registry.removalError(for: [retired]), kAudioHardwareUnspecifiedError)
        let replacement = registry.register(owner: UUID(), objectID: 42, address: address,
                                            queue: .global()) { _, _ in }
        XCTAssertNil(replacement.token)
        XCTAssertEqual(hal.counts.adds, 1)
        XCTAssertEqual(hal.counts.removes, 6)
        XCTAssertEqual(registry.retainedCount, 1)

        hal.failRemovals()
        let recovered = try XCTUnwrap(registry.register(owner: UUID(), objectID: 42, address: address,
                                                       queue: .global()) { _, _ in }.token)
        XCTAssertFalse(registry.contains(retired))
        XCTAssertEqual(hal.counts.adds, 2)
        XCTAssertEqual(registry.retainedCount, 1)
        XCTAssertTrue(registry.remove([recovered]))
        XCTAssertTrue(hal.counts.exactRemoval)
    }

    func testPendingRemovalCanRecoverWithoutOriginalController() throws {
        let hal = FakeHAL()
        let registry = makeRegistry(hal)
        let token = try XCTUnwrap(registry.register(owner: UUID(), objectID: 42, address: address,
                                                   queue: .global()) { _, _ in }.token)
        hal.failRemovals(status: kAudioHardwareUnspecifiedError)
        XCTAssertFalse(registry.remove([token]))
        hal.failRemovals()
        registry.retryPendingRemovals()
        XCTAssertEqual(registry.retainedCount, 0)
        XCTAssertTrue(registry.remove([token])) // idempotent owner cleanup after recovery
    }

    func testDestroyedHALObjectDoesNotRemainQuarantined() throws {
        for status in [kAudioHardwareBadObjectError, kAudioHardwareBadDeviceError] {
            let hal = FakeHAL()
            let registry = makeRegistry(hal)
            let token = try XCTUnwrap(registry.register(owner: UUID(), objectID: 42, address: address,
                                                       queue: .global()) { _, _ in }.token)
            hal.failRemovals(status: status)
            XCTAssertTrue(registry.remove([token]))
            XCTAssertEqual(hal.counts.removes, 1)
            XCTAssertEqual(registry.retainedCount, 0)
        }
    }

    func testDuplicateOwnerCannotRegisterTwiceButIndependentLiveObserversCan() throws {
        let hal = FakeHAL()
        let registry = makeRegistry(hal)
        let owner = UUID()
        let first = try XCTUnwrap(registry.register(owner: owner, objectID: 42, address: address,
                                                   queue: .global()) { _, _ in }.token)
        XCTAssertNil(registry.register(owner: owner, objectID: 42, address: address,
                                       queue: .global()) { _, _ in }.token)
        let independent = try XCTUnwrap(registry.register(owner: UUID(), objectID: 42, address: address,
                                                         queue: .global()) { _, _ in }.token)
        XCTAssertEqual(hal.counts.adds, 2)
        XCTAssertTrue(registry.remove([first, independent]))
    }
}
