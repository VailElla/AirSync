import CoreAudio
import Foundation

public struct PropertyAccessReport: Codable, Sendable, Equatable {
    public let name: String
    public let scope: String
    public let hasProperty: Bool
    public let getStatus: Int32
    public let isSettable: Bool?
    public let settableStatus: Int32

    public init(
        name: String,
        scope: String,
        hasProperty: Bool,
        getStatus: Int32,
        isSettable: Bool?,
        settableStatus: Int32
    ) {
        self.name = name
        self.scope = scope
        self.hasProperty = hasProperty
        self.getStatus = getStatus
        self.isSettable = isSettable
        self.settableStatus = settableStatus
    }
}

public struct ASBDInfo: Codable, Sendable, Equatable {
    public let sampleRate: Double
    public let formatID: String
    public let formatFlags: UInt32
    public let bytesPerPacket: UInt32
    public let framesPerPacket: UInt32
    public let bytesPerFrame: UInt32
    public let channelsPerFrame: UInt32
    public let bitsPerChannel: UInt32
    public let isFloat: Bool
    public let isNonInterleaved: Bool

    public init(from asbd: AudioStreamBasicDescription) {
        self.sampleRate = asbd.mSampleRate
        self.formatID = HALProber.fourCC(asbd.mFormatID)
        self.formatFlags = asbd.mFormatFlags
        self.bytesPerPacket = asbd.mBytesPerPacket
        self.framesPerPacket = asbd.mFramesPerPacket
        self.bytesPerFrame = asbd.mBytesPerFrame
        self.channelsPerFrame = asbd.mChannelsPerFrame
        self.bitsPerChannel = asbd.mBitsPerChannel
        self.isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        self.isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
    }
}

public struct HALStreamInfo: Codable, Sendable, Equatable {
    public let streamID: UInt32
    public let direction: String // "output" or "input"
    public let isActive: Bool?
    public let startingChannel: UInt32?
    public let terminalType: String?
    public let streamLatencyFrames: UInt32?
    public let virtualFormat: ASBDInfo?
    public let physicalFormat: ASBDInfo?

    public init(
        streamID: UInt32,
        direction: String,
        isActive: Bool?,
        startingChannel: UInt32?,
        terminalType: String?,
        streamLatencyFrames: UInt32?,
        virtualFormat: ASBDInfo?,
        physicalFormat: ASBDInfo?
    ) {
        self.streamID = streamID
        self.direction = direction
        self.isActive = isActive
        self.startingChannel = startingChannel
        self.terminalType = terminalType
        self.streamLatencyFrames = streamLatencyFrames
        self.virtualFormat = virtualFormat
        self.physicalFormat = physicalFormat
    }
}

public struct HALDeviceInfo: Codable, Sendable, Equatable {
    public let objectID: UInt32
    public let uid: String
    public let name: String
    public let manufacturer: String
    public let modelUID: String?
    public let transportType: String
    public let transportRaw: UInt32
    public let isAlive: Bool
    public let isHidden: Bool?
    public let isRunningSomewhere: Bool
    public let isDefaultOutput: Bool
    public let isDefaultSystemOutput: Bool
    public let isDefaultInput: Bool
    public let inputChannels: Int
    public let outputChannels: Int
    public let outputBufferLayouts: [Int]
    public let nominalSampleRate: Double
    public let availableSampleRates: [Double]
    public let bufferFrameSizeOutput: UInt32?
    public let bufferFrameSizeMin: Double?
    public let bufferFrameSizeMax: Double?
    public let deviceLatencyOutput: UInt32?
    public let safetyOffsetOutput: UInt32?
    public let primaryOutputStreamLatency: UInt32?
    public let clockDomain: UInt32?
    public let clockSource: UInt32?
    public let volumeScalarMain: Float32?
    public let volumeScalarCh1: Float32?
    public let volumeScalarCh2: Float32?
    public let volumeSettableMain: Bool?
    public let volumeSettableCh1: Bool?
    public let isMutedMain: Bool?
    public let streamsOutput: [HALStreamInfo]
    public let streamsInput: [HALStreamInfo]
    public let propertyAccess: [PropertyAccessReport]

    /// Reported latency breakdown (milliseconds), kept explicit so caller never conflates components.
    public var deviceLatencyMs: Double {
        guard nominalSampleRate > 0 else { return 0 }
        return Double(deviceLatencyOutput ?? 0) / nominalSampleRate * 1000.0
    }

