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
}

private final class TapProbeState: @unchecked Sendable {
    let lock = NSLock()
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

    let inABL = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
    var localPeak: Float = 0
    var localSumSq: Double = 0
    var localCount = 0

    for b in inABL {
        guard let mData = b.mData, b.mDataByteSize > 0 else { continue }
        let n = Int(b.mDataByteSize) / MemoryLayout<Float>.size
        let samples = mData.assumingMemoryBound(to: Float.self)
        for i in 0..<n {
            let v = samples[i]
            let av = abs(v)
            if av > localPeak { localPeak = av }
            localSumSq += Double(v) * Double(v)
        }
        localCount += n
    }

    state.lock.lock()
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

    /// Probes Core Audio Process Tap (non-muted global excluding self) backed by either
    /// BuiltInSpeakerDevice (P1-i single-aggregate local output), AirPlay, or tap-only (nil sub-device).
    public static func probeTap(
        mode: String,
        backingSubDeviceUID: String?,
        airplayUID: String,
        durationSeconds: Double = 2.0
    ) -> P1TapProbeResult {
        let before = readAirPlayQuick(airplayUID)
        let myProcID = HALProber.processObjectID(forPID: getpid())

        let desc: CATapDescription
        if let myProcID {
            desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [myProcID])
        } else {
            desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        }
        desc.name = "AirSync Tap Probe"
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.isMixdown = true
        desc.muteBehavior = .unmuted

        fputs("[TapProber] \(mode): creating process tap (exclude=\(myProcID.map(String.init) ?? "none"))...\n", stderr)
        var tapID = AudioObjectID(kAudioObjectUnknown)
        let tapSt = AudioHardwareCreateProcessTap(desc, &tapID)
        fputs("[TapProber] \(mode): AudioHardwareCreateProcessTap -> \(HALProber.statusString(tapSt)), tapID=\(tapID)\n", stderr)
        guard tapSt == noErr, tapID != kAudioObjectUnknown else {
            let during = readAirPlayQuick(airplayUID)
            return P1TapProbeResult(
                mode: mode,
                backingSubDeviceUID: backingSubDeviceUID,
                muteBehavior: "unmuted",
                selfProcessObjectID: myProcID,
                tapCreateStatus: tapSt,
                tapCreateStatusString: HALProber.statusString(tapSt),
                tapFormat: nil,
                aggCreateStatus: nil,
                aggCreateStatusString: nil,
                ioProcStartStatus: nil,
                ioProcStartStatusString: nil,
                callbacks: 0,
                nonSilentCallbacks: 0,
                peakAbsSample: 0,
                rmsDBFS: -120.0,
                inputBufferCount: 0,
                inputChannelsFirstBuffer: 0,
                outputBufferCount: 0,
                airplayBeforeSR: before.sr,
                airplayBeforeStreamLat: before.slat,
                airplayDuringSR: during.sr,
                airplayDuringStreamLat: during.slat,
                airplayDuringRunning: during.running,
                suspectedTCCDenied: false,
                notes: "AudioHardwareCreateProcessTap failed"
            )
        }
        defer {
            AudioHardwareDestroyProcessTap(tapID)
        }

        let tapFmt = HALProber.getASBD(tapID, selector: kAudioTapPropertyFormat)
        fputs("[TapProber] \(mode): tapFmt=\(tapFmt.map { "\($0.formatID) \(Int($0.sampleRate))Hz \($0.channelsPerFrame)ch \($0.bitsPerChannel)b nonInt=\($0.isNonInterleaved)" } ?? "nil")\n", stderr)

        var aggDesc: [String: Any] = [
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
        if let subUID = backingSubDeviceUID {
            aggDesc[kAudioAggregateDeviceMainSubDeviceKey as String] = subUID
            aggDesc[kAudioAggregateDeviceSubDeviceListKey as String] = [
                [kAudioSubDeviceUIDKey as String: subUID]
            ]
        }

        var aggID = AudioObjectID(kAudioObjectUnknown)
        fputs("[TapProber] \(mode): creating aggregate (sub=\(backingSubDeviceUID ?? "none"))...\n", stderr)
        let aggSt = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID)
        fputs("[TapProber] \(mode): AudioHardwareCreateAggregateDevice -> \(HALProber.statusString(aggSt)), aggID=\(aggID)\n", stderr)
        guard aggSt == noErr, aggID != kAudioObjectUnknown else {
            let during = readAirPlayQuick(airplayUID)
            return P1TapProbeResult(
                mode: mode,
                backingSubDeviceUID: backingSubDeviceUID,
                muteBehavior: "unmuted",
                selfProcessObjectID: myProcID,
                tapCreateStatus: tapSt,
                tapCreateStatusString: HALProber.statusString(tapSt),
                tapFormat: tapFmt,
                aggCreateStatus: aggSt,
                aggCreateStatusString: HALProber.statusString(aggSt),
                ioProcStartStatus: nil,
                ioProcStartStatusString: nil,
                callbacks: 0,
                nonSilentCallbacks: 0,
                peakAbsSample: 0,
                rmsDBFS: -120.0,
                inputBufferCount: 0,
                inputChannelsFirstBuffer: 0,
                outputBufferCount: 0,
                airplayBeforeSR: before.sr,
                airplayBeforeStreamLat: before.slat,
                airplayDuringSR: during.sr,
                airplayDuringStreamLat: during.slat,
                airplayDuringRunning: during.running,
                suspectedTCCDenied: false,
                notes: "AudioHardwareCreateAggregateDevice failed"
            )
        }
        defer {
            AudioHardwareDestroyAggregateDevice(aggID)
        }

