import CoreAudio
import Foundation
import Synchronization

public struct HALEvent: Sendable {
    public let timestampISO8601: String
    public let source: String
    public let selector: String
    public let detail: String
}

/// Read-only CoreAudio HAL property listener for device list, default routes, sample rate, alive/running state, and volume.
public final class HALMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.airsync.hal-monitor")
    private let lock = NSLock()
    private let isStopped = Atomic<Bool>(true)
    private let onEvent: @Sendable (HALEvent) -> Void
    private var registeredListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public init(onEvent: @escaping @Sendable (HALEvent) -> Void) {
        self.onEvent = onEvent
    }

    deinit {
        stop()
    }

    public func start(watchDeviceIDs: [AudioDeviceID] = []) {
        startWatchingSystem()
        let ids = watchDeviceIDs.isEmpty ? HALProber.allDeviceIDs() : watchDeviceIDs
        watchDevices(ids, includeVolume: true)
    }

    func startWatchingRoutes(_ deviceIDs: [AudioDeviceID]) {
        startWatchingSystem()
        // VolumeFollower owns volume and mute during playback.
        watchDevices(deviceIDs, includeVolume: false)
    }

    public func startWatchingSystem() {
        // Always clean up any previous listeners first so rewatch across reconnects never leaks duplicates.
        stop()
        isStopped.store(false, ordering: .releasing)

        let sys = AudioObjectID(kAudioObjectSystemObject)
        let systemSelectors: [(AudioObjectPropertySelector, String)] = [
            (kAudioHardwarePropertyDevices, "DevicesListChanged"),
            (kAudioHardwarePropertyDefaultOutputDevice, "DefaultOutputChanged"),
            (kAudioHardwarePropertyDefaultSystemOutputDevice, "DefaultSystemOutputChanged"),
            (kAudioHardwarePropertyDefaultInputDevice, "DefaultInputChanged"),
        ]
        for (sel, label) in systemSelectors {
            addListener(objectID: sys, selector: sel, scope: kAudioObjectPropertyScopeGlobal, label: "System:\(label)")
        }
    }

    typealias DeviceProperty = (AudioObjectPropertySelector, AudioObjectPropertyScope, String)

    static func deviceProperties(includeVolume: Bool) -> [DeviceProperty] {
        var properties: [DeviceProperty] = [
            (kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, "NominalSampleRate"),
            (kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeOutput, "BufferFrameSize"),
            (kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, "IsAlive"),
            (kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal, "IsRunningSomewhere"),
            (kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeOutput, "StreamConfigOutput"),
            (kAudioDevicePropertyLatency, kAudioDevicePropertyScopeOutput, "DeviceLatency"),
        ]
        if includeVolume {
            properties.append((kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, "VolumeScalar"))
            properties.append((kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput, "Mute"))
        }
        return properties
    }

    private func watchDevices(_ deviceIDs: [AudioDeviceID], includeVolume: Bool) {
        let devSelectors = Self.deviceProperties(includeVolume: includeVolume)
        for devID in deviceIDs {
            let name = HALProber.getString(devID, selector: kAudioObjectPropertyName).0 ?? "id=\(devID)"
            for (sel, scope, label) in devSelectors {
                var addr = HALProber.address(sel, scope: scope)
                if AudioObjectHasProperty(devID, &addr) {
                    addListener(objectID: devID, selector: sel, scope: scope, label: "\(name)(\(devID)):\(label)")
                }
            }
            // Also watch kAudioStreamPropertyLatency on output streams (macOS 27.2 AirPlay adaptively adjusts streamLatency!)
            for stream in HALProber.probeStreams(devID, scope: kAudioDevicePropertyScopeOutput) {
                var latAddr = HALProber.address(kAudioStreamPropertyLatency, scope: kAudioObjectPropertyScopeGlobal)
                if AudioObjectHasProperty(stream.streamID, &latAddr) {
                    addListener(
                        objectID: stream.streamID,
                        selector: kAudioStreamPropertyLatency,
                        scope: kAudioObjectPropertyScopeGlobal,
                        label: "\(name)(\(devID)):Stream(\(stream.streamID)):StreamLatency"
                    )
                }
            }
        }
    }

    public func stop() {
        isStopped.store(true, ordering: .releasing)
        lock.lock()
        let toRemove = registeredListeners
        registeredListeners.removeAll()
        lock.unlock()
        for (objID, var addr, block) in toRemove {
            AudioObjectRemovePropertyListenerBlock(objID, &addr, queue, block)
        }
    }

    private func addListener(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope,
        label: String
    ) {
        var addr = HALProber.address(selector, scope: scope)
        let fmt = formatter
        let callback = onEvent
        let block: AudioObjectPropertyListenerBlock = { [weak self] count, addresses in
            guard let self, !self.isStopped.load(ordering: .acquiring) else { return }
            var selectors: [String] = []
            for i in 0..<Int(count) {
                selectors.append(HALProber.fourCC(addresses[i].mSelector))
            }
            let detail: String
            if objectID == AudioObjectID(kAudioObjectSystemObject) {
                let defOut = HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice)
                let defName = HALProber.getString(defOut, selector: kAudioObjectPropertyName).0 ?? "?"
                let defUID = HALProber.getString(defOut, selector: kAudioDevicePropertyDeviceUID).0 ?? "?"
                detail = "defaultOut=\(defOut) (\(defName), uid=\(defUID)), totalDevices=\(HALProber.allDeviceIDs().count)"
            } else if label.contains(":StreamLatency") {
                let slat = HALProber.getUInt32(objectID, selector: kAudioStreamPropertyLatency).0 ?? 0
                detail = "streamLat=\(slat)"
            } else {
                let sr = HALProber.getFloat64(objectID, selector: kAudioDevicePropertyNominalSampleRate).0 ?? 0
                let alive = HALProber.getUInt32(objectID, selector: kAudioDevicePropertyDeviceIsAlive).0 ?? 0
                let running = HALProber.getUInt32(objectID, selector: kAudioDevicePropertyDeviceIsRunningSomewhere).0 ?? 0
                let streams = HALProber.probeStreams(objectID, scope: kAudioDevicePropertyScopeOutput)
                let slat = HALProber.primaryOutputStreamLatency(from: streams) ?? 0
                let vol = HALProber.getFloat32(objectID, selector: kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: 0).0
                detail = "sr=\(Int(sr)) alive=\(alive) running=\(running) streamLat=\(slat) vol=\(vol.map { String(format: "%.3f", $0) } ?? "nil")"
            }
            guard !self.isStopped.load(ordering: .acquiring) else { return }
            callback(HALEvent(
                timestampISO8601: fmt.string(from: Date()),
                source: label,
                selector: selectors.joined(separator: ","),
                detail: detail
            ))
        }
        let status = AudioObjectAddPropertyListenerBlock(objectID, &addr, queue, block)
        if status == noErr {
            lock.lock()
            registeredListeners.append((objectID, addr, block))
            lock.unlock()
        }
    }
}