    public var safetyOffsetMs: Double {
        guard nominalSampleRate > 0 else { return 0 }
        return Double(safetyOffsetOutput ?? 0) / nominalSampleRate * 1000.0
    }

    public var streamLatencyMs: Double {
        guard nominalSampleRate > 0 else { return 0 }
        return Double(primaryOutputStreamLatency ?? 0) / nominalSampleRate * 1000.0
    }

    public var bufferDurationMs: Double {
        guard nominalSampleRate > 0 else { return 0 }
        return Double(bufferFrameSizeOutput ?? 0) / nominalSampleRate * 1000.0
    }

    /// Heuristic classification of macOS 27 AirPlay engine based on HAL signature.
    /// Does NOT claim acoustic proof; must be cross-checked acoustically.
    public var inferredAirPlayEngine: String? {
        guard transportRaw == kAudioDeviceTransportTypeAirPlay else { return nil }
        guard nominalSampleRate.isFinite, nominalSampleRate > 0, nominalSampleRate < 1_000_000 else { return "unconfirmed (invalid sample rate)" }
        let sr = Int(nominalSampleRate.rounded())
        let slat = primaryOutputStreamLatency ?? 0
        if sr == 48000 && slat > 0 && slat <= 24000 {
            return "likely_macos27_buffered_low_latency (\(slat)f @ \(sr)Hz = \(String(format: "%.1f", streamLatencyMs))ms)"
        } else if sr == 44100 && slat >= 70000 {
            return "likely_legacy_hla_realtime (\(slat)f @ \(sr)Hz = \(String(format: "%.1f", streamLatencyMs))ms)"
        } else {
            return "unconfirmed (\(slat)f @ \(sr)Hz)"
        }
    }
}

public struct HALSnapshot: Codable, Sendable {
    public let timestampISO8601: String
    public let defaultOutputDeviceID: UInt32
    public let defaultSystemOutputDeviceID: UInt32
    public let defaultInputDeviceID: UInt32
    public let devices: [HALDeviceInfo]
}

