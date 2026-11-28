import AudioToolbox
import CoreAudio
import Foundation

public struct P1TapProbeResult: Codable, Sendable {
    public let mode: String
    public let backingSubDeviceUID: String?
    public let muteBehavior: String
    public let selfProcessObjectID: UInt32?
    public let tapCreateStatus: Int32
    public let tapCreateStatusString: String
    public let tapFormat: ASBDInfo?
    public let aggCreateStatus: Int32?
    public let aggCreateStatusString: String?
    public let ioProcStartStatus: Int32?
    public let ioProcStartStatusString: String?
    public let callbacks: Int
    public let nonSilentCallbacks: Int
    public let peakAbsSample: Float
    public let rmsDBFS: Double
    public let inputBufferCount: Int
    public let inputChannelsFirstBuffer: Int
    public let outputBufferCount: Int
    public let airplayBeforeSR: Double
    public let airplayBeforeStreamLat: UInt32
    public let airplayDuringSR: Double
    public let airplayDuringStreamLat: UInt32
    public let airplayDuringRunning: Bool
    public let suspectedTCCDenied: Bool
    public let notes: String
    public var failures: [String] = []
}

private final class TapProbeState: @unchecked Sendable {
    let lock = NSLock()
    let gate = DiagnosticCaptureGate()
    var invalidSamples = false
    var callbacks = 0
    var nonSilentCallbacks = 0
    var peakAbs: Float = 0
    var sumSquares: Double = 0
    var sampleCount: Int = 0
    var inputBufferCount = 0
    var inputChannelsFirst = 0
    var outputBufferCount = 0
}

private func tapProbeIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inClientData else { return noErr }
    let state = Unmanaged<TapProbeState>.fromOpaque(inClientData).takeUnretainedValue()

    // Ensure output buffers stay silent during read-only probe
    let outABL = UnsafeMutableAudioBufferListPointer(outOutputData)
    for b in outABL {
        if let p = b.mData {
            memset(p, 0, Int(b.mDataByteSize))
        }
    }

    guard state.gate.enter() else { return noErr }
    defer { state.gate.leave() }

    let inABL = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
    var localPeak: Float = 0
    var localSumSq: Double = 0
    var localCount = 0
    var invalidSamples = false

    for b in inABL {
        guard let mData = b.mData, b.mDataByteSize > 0 else { continue }
        if b.mDataByteSize % 4 != 0 || b.mNumberChannels == 0 { invalidSamples = true; continue }
        let n = Int(b.mDataByteSize) / MemoryLayout<Float>.size
        let samples = mData.assumingMemoryBound(to: Float.self)
        for i in 0..<n {
            let v = samples[i]
            guard v.isFinite else { invalidSamples = true; continue }
            let av = abs(v)
            if av > localPeak { localPeak = av }
            localSumSq += Double(v) * Double(v)
        }
        localCount += n
    }

    state.lock.lock()
    state.invalidSamples = state.invalidSamples || invalidSamples
    state.callbacks += 1
    if localPeak > 1e-6 {
        state.nonSilentCallbacks += 1
    }
    if localPeak > state.peakAbs {
        state.peakAbs = localPeak
    }
    state.sumSquares += localSumSq
    state.sampleCount += localCount
    state.inputBufferCount = inABL.count
    state.inputChannelsFirst = Int(inABL.first?.mNumberChannels ?? 0)
    state.outputBufferCount = outABL.count
    state.lock.unlock()

    return noErr
}

public enum TapProber {
    private static func readAirPlayQuick(_ uid: String) -> (sr: Double, slat: UInt32, running: Bool) {
        guard let id = HALProber.findDevice(uid: uid) else { return (0, 0, false) }
        let sr = HALProber.getFloat64(id, selector: kAudioDevicePropertyNominalSampleRate).0 ?? 0
        let slat = HALProber.probeStreams(id, scope: kAudioDevicePropertyScopeOutput).first?.streamLatencyFrames ?? 0
        let running = (HALProber.getUInt32(id, selector: kAudioDevicePropertyDeviceIsRunningSomewhere).0 ?? 0) != 0
        return (sr, slat, running)
    }

