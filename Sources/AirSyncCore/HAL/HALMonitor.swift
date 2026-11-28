import CoreAudio
import Foundation

public struct HALEvent: Sendable {
    public let timestampISO8601: String
    public let source: String
    public let selector: String
    public let detail: String
    public let objectID: AudioObjectID
    public let selectors: [AudioObjectPropertySelector]

    public init(timestampISO8601: String, source: String, selector: String, detail: String,
                objectID: AudioObjectID = kAudioObjectUnknown,
                selectors: [AudioObjectPropertySelector] = []) {
        self.timestampISO8601 = timestampISO8601
        self.source = source
        self.selector = selector
        self.detail = detail
        self.objectID = objectID
        self.selectors = selectors
    }
}

/// Read-only HAL observer. Registration, removal, delivery and stream rebinding share one queue.
/// A generation rejects callbacks already queued by HAL before a stop/restart.
public final class HALMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.airsync.hal-monitor")
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let onEvent: @Sendable (HALEvent) -> Void
    private let listenerRegistry: HALPropertyListenerRegistry
    private let listenerOwner = UUID()
    private let hasProperty: @Sendable (AudioObjectID, AudioObjectPropertyAddress) -> Bool
    private var generation: UInt64 = 0
    private var deviceGeneration: UInt64 = 0
    private var registrationFailures: [OSStatus] = []
    private var isStopped = true
    private var watchedDeviceIDs: [AudioDeviceID] = []
    private var watchesAllDevices = false
    private var includesVolume = false
    private struct Registration {
        let objectID: AudioObjectID
        let address: AudioObjectPropertyAddress
        let token: UUID
        let isDevice: Bool
        let generation: UInt64
        let deviceGeneration: UInt64
    }
    private var registeredListeners: [Registration] = []
    private let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public convenience init(onEvent: @escaping @Sendable (HALEvent) -> Void) {
        self.init(registry: .shared, onEvent: onEvent)
    }

    init(registry: HALPropertyListenerRegistry,
         hasProperty: @escaping @Sendable (AudioObjectID, AudioObjectPropertyAddress) -> Bool = { object, address in
             var address = address
             return AudioObjectHasProperty(object, &address)
         }, onEvent: @escaping @Sendable (HALEvent) -> Void) {
        self.listenerRegistry = registry
        self.hasProperty = hasProperty
        self.onEvent = onEvent
        queue.setSpecific(key: queueKey, value: 1)
    }

    deinit { stop() }

    private func serialized<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return body() }
        return queue.sync(execute: body)
    }

    @discardableResult
    public func start(watchDeviceIDs: [AudioDeviceID] = []) -> Bool {
        serialized {
            startInternal(deviceIDs: watchDeviceIDs, allDevices: watchDeviceIDs.isEmpty, includeVolume: true)
            return operationalOnQueue
        }
    }

    @discardableResult
    func startWatchingRoutes(_ deviceIDs: [AudioDeviceID]) -> Bool {
        serialized {
            startInternal(deviceIDs: deviceIDs, allDevices: false, includeVolume: false)
            return operationalOnQueue
        }
    }

    @discardableResult
    public func startWatchingSystem() -> Bool {
        serialized {
            startInternal(deviceIDs: [], allDevices: false, includeVolume: false)
            return operationalOnQueue
        }
    }

    /// True only while required system route listeners are installed and no registration
    /// or removal error has invalidated this generation. Reads share the registration queue.
    public var isOperational: Bool { serialized { operationalOnQueue } }

    private var operationalOnQueue: Bool {
        guard !isStopped, registrationFailures.isEmpty else { return false }
        return [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice].allSatisfy { required in
            registeredListeners.contains {
                !$0.isDevice && $0.generation == generation && $0.address.mSelector == required
            }
        }
    }

    private func startInternal(deviceIDs: [AudioDeviceID], allDevices: Bool, includeVolume: Bool) {
        let removed = stopInternal()
        registrationFailures = removed ? [] : [listenerRegistry.removalError(for: registeredListeners.map(\.token)) ?? kAudioHardwareIllegalOperationError]
        isStopped = false
        watchesAllDevices = allDevices
        includesVolume = includeVolume
        watchedDeviceIDs = Array(Set(deviceIDs)).filter { $0 != kAudioObjectUnknown }.sorted()
        let systemSelectors: [(AudioObjectPropertySelector, String)] = [
            (kAudioHardwarePropertyDevices, "DevicesListChanged"),
            (kAudioHardwarePropertyDefaultOutputDevice, "DefaultOutputChanged"),
            (kAudioHardwarePropertyDefaultSystemOutputDevice, "DefaultSystemOutputChanged"),
            (kAudioHardwarePropertyDefaultInputDevice, "DefaultInputChanged"),
        ]
        for (selector, label) in systemSelectors {
            addListener(objectID: AudioObjectID(kAudioObjectSystemObject), selector: selector,
                        scope: kAudioObjectPropertyScopeGlobal, label: "System:\(label)", isDevice: false)
        }
        watchDevices()
    }

    typealias DeviceProperty = (AudioObjectPropertySelector, AudioObjectPropertyScope, String)

    static func deviceProperties(includeVolume: Bool) -> [DeviceProperty] {
        var properties: [DeviceProperty] = [
            (kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, "NominalSampleRate"),
            (kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, "BufferFrameSize"),
            (kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, "IsAlive"),
            (kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal, "IsRunningSomewhere"),
            (kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput, "StreamsOutput"),
            (kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeOutput, "StreamConfigOutput"),
            (kAudioDevicePropertyLatency, kAudioDevicePropertyScopeOutput, "DeviceLatency"),
            (kAudioDevicePropertySafetyOffset, kAudioDevicePropertyScopeOutput, "SafetyOffset"),
            (kAudioDevicePropertyClockDomain, kAudioObjectPropertyScopeGlobal, "ClockDomain"),
        ]
        if includeVolume {
            properties.append((kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, "VolumeScalar"))
            properties.append((kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput, "Mute"))
        }
        return properties
    }

    private func watchDevices() {
        let ids = watchesAllDevices ? HALProber.allDeviceIDs() : watchedDeviceIDs
        for deviceID in Set(ids) {
            let name = HALProber.getString(deviceID, selector: kAudioObjectPropertyName).0 ?? "id=\(deviceID)"
            for (selector, scope, label) in Self.deviceProperties(includeVolume: includesVolume) {
                addListener(objectID: deviceID, selector: selector, scope: scope,
                            label: "\(name)(\(deviceID)):\(label)", isDevice: true)
            }
            for stream in HALProber.probeStreams(deviceID, scope: kAudioDevicePropertyScopeOutput) {
                for (selector, label) in [
                    (kAudioStreamPropertyLatency, "StreamLatency"),
                    (kAudioStreamPropertyVirtualFormat, "VirtualFormat"),
                    (kAudioStreamPropertyPhysicalFormat, "PhysicalFormat"),
                    (kAudioStreamPropertyIsActive, "StreamActive"),
                ] {
                    addListener(objectID: stream.streamID, selector: selector, scope: kAudioObjectPropertyScopeGlobal,
                                label: "\(name)(\(deviceID)):Stream(\(stream.streamID)):\(label)", isDevice: true)
                }
            }
        }
    }

    @discardableResult
    public func stop() -> Bool { serialized { stopInternal() } }

    var activeListenerCount: Int { serialized { registeredListeners.filter { $0.generation == generation && (!$0.isDevice || $0.deviceGeneration == deviceGeneration) }.count } }

    @discardableResult
    private func stopInternal() -> Bool {
        isStopped = true
        generation &+= 1
        let removed = removeListeners(devicesOnly: false)
        watchedDeviceIDs = []
        watchesAllDevices = false
        return removed
    }

    @discardableResult
    private func removeListeners(devicesOnly: Bool) -> Bool {
        deviceGeneration &+= 1
        let tokens = registeredListeners.filter { !devicesOnly || $0.isDevice }.map(\.token)
        let removed = listenerRegistry.remove(tokens)
        registeredListeners.removeAll { !listenerRegistry.contains($0.token) }
        if !removed, !isStopped {
            let status = listenerRegistry.removalError(for: tokens) ?? kAudioHardwareIllegalOperationError
            registrationFailures.append(status)
            onEvent(HALEvent(timestampISO8601: formatter.string(from: Date()), source: "Monitor:RegistrationFailed",
                             selector: "listenerRemoval", detail: HALProber.statusString(status)))
        }
        return removed
    }

    private func addListener(objectID: AudioObjectID, selector: AudioObjectPropertySelector,
                             scope: AudioObjectPropertyScope, label: String, isDevice: Bool) {
        let address = HALProber.address(selector, scope: scope)
        guard hasProperty(objectID, address) else {
            if objectID == kAudioObjectSystemObject,
               selector == kAudioHardwarePropertyDevices || selector == kAudioHardwarePropertyDefaultOutputDevice {
                let status = kAudioHardwareUnknownPropertyError
                registrationFailures.append(status)
                onEvent(HALEvent(timestampISO8601: formatter.string(from: Date()), source: "Monitor:RegistrationFailed",
                                 selector: HALProber.fourCC(selector), detail: "Required system route property is unavailable",
                                 objectID: objectID, selectors: [selector]))
            }
            return
        }
        guard !registeredListeners.contains(where: {
            $0.generation == generation && (!$0.isDevice || $0.deviceGeneration == deviceGeneration)
                && $0.objectID == objectID && $0.address.mSelector == selector && $0.address.mScope == scope
        }) else { return }
        let registeredGeneration = generation
        let registeredDeviceGeneration = deviceGeneration
        let block: AudioObjectPropertyListenerBlock = { [weak self] count, addresses in
            guard let self, !self.isStopped, self.generation == registeredGeneration,
                  !isDevice || self.deviceGeneration == registeredDeviceGeneration else { return }
            let selectors = (0..<Int(count)).map { addresses[$0].mSelector }
            let detail: String
            if objectID == AudioObjectID(kAudioObjectSystemObject) {
                let defaultID = HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice)
                let uid = HALProber.getString(defaultID, selector: kAudioDevicePropertyDeviceUID).0 ?? "?"
                detail = "defaultOut=\(defaultID), uid=\(uid)"
            } else if selector == kAudioStreamPropertyLatency {
                let latency = HALProber.getUInt32(objectID, selector: selector).0
                detail = "streamLat=\(latency.map(String.init) ?? "unknown")"
            } else {
                detail = "object=\(objectID)"
            }
            self.onEvent(HALEvent(timestampISO8601: self.formatter.string(from: Date()), source: label,
                                  selector: selectors.map(HALProber.fourCC).joined(separator: ","), detail: detail,
                                  objectID: objectID, selectors: selectors))
            guard !self.isStopped, self.generation == registeredGeneration else { return }
            // Streams and device objects can be replaced without changing the selected device UID.
            if selectors.contains(kAudioHardwarePropertyDevices)
                || selectors.contains(kAudioDevicePropertyStreams)
                || selectors.contains(kAudioDevicePropertyStreamConfiguration) {
                self.removeListeners(devicesOnly: true)
                self.watchDevices()
            }
        }
        let result = listenerRegistry.register(owner: listenerOwner, objectID: objectID, address: address, queue: queue, block: block)
        if let token = result.token, result.status == noErr {
            registeredListeners.append(Registration(objectID: objectID, address: address, token: token, isDevice: isDevice, generation: registeredGeneration, deviceGeneration: registeredDeviceGeneration))
        } else {
            let status = result.status
            registrationFailures.append(status)
            onEvent(HALEvent(timestampISO8601: formatter.string(from: Date()), source: "Monitor:RegistrationFailed",
                             selector: HALProber.fourCC(selector), detail: HALProber.statusString(status),
                             objectID: objectID, selectors: [selector]))
        }
    }
}
