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
    private var generation: UInt64 = 0
    private var deviceGeneration: UInt64 = 0
    private var registrationFailures: [OSStatus] = []
    private var isStopped = true
    private var watchedDeviceIDs: [AudioDeviceID] = []
    private var watchesAllDevices = false
    private var includesVolume = false
    private struct Registration {
        let objectID: AudioObjectID
        var address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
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

    public init(onEvent: @escaping @Sendable (HALEvent) -> Void) {
        self.onEvent = onEvent
        queue.setSpecific(key: queueKey, value: 1)
    }

    deinit { stop() }

    private func serialized<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return body() }
        return queue.sync(execute: body)
    }

    public func start(watchDeviceIDs: [AudioDeviceID] = []) {
        serialized {
            startInternal(deviceIDs: watchDeviceIDs, allDevices: watchDeviceIDs.isEmpty, includeVolume: true)
        }
    }

    @discardableResult
    func startWatchingRoutes(_ deviceIDs: [AudioDeviceID]) -> Bool {
        serialized {
            startInternal(deviceIDs: deviceIDs, allDevices: false, includeVolume: false)
            return registrationFailures.isEmpty
        }
    }

    @discardableResult
    public func startWatchingSystem() -> Bool {
        serialized {
            startInternal(deviceIDs: [], allDevices: false, includeVolume: false)
            return registrationFailures.isEmpty
        }
    }

    private func startInternal(deviceIDs: [AudioDeviceID], allDevices: Bool, includeVolume: Bool) {
        stopInternal()
        registrationFailures = []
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

    public func stop() { serialized { stopInternal() } }

    var activeListenerCount: Int { serialized { registeredListeners.filter { $0.generation == generation && (!$0.isDevice || $0.deviceGeneration == deviceGeneration) }.count } }

    private func stopInternal() {
        isStopped = true
        generation &+= 1
        removeListeners(devicesOnly: false)
        watchedDeviceIDs = []
        watchesAllDevices = false
    }

    private func removeListeners(devicesOnly: Bool) {
        deviceGeneration &+= 1
        var retained: [Registration] = []
        for var registration in registeredListeners {
            if devicesOnly && !registration.isDevice {
                retained.append(registration)
                continue
            }
            let status = AudioObjectRemovePropertyListenerBlock(
                registration.objectID, &registration.address, queue, registration.block)
            // A destroyed HAL object has already discarded its listeners. For other failures,
            // retain the exact block for retry rather than losing the only removal handle.
            if status != noErr && status != kAudioHardwareBadObjectError {
                retained.append(registration)
            }
        }
        registeredListeners = retained
    }

    private func addListener(objectID: AudioObjectID, selector: AudioObjectPropertySelector,
                             scope: AudioObjectPropertyScope, label: String, isDevice: Bool) {
        var address = HALProber.address(selector, scope: scope)
        guard AudioObjectHasProperty(objectID, &address) else { return }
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
        let status = AudioObjectAddPropertyListenerBlock(objectID, &address, queue, block)
        if status == noErr {
            registeredListeners.append(Registration(objectID: objectID, address: address, block: block, isDevice: isDevice, generation: registeredGeneration, deviceGeneration: registeredDeviceGeneration))
        } else {
            registrationFailures.append(status)
            onEvent(HALEvent(timestampISO8601: formatter.string(from: Date()), source: "Monitor:RegistrationFailed",
                             selector: HALProber.fourCC(selector), detail: HALProber.statusString(status),
                             objectID: objectID, selectors: [selector]))
        }
    }
}