public enum HALProber {
    public static func fourCC(_ value: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ]
        if bytes.allSatisfy({ $0 >= 32 && $0 <= 126 }) {
            return String(bytes: bytes, encoding: .ascii) ?? String(format: "0x%08X", value)
        }
        return String(format: "0x%08X", value)
    }

    public static func statusString(_ status: OSStatus) -> String {
        if status == noErr { return "noErr(0)" }
        let cc = fourCC(UInt32(bitPattern: status))
        return "\(status)('\(cc)')"
    }

    public static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    public static func getDeviceID(forSystemSelector selector: AudioObjectPropertySelector) -> AudioDeviceID {
        var addr = address(selector)
        var devID: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID)
        return status == noErr ? devID : kAudioObjectUnknown
    }

    public static func setDefaultOutputDevice(_ deviceID: AudioDeviceID) -> OSStatus {
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        var dev = deviceID
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, size, &dev)
    }

    public static func allDeviceIDs() -> [AudioDeviceID] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        guard size <= 1_048_576, Int(size) % MemoryLayout<AudioDeviceID>.stride == 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }
        let actualCount = min(count, Int(size) / MemoryLayout<AudioDeviceID>.size)
        return Array(ids.prefix(actualCount))
    }

    public static func getString(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> (String?, OSStatus) {
        var addr = address(selector, scope: scope)
        guard AudioObjectHasProperty(objectID, &addr) else { return (nil, kAudioHardwareUnknownPropertyError) }
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let str = cfStr?.takeRetainedValue() as String? else {
            return (nil, status)
        }
        return (str, noErr)
    }

    public static func getUInt32(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> (UInt32?, OSStatus) {
        var addr = address(selector, scope: scope, element: element)
        guard AudioObjectHasProperty(objectID, &addr) else { return (nil, kAudioHardwareUnknownPropertyError) }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &value)
        return status == noErr ? (value, noErr) : (nil, status)
    }

    public static func getFloat32(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> (Float32?, OSStatus) {
        var addr = address(selector, scope: scope, element: element)
        guard AudioObjectHasProperty(objectID, &addr) else { return (nil, kAudioHardwareUnknownPropertyError) }
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &value)
        return status == noErr ? (value, noErr) : (nil, status)
    }

    public static func getFloat64(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> (Double?, OSStatus) {
        var addr = address(selector, scope: scope)
        guard AudioObjectHasProperty(objectID, &addr) else { return (nil, kAudioHardwareUnknownPropertyError) }
        var value: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &value)
        return status == noErr ? (value, noErr) : (nil, status)
    }

    public static func isSettable(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> (Bool?, OSStatus) {
        var addr = address(selector, scope: scope, element: element)
        guard AudioObjectHasProperty(objectID, &addr) else { return (nil, kAudioHardwareUnknownPropertyError) }
        var settable: DarwinBoolean = false
        let status = AudioObjectIsPropertySettable(objectID, &addr, &settable)
        return status == noErr ? (settable.boolValue, noErr) : (nil, status)
    }

    public static func channelCounts(
        _ deviceID: AudioDeviceID,
        scope: AudioObjectPropertyScope
    ) -> (total: Int, buffers: [Int]) {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr,
              Int(size) >= MemoryLayout<UInt32>.size, size <= 1_048_576 else {
            return (0, [])
        }
        let allocatedSize = size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, raw) == noErr else {
            return (0, [])
        }
        guard size <= allocatedSize, Int(size) >= MemoryLayout<UInt32>.size else { return (0, []) }
        let numberOfBuffers = Int(raw.load(as: UInt32.self))
        let headerSize = MemoryLayout<AudioBufferList>.size - MemoryLayout<AudioBuffer>.size
        guard numberOfBuffers > 0, Int(size) >= headerSize,
              numberOfBuffers <= (Int(size) - headerSize) / MemoryLayout<AudioBuffer>.stride else { return (0, []) }
        let ablPtr = raw.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let counts = buffers.map { Int($0.mNumberChannels) }
        return (counts.reduce(0, +), counts)
    }

    private static func availableSampleRateRanges(_ deviceID: AudioDeviceID) -> [AudioValueRange] {
        var addr = address(kAudioDevicePropertyAvailableNominalSampleRates)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        guard size <= 1_048_576, Int(size) % MemoryLayout<AudioValueRange>.stride == 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioValueRange>.stride
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: count)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &ranges) == noErr else {
            return []
        }
        let actualCount = min(count, Int(size) / MemoryLayout<AudioValueRange>.stride)
        return Array(ranges.prefix(actualCount))
    }

    public static func availableSampleRates(_ deviceID: AudioDeviceID) -> [Double] {
        let rates = availableSampleRateRanges(deviceID).flatMap { [$0.mMinimum, $0.mMaximum] }
        return Array(Set(rates.filter { $0.isFinite && $0 > 0 })).sorted()
    }

    static func sampleRate(_ rate: Double, isSupportedBy ranges: [AudioValueRange]) -> Bool {
        guard rate.isFinite, rate > 0 else { return false }
        return ranges.isEmpty || ranges.contains {
            $0.mMinimum.isFinite && $0.mMaximum.isFinite
                && rate >= $0.mMinimum - 1 && rate <= $0.mMaximum + 1
        }
    }

    public static func bufferFrameSizeRange(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> (Double?, Double?) {
        var addr = address(kAudioDevicePropertyBufferFrameSizeRange, scope: scope)
        guard AudioObjectHasProperty(deviceID, &addr) else { return (nil, nil) }
        var range = AudioValueRange()
        var size = UInt32(MemoryLayout<AudioValueRange>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &range) == noErr else {
            return (nil, nil)
        }
        return (range.mMinimum, range.mMaximum)
    }

    public static func probeStreams(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> [HALStreamInfo] {
        var addr = address(kAudioDevicePropertyStreams, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        guard size <= 1_048_576, Int(size) % MemoryLayout<AudioStreamID>.stride == 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioStreamID>.size
        var streamIDs = [AudioStreamID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &streamIDs) == noErr else {
            return []
        }
        let actualCount = min(count, Int(size) / MemoryLayout<AudioStreamID>.size)
        let dirLabel = (scope == kAudioDevicePropertyScopeOutput) ? "output" : "input"
        return streamIDs.prefix(actualCount).map { sid in
            let active = getUInt32(sid, selector: kAudioStreamPropertyIsActive).0.map { $0 != 0 }
            let startCh = getUInt32(sid, selector: kAudioStreamPropertyStartingChannel).0
            let term = getUInt32(sid, selector: kAudioStreamPropertyTerminalType).0.map { fourCC($0) }
            let lat = getUInt32(sid, selector: kAudioStreamPropertyLatency).0
            let vFmt = getASBD(sid, selector: kAudioStreamPropertyVirtualFormat)
            let pFmt = getASBD(sid, selector: kAudioStreamPropertyPhysicalFormat)
            return HALStreamInfo(
                streamID: sid,
                direction: dirLabel,
                isActive: active,
                startingChannel: startCh,
                terminalType: term,
                streamLatencyFrames: lat,
                virtualFormat: vFmt,
                physicalFormat: pFmt
            )
        }
    }

    public static func getASBD(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> ASBDInfo? {
        var addr = address(selector)
        guard AudioObjectHasProperty(objectID, &addr) else { return nil }
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(objectID, &addr, 0, nil, &size, &asbd) == noErr else {
            return nil
        }
        return ASBDInfo(from: asbd)
    }

    public static func probePropertyAccess(_ deviceID: AudioDeviceID) -> [PropertyAccessReport] {
        let probes: [(String, AudioObjectPropertySelector, AudioObjectPropertyScope, String)] = [
            ("NominalSampleRate", kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, "global"),
            ("BufferFrameSize", kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, "global"),
            ("Latency", kAudioDevicePropertyLatency, kAudioDevicePropertyScopeOutput, "output"),
            ("SafetyOffset", kAudioDevicePropertySafetyOffset, kAudioDevicePropertyScopeOutput, "output"),
            ("ClockDomain", kAudioDevicePropertyClockDomain, kAudioObjectPropertyScopeGlobal, "global"),
            ("VolumeScalar(main)", kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput, "output"),
            ("Mute(main)", kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput, "output"),
            ("HogMode", kAudioDevicePropertyHogMode, kAudioObjectPropertyScopeGlobal, "global"),
        ]
        return probes.map { (name, sel, scope, scopeStr) in
            var addr = address(sel, scope: scope)
            let has = AudioObjectHasProperty(deviceID, &addr)
            if !has {
                return PropertyAccessReport(
                    name: name,
                    scope: scopeStr,
                    hasProperty: false,
                    getStatus: kAudioHardwareUnknownPropertyError,
                    isSettable: nil,
                    settableStatus: kAudioHardwareUnknownPropertyError
                )
            }
            var size: UInt32 = 0
            let getSt = AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size)
            let (settable, setSt) = isSettable(deviceID, selector: sel, scope: scope)
            return PropertyAccessReport(
                name: name,
                scope: scopeStr,
                hasProperty: true,
                getStatus: getSt,
                isSettable: settable,
                settableStatus: setSt
            )
        }
    }

    public static func probeDevice(_ deviceID: AudioDeviceID, defaults: (out: AudioDeviceID, sysOut: AudioDeviceID, input: AudioDeviceID)) -> HALDeviceInfo {
        probeDevice(deviceID, defaults: defaults, output: channelCounts(deviceID, scope: kAudioDevicePropertyScopeOutput))
    }

    private static func probeDevice(_ deviceID: AudioDeviceID,
                                    defaults: (out: AudioDeviceID, sysOut: AudioDeviceID, input: AudioDeviceID),
                                    output outCh: (total: Int, buffers: [Int])) -> HALDeviceInfo {
        let uid = getString(deviceID, selector: kAudioDevicePropertyDeviceUID).0 ?? "<unknown>"
        let name = getString(deviceID, selector: kAudioObjectPropertyName).0 ?? "<unknown>"
        let mfg = getString(deviceID, selector: kAudioObjectPropertyManufacturer).0 ?? "<unknown>"
        let model = getString(deviceID, selector: kAudioDevicePropertyModelUID).0
        let transportRaw = getUInt32(deviceID, selector: kAudioDevicePropertyTransportType).0 ?? 0
        let alive = (getUInt32(deviceID, selector: kAudioDevicePropertyDeviceIsAlive).0 ?? 0) != 0
        let hidden = getUInt32(deviceID, selector: kAudioDevicePropertyIsHidden).0.map { $0 != 0 }
        let running = (getUInt32(deviceID, selector: kAudioDevicePropertyDeviceIsRunningSomewhere).0 ?? 0) != 0
        let inCh = channelCounts(deviceID, scope: kAudioDevicePropertyScopeInput)
        let sr = getFloat64(deviceID, selector: kAudioDevicePropertyNominalSampleRate).0 ?? 0
        let availSR = availableSampleRates(deviceID)
        let bfs = getUInt32(deviceID, selector: kAudioDevicePropertyBufferFrameSize, scope: kAudioObjectPropertyScopeGlobal).0
        let (bfsMin, bfsMax) = bufferFrameSizeRange(deviceID, scope: kAudioObjectPropertyScopeGlobal)
        let lat = getUInt32(deviceID, selector: kAudioDevicePropertyLatency, scope: kAudioDevicePropertyScopeOutput).0
        let safe = getUInt32(deviceID, selector: kAudioDevicePropertySafetyOffset, scope: kAudioDevicePropertyScopeOutput).0
        let clockDom = getUInt32(deviceID, selector: kAudioDevicePropertyClockDomain).0
        let clockSrc = getUInt32(deviceID, selector: kAudioDevicePropertyClockSource).0
        let volMain = getFloat32(deviceID, selector: kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: 0).0
        let volCh1 = getFloat32(deviceID, selector: kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: 1).0
        let volCh2 = getFloat32(deviceID, selector: kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: 2).0
        let volSetMain = isSettable(deviceID, selector: kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: 0).0
        let volSetCh1 = isSettable(deviceID, selector: kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: 1).0
        let muteMain = getUInt32(deviceID, selector: kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: 0).0.map { $0 != 0 }
        let outStreams = probeStreams(deviceID, scope: kAudioDevicePropertyScopeOutput)
        let inStreams = probeStreams(deviceID, scope: kAudioDevicePropertyScopeInput)
        let primaryStreamLat = primaryOutputStreamLatency(from: outStreams)
        let access = probePropertyAccess(deviceID)

        return HALDeviceInfo(
            objectID: deviceID,
            uid: uid,
            name: name,
            manufacturer: mfg,
            modelUID: model,
            transportType: fourCC(transportRaw),
            transportRaw: transportRaw,
            isAlive: alive,
            isHidden: hidden,
            isRunningSomewhere: running,
            isDefaultOutput: deviceID == defaults.out,
            isDefaultSystemOutput: deviceID == defaults.sysOut,
            isDefaultInput: deviceID == defaults.input,
            inputChannels: inCh.total,
            outputChannels: outCh.total,
            outputBufferLayouts: outCh.buffers,
            nominalSampleRate: sr,
            availableSampleRates: availSR,
            bufferFrameSizeOutput: bfs,
            bufferFrameSizeMin: bfsMin,
            bufferFrameSizeMax: bfsMax,
            deviceLatencyOutput: lat,
            safetyOffsetOutput: safe,
            primaryOutputStreamLatency: primaryStreamLat,
            clockDomain: clockDom,
            clockSource: clockSrc,
            volumeScalarMain: volMain,
            volumeScalarCh1: volCh1,
            volumeScalarCh2: volCh2,
            volumeSettableMain: volSetMain,
            volumeSettableCh1: volSetCh1,
            isMutedMain: muteMain,
            streamsOutput: outStreams,
            streamsInput: inStreams,
            propertyAccess: access
        )
    }

    public static func snapshot(outputsOnly: Bool = false) -> HALSnapshot {
        let defOut = getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice)
        let defSysOut = getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultSystemOutputDevice)
        let defIn = getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultInputDevice)
        let defaults = (defOut, defSysOut, defIn)
        let infos = allDeviceIDs().compactMap { device -> HALDeviceInfo? in
            let output = channelCounts(device, scope: kAudioDevicePropertyScopeOutput)
            guard !outputsOnly || output.total > 0 else { return nil }
            return probeDevice(device, defaults: defaults, output: output)
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return HALSnapshot(
            timestampISO8601: formatter.string(from: Date()),
            defaultOutputDeviceID: defOut,
            defaultSystemOutputDeviceID: defSysOut,
            defaultInputDeviceID: defIn,
            devices: infos
        )
    }

    public static func findDevice(uid: String) -> AudioDeviceID? {
        guard !uid.isEmpty else { return nil }
        let matches = allDeviceIDs().filter { getString($0, selector: kAudioDevicePropertyDeviceUID).0 == uid }
        return matches.count == 1 ? matches[0] : nil
    }

    public static func primaryOutputStreamLatency(from streams: [HALStreamInfo]) -> UInt32? {
        streams.first(where: { $0.isActive == true })?.streamLatencyFrames
            ?? streams.first?.streamLatencyFrames
    }

    public static func primaryOutputStreamLatency(_ deviceID: AudioDeviceID) -> UInt32? {
        primaryOutputStreamLatency(from: probeStreams(deviceID, scope: kAudioDevicePropertyScopeOutput))
    }

    public static func setNominalSampleRate(_ deviceID: AudioDeviceID, rate: Double) -> OSStatus {
        guard rate > 0, rate.isFinite else { return kAudioHardwareIllegalOperationError }
        let supported = availableSampleRateRanges(deviceID)
        guard sampleRate(rate, isSupportedBy: supported) else {
            return kAudioDeviceUnsupportedFormatError
        }
        var addr = address(kAudioDevicePropertyNominalSampleRate)
        var settable: DarwinBoolean = false
        let checkSt = AudioObjectIsPropertySettable(deviceID, &addr, &settable)
        guard checkSt == noErr, settable.boolValue else {
            return checkSt == noErr ? kAudioHardwareUnsupportedOperationError : checkSt
        }
        var sr = Float64(rate)
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<Float64>.size), &sr)
    }

    public static func isLiveOutputDevice(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != kAudioObjectUnknown else { return false }
        let alive = (getUInt32(deviceID, selector: kAudioDevicePropertyDeviceIsAlive).0 ?? 0) != 0
        guard alive else { return false }
        return channelCounts(deviceID, scope: kAudioDevicePropertyScopeOutput).total > 0
    }

    public static func findLiveOutputDevice(uid: String) -> AudioDeviceID? {
        guard !uid.isEmpty else { return nil }
        let matches = allDeviceIDs().filter {
            getString($0, selector: kAudioDevicePropertyDeviceUID).0 == uid && isLiveOutputDevice($0)
        }
        return matches.count == 1 ? matches[0] : nil
    }

    public static func findFirstDevice(transport: UInt32, outputsOnly: Bool = true) -> AudioDeviceID? {
        for devID in allDeviceIDs() {
            let t = getUInt32(devID, selector: kAudioDevicePropertyTransportType).0 ?? 0
            if t == transport {
                if !outputsOnly || channelCounts(devID, scope: kAudioDevicePropertyScopeOutput).total > 0 {
                    return devID
                }
            }
        }
        return nil
    }

    public static func findFirstLiveOutputDevice(transport: UInt32) -> AudioDeviceID? {
        for devID in allDeviceIDs() {
            let t = getUInt32(devID, selector: kAudioDevicePropertyTransportType).0 ?? 0
            if t == transport && isLiveOutputDevice(devID) {
                return devID
            }
        }
        return nil
    }

    public struct HALProcessInfo: Codable, Sendable, Equatable {
        public let objectID: UInt32
        public let pid: Int32
        public let bundleID: String
        public let isRunning: Bool
        public let isRunningOutput: Bool
    }

    public static func audioProcesses() -> [HALProcessInfo] {
        var addr = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        guard size <= 1_048_576, Int(size) % MemoryLayout<AudioObjectID>.stride == 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }
        let actualCount = min(count, Int(size) / MemoryLayout<AudioObjectID>.size)
        return ids.prefix(actualCount).map { objID in
            var pidAddr = address(kAudioProcessPropertyPID)
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            _ = AudioObjectGetPropertyData(objID, &pidAddr, 0, nil, &pidSize, &pid)
            let bundle = getString(objID, selector: kAudioProcessPropertyBundleID).0 ?? ""
            let running = (getUInt32(objID, selector: kAudioProcessPropertyIsRunning).0 ?? 0) != 0
            let runningOut = (getUInt32(objID, selector: kAudioProcessPropertyIsRunningOutput).0 ?? 0) != 0
            return HALProcessInfo(
                objectID: objID,
                pid: pid,
                bundleID: bundle,
                isRunning: running,
                isRunningOutput: runningOut
            )
        }
    }

    public static func processObjectID(forPID pid: pid_t) -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var inPID = pid
        var outObj = AudioObjectID(kAudioObjectUnknown)
        var outSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            UInt32(MemoryLayout<pid_t>.size),
            &inPID,
            &outSize,
            &outObj
        )
        if status == noErr, outObj != kAudioObjectUnknown {
            return outObj
        }
        return audioProcesses().first(where: { $0.pid == pid })?.objectID
    }
}