    /// Captures the explicit AirPlay HAL endpoint by default. The opt-in global
    /// experiment remains available for comparing alert/mixdown behavior.
    public static func probeTap(
        mode: String,
        backingSubDeviceUID: String?,
        airplayUID: String,
        durationSeconds: Double = 2.0,
        globalCapture: Bool = false
    ) throws -> P1TapProbeResult {
        try DiagnosticProbeSupport.requireWorkerThread()
        try DiagnosticProbeSupport.validateDuration(durationSeconds)
        guard HALProber.findLiveOutputDevice(uid: airplayUID) != nil else {
            throw DiagnosticProbeError.unavailable("Selected AirPlay HAL endpoint is unavailable")
        }
        if let uid = backingSubDeviceUID, HALProber.findLiveOutputDevice(uid: uid) == nil {
            throw DiagnosticProbeError.unavailable("Backing output endpoint is unavailable: \(uid)")
        }
        let before = readAirPlayQuick(airplayUID)
        let myProcID = HALProber.processObjectID(forPID: getpid())
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: myProcID.map { [$0] } ?? [])
        desc.name = "AirSync Tap Probe"
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.isMixdown = globalCapture
        if !globalCapture { desc.deviceUID = airplayUID; desc.stream = 0 }
        desc.muteBehavior = .unmuted

        var tapID = AudioObjectID(kAudioObjectUnknown)
        var aggID = AudioObjectID(kAudioObjectUnknown)
        var procID: AudioDeviceIOProcID?
        var lease: DiagnosticCallbackLease<TapProbeState>?
        let state = TapProbeState()
        var failures: [String] = []
        var quiescent = true
        var cleanedUp = false
        func cleanup() {
            guard !cleanedUp else { return }
            cleanedUp = true
            quiescent = state.gate.deactivateAndWait()
            let ioStatus = DiagnosticProbeSupport.destroyIOProc(device: aggID, proc: procID)
            lease?.finish(unregistered: ioStatus == noErr && quiescent)
            if ioStatus != noErr { failures.append("IOProc cleanup failed: \(HALProber.statusString(ioStatus)); inactive context retained") }
            if !quiescent { failures.append("Tap callback did not drain within one second; context retained") }
            if aggID != kAudioObjectUnknown {
                let status = AudioHardwareDestroyAggregateDevice(aggID)
                if !DiagnosticProbeSupport.resourceIsGone(status) { failures.append("Aggregate cleanup failed: \(HALProber.statusString(status))") }
            }
            if tapID != kAudioObjectUnknown {
                let status = AudioHardwareDestroyProcessTap(tapID)
                if !DiagnosticProbeSupport.resourceIsGone(status) { failures.append("Tap cleanup failed: \(HALProber.statusString(status))") }
            }
        }
        defer { cleanup() }