        let aggInfo = HALProber.probeDevice(aggID, defaults: (0, 0, 0))
        fputs("[TapProber] \(mode): aggInfo inCh=\(aggInfo.inputChannels) outCh=\(aggInfo.outputChannels) sr=\(Int(aggInfo.nominalSampleRate)) buf=\(aggInfo.bufferFrameSizeOutput ?? 0)\n", stderr)

        let state = TapProbeState()
        let ptr = Unmanaged.passUnretained(state).toOpaque()
        var procID: AudioDeviceIOProcID?
        fputs("[TapProber] \(mode): calling AudioDeviceCreateIOProcID...\n", stderr)
        let createProcSt = AudioDeviceCreateIOProcID(aggID, tapProbeIOProc, ptr, &procID)
        fputs("[TapProber] \(mode): AudioDeviceCreateIOProcID -> \(HALProber.statusString(createProcSt))\n", stderr)
        var startSt: OSStatus = createProcSt
        var during = before

        if createProcSt == noErr, let validProc = procID {
            fputs("[TapProber] \(mode): calling AudioDeviceStart(aggID=\(aggID))...\n", stderr)
            startSt = AudioDeviceStart(aggID, validProc)
            fputs("[TapProber] \(mode): AudioDeviceStart -> \(HALProber.statusString(startSt))\n", stderr)
            if startSt == noErr {
                Thread.sleep(forTimeInterval: durationSeconds)
                during = readAirPlayQuick(airplayUID)
                AudioDeviceStop(aggID, validProc)
            }
            AudioDeviceDestroyIOProcID(aggID, validProc)
        }

        state.lock.lock()
        let cbs = state.callbacks
        let nonSilent = state.nonSilentCallbacks
        let peak = state.peakAbs
        let rms = state.sampleCount > 0 ? sqrt(state.sumSquares / Double(state.sampleCount)) : 0.0
        let dbfs = rms > 1e-10 ? 20.0 * log10(rms) : -120.0
        let inBufs = state.inputBufferCount
        let inCh = state.inputChannelsFirst
        let outBufs = state.outputBufferCount
        state.lock.unlock()

        let suspectedTCC = (startSt == noErr && cbs > 20 && nonSilent == 0)
        var notes: [String] = []
        if during.slat == before.slat && Int(during.sr) == Int(before.sr) {
            notes.append("AirPlay HAL untouched (\(during.slat)f @ \(Int(during.sr))Hz)")
        } else {
            notes.append("AIRPLAY_CHANGED: sr \(Int(before.sr))->\(Int(during.sr)), lat \(before.slat)->\(during.slat)")
        }
        if suspectedTCC {
            notes.append("All callbacks silent (either TCC System Audio Recording not granted to this host or source silent)")
        } else if nonSilent > 0 {
            notes.append("NON-SILENT AUDIO CAPTURED! TCC granted and Process Tap live.")
        }

        return P1TapProbeResult(
            mode: mode,
            backingSubDeviceUID: backingSubDeviceUID,
            muteBehavior: "unmuted",
            selfProcessObjectID: myProcID,
            tapCreateStatus: tapSt,
            tapCreateStatusString: HALProber.statusString(tapSt),
            tapFormat: tapFmt,
            aggCreateStatus: aggSt,
            aggCreateStatusString: HALProber.statusString(aggSt),
            ioProcStartStatus: startSt,
            ioProcStartStatusString: HALProber.statusString(startSt),
            callbacks: cbs,
            nonSilentCallbacks: nonSilent,
            peakAbsSample: peak,
            rmsDBFS: dbfs,
            inputBufferCount: inBufs,
            inputChannelsFirstBuffer: inCh,
            outputBufferCount: outBufs,
            airplayBeforeSR: before.sr,
            airplayBeforeStreamLat: before.slat,
            airplayDuringSR: during.sr,
            airplayDuringStreamLat: during.slat,
            airplayDuringRunning: during.running,
            suspectedTCCDenied: suspectedTCC,
            notes: notes.joined(separator: "; ")
        )
    }
}