        let tapStatus = AudioHardwareCreateProcessTap(desc, &tapID)
        var tapFormat: ASBDInfo?
        var aggregateStatus: OSStatus?
        var startStatus: OSStatus?
        var during = before
        var aggregateInfo: HALDeviceInfo?
        if tapStatus == noErr, tapID != kAudioObjectUnknown {
            tapFormat = HALProber.getASBD(tapID, selector: kAudioTapPropertyFormat)
            if tapFormat.map(DiagnosticProbeSupport.supportsFloatIO) == true {
                var aggregateDescription: [String: Any] = [
                    kAudioAggregateDeviceNameKey as String: "AirSync Tap Probe Agg",
                    kAudioAggregateDeviceUIDKey as String: "com.airsync.probe.tap.\(UUID().uuidString)",
                    kAudioAggregateDeviceIsPrivateKey as String: true,
                    kAudioAggregateDeviceIsStackedKey as String: false,
                    kAudioAggregateDeviceTapAutoStartKey as String: true,
                    kAudioAggregateDeviceTapListKey as String: [[
                        kAudioSubTapUIDKey as String: desc.uuid.uuidString,
                        kAudioSubTapDriftCompensationKey as String: true,
                    ]],
                ]
                if let uid = backingSubDeviceUID {
                    aggregateDescription[kAudioAggregateDeviceMainSubDeviceKey as String] = uid
                    aggregateDescription[kAudioAggregateDeviceSubDeviceListKey as String] = [[kAudioSubDeviceUIDKey as String: uid]]
                }
                aggregateStatus = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggID)
                if aggregateStatus == noErr, aggID != kAudioObjectUnknown {
                    Thread.sleep(forTimeInterval: 0.15)
                    let info = HALProber.probeDevice(aggID, defaults: (0, 0, 0))
                    aggregateInfo = info
                    if !info.streamsInput.isEmpty && info.streamsInput.allSatisfy({ $0.virtualFormat.map(DiagnosticProbeSupport.supportsFloatIO) == true }) {
                        lease = DiagnosticCallbackLease(state)
                        startStatus = AudioDeviceCreateIOProcID(aggID, tapProbeIOProc, lease!.pointer, &procID)
                        if startStatus == noErr, let procID {
                            startStatus = AudioDeviceStart(aggID, procID)
                            if startStatus == noErr {
                                Thread.sleep(forTimeInterval: durationSeconds)
                                during = readAirPlayQuick(airplayUID)
                                let after = HALProber.probeDevice(aggID, defaults: (0, 0, 0))
                                if after.streamsInput != info.streamsInput { failures.append("Tap input format changed during capture") }
                            } else { failures.append("AudioDeviceStart failed") }
                        } else { failures.append("AudioDeviceCreateIOProcID failed or returned no IOProc") }
                    } else { failures.append("Aggregate input must expose native Float32 PCM") }
                } else { failures.append("AudioHardwareCreateAggregateDevice failed or returned no device") }
            } else { failures.append("Process Tap must expose native Float32 PCM") }
        } else { failures.append("AudioHardwareCreateProcessTap failed or returned no tap") }
        cleanup()

        var callbacks = 0, nonSilent = 0, inputBuffers = 0, inputChannels = 0, outputBuffers = 0
        var peak: Float = 0
        var dbfs = -120.0
        if quiescent {
            state.lock.lock()
            callbacks = state.callbacks; nonSilent = state.nonSilentCallbacks
            inputBuffers = state.inputBufferCount; inputChannels = state.inputChannelsFirst
            outputBuffers = state.outputBufferCount; peak = state.peakAbs
            let rms = state.sampleCount > 0 ? sqrt(state.sumSquares / Double(state.sampleCount)) : 0
            dbfs = rms > 1e-10 ? 20 * log10(rms) : -120
            if state.invalidSamples { failures.append("Invalid Float32 samples or buffer layout") }
            state.lock.unlock()
        }
        if callbacks == 0 { failures.append("No tap callbacks observed") }
        if nonSilent == 0 { failures.append("Capture is inconclusive: no non-silent input (source silence or TCC denial)") }
        if aggregateInfo?.inputChannels == 0 || inputBuffers == 0 { failures.append("No input channels observed") }
        var notes = [globalCapture ? "Explicit global mixdown experiment" : "Device-scoped tap: \(airplayUID); HAL UID does not prove physical receiver identity"]
        if during.slat == before.slat && during.sr == before.sr {
            notes.append("Observed AirPlay HAL rate/latency unchanged (\(during.slat)f @ \(during.sr)Hz)")
        } else {
            notes.append("AIRPLAY_CHANGED: sr \(before.sr)->\(during.sr), lat \(before.slat)->\(during.slat)")
        }
        return P1TapProbeResult(
            mode: mode, backingSubDeviceUID: backingSubDeviceUID, muteBehavior: "unmuted",
            selfProcessObjectID: myProcID, tapCreateStatus: tapStatus,
            tapCreateStatusString: HALProber.statusString(tapStatus), tapFormat: tapFormat,
            aggCreateStatus: aggregateStatus, aggCreateStatusString: aggregateStatus.map(HALProber.statusString),
            ioProcStartStatus: startStatus, ioProcStartStatusString: startStatus.map(HALProber.statusString),
            callbacks: callbacks, nonSilentCallbacks: nonSilent, peakAbsSample: peak, rmsDBFS: dbfs,
            inputBufferCount: inputBuffers, inputChannelsFirstBuffer: inputChannels, outputBufferCount: outputBuffers,
            airplayBeforeSR: before.sr, airplayBeforeStreamLat: before.slat,
            airplayDuringSR: during.sr, airplayDuringStreamLat: during.slat, airplayDuringRunning: during.running,
            suspectedTCCDenied: startStatus == noErr && callbacks > 20 && nonSilent == 0,
            notes: notes.joined(separator: "; "), failures: failures
        )
    }
}
