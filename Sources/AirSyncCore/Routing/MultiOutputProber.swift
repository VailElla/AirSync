import CoreAudio
import Foundation

public struct P0ProbeResult: Codable, Sendable {
    public let label: String
    public let isStacked: Bool
    public let primaryUID: String
    public let secondaryUID: String
    public let driftCorrectionOnSecondary: Bool
    public let createStatus: Int32
    public let createStatusString: String
    public let aggregateOutputChannels: Int?
    public let aggregateOutputBuffers: [Int]?
    public let aggregateSampleRate: Double?
    public let aggregateBufferFrames: UInt32?
    public let aggregateDeviceLatency: UInt32?
    public let aggregateSafetyOffset: UInt32?
    public let aggregateStreamLatencies: [UInt32]
    public let aggregateVolumeSettable: Bool?
    public let aggregateMuteSettable: Bool?
    public let ioProcCreateStatus: Int32?
    public let ioProcStartStatus: Int32?
    public let ioProcStartStatusString: String?
    public let callbacksInWindow: Int
    public let avgSchedAheadMs: Double?
    public let airplayBeforeSR: Double
    public let airplayBeforeStreamLat: UInt32
    public let airplayDuringSR: Double?
    public let airplayDuringStreamLat: UInt32?
    public let airplayDuringBufferFrames: UInt32?
    public let airplayDuringRunning: Bool?
    public let airplayAfterSR: Double?
    public let airplayAfterStreamLat: UInt32?
    public let notes: String
    public var failures: [String] = []
}

private final class P0CallbackState: @unchecked Sendable {
    let lock = NSLock()
    let gate = DiagnosticCaptureGate()
    var callbacks = 0
    var validScheduleCallbacks = 0
    var outputBufferCallbacks = 0
    var schedAheadSumMs = 0.0
    var phase: Float = 0
    let playSoftTone: Bool
    let toneAmplitude: Float
    let sampleRate: Double

    private let tb: mach_timebase_info_data_t = {
        var t = mach_timebase_info_data_t()
        mach_timebase_info(&t)
        return t
    }()

    init(playSoftTone: Bool, toneAmplitude: Float, sampleRate: Double) {
        self.playSoftTone = playSoftTone
        self.toneAmplitude = toneAmplitude
        self.sampleRate = sampleRate
    }

    func record(now: UInt64, outTime: UInt64, validOut: Bool, hasOutput: Bool) {
        lock.lock()
        callbacks += 1
        if hasOutput { outputBufferCallbacks += 1 }
        if validOut {
            let delta = Int64(bitPattern: outTime &- now)
            let ms = Double(delta) * Double(tb.numer) / Double(tb.denom) / 1_000_000.0
            schedAheadSumMs += ms
            validScheduleCallbacks += 1
        }
        lock.unlock()
    }
}

private func p0TestIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    let abl = UnsafeMutableAudioBufferListPointer(outOutputData)
    for buffer in abl {
        if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
    }
    guard let inClientData else { return noErr }
    let state = Unmanaged<P0CallbackState>.fromOpaque(inClientData).takeUnretainedValue()
    guard state.gate.enter() else { return noErr }
    defer { state.gate.leave() }
    state.record(
        now: inNow.pointee.mHostTime,
        outTime: inOutputTime.pointee.mHostTime,
        validOut: inOutputTime.pointee.mFlags.contains(.hostTimeValid) && inNow.pointee.mFlags.contains(.hostTimeValid)
            && inOutputTime.pointee.mHostTime > 0 && inNow.pointee.mHostTime > 0,
        hasOutput: abl.contains { $0.mData != nil && $0.mDataByteSize > 0 && $0.mNumberChannels > 0 }
    )
    if state.playSoftTone {
        let inc = Float(2.0 * Double.pi * 440.0 / max(1.0, state.sampleRate))
        let localPhase = state.phase
        var framesWritten = 0
        for b in abl {
            guard let ptr = b.mData, b.mNumberChannels > 0, b.mDataByteSize % 4 == 0 else { continue }
            let ch = max(1, Int(b.mNumberChannels))
            let frames = (Int(b.mDataByteSize) / MemoryLayout<Float>.size) / ch
            let dst = ptr.assumingMemoryBound(to: Float.self)
            var p = localPhase
            for f in 0..<frames {
                let s = sinf(p) * state.toneAmplitude
                p += inc
                for c in 0..<ch {
                    dst[f * ch + c] = s
                }
            }
            framesWritten = max(framesWritten, frames)
        }
        state.phase = (localPhase + inc * Float(framesWritten)).truncatingRemainder(dividingBy: 2.0 * Float.pi)
    }
    return noErr
}

public enum MultiOutputProber {
    public static func runMatrix(
        airplayUID: String,
        builtinUID: String,
        windowSeconds: Double = 1.2,
        playSoftTone: Bool = false
    ) throws -> [P0ProbeResult] {
        try DiagnosticProbeSupport.requireWorkerThread()
        try DiagnosticProbeSupport.validateDuration(windowSeconds)
        guard airplayUID != builtinUID,
              HALProber.findLiveOutputDevice(uid: airplayUID) != nil,
              HALProber.findLiveOutputDevice(uid: builtinUID) != nil else {
            throw DiagnosticProbeError.unavailable("P0 requires two distinct live output endpoints")
        }
        let cases: [(String, Bool, String, String, Bool)] = [
            ("P0-A: Stacked(Multi-Output) primary=BuiltIn drift=AirPlay(on)", true, builtinUID, airplayUID, true),
            ("P0-B: Stacked(Multi-Output) primary=BuiltIn drift=AirPlay(off)", true, builtinUID, airplayUID, false),
            ("P0-C: Stacked(Multi-Output) primary=AirPlay drift=BuiltIn(on)", true, airplayUID, builtinUID, true),
            ("P0-D: Stacked(Multi-Output) primary=AirPlay drift=BuiltIn(off)", true, airplayUID, builtinUID, false),
            ("P0-E: Aggregate(Non-Stacked) primary=BuiltIn drift=AirPlay(on)", false, builtinUID, airplayUID, true),
            ("P0-F: Aggregate(Non-Stacked) primary=AirPlay drift=BuiltIn(on)", false, airplayUID, builtinUID, true),
        ]

        var results: [P0ProbeResult] = []
        for (label, stacked, primary, secondary, drift) in cases {
            let res = probeSingle(
                label: label,
                isStacked: stacked,
                primaryUID: primary,
                secondaryUID: secondary,
                driftCorrectionOnSecondary: drift,
                airplayUID: airplayUID,
                windowSeconds: windowSeconds,
                playSoftTone: playSoftTone
            )
            results.append(res)
            // Do not accumulate resources after a driver rejected their teardown.
            if res.failures.contains(where: { $0.contains("cleanup") || $0.contains("did not drain") }) { break }
            // Small settle gap between aggregate creations so coreaudiod cleans up cleanly
            Thread.sleep(forTimeInterval: 0.35)
        }
        return results
    }

    private static func readAirPlayQuick(_ uid: String) -> (sr: Double, slat: UInt32, buf: UInt32, running: Bool) {
        guard let id = HALProber.findDevice(uid: uid) else { return (0, 0, 0, false) }
        let sr = HALProber.getFloat64(id, selector: kAudioDevicePropertyNominalSampleRate).0 ?? 0
        let streams = HALProber.probeStreams(id, scope: kAudioDevicePropertyScopeOutput)
        let slat = streams.first?.streamLatencyFrames ?? 0
        let buf = HALProber.getUInt32(id, selector: kAudioDevicePropertyBufferFrameSize, scope: kAudioDevicePropertyScopeOutput).0 ?? 0
        let running = (HALProber.getUInt32(id, selector: kAudioDevicePropertyDeviceIsRunningSomewhere).0 ?? 0) != 0
        return (sr, slat, buf, running)
    }

    private static func probeSingle(
        label: String,
        isStacked: Bool,
        primaryUID: String,
        secondaryUID: String,
        driftCorrectionOnSecondary: Bool,
        airplayUID: String,
        windowSeconds: Double,
        playSoftTone: Bool
    ) -> P0ProbeResult {
        let before = readAirPlayQuick(airplayUID)

        let subDevices: [[String: Any]] = [
            [
                kAudioSubDeviceUIDKey as String: primaryUID,
                kAudioSubDeviceDriftCompensationKey as String: 0,
            ],
            [
                kAudioSubDeviceUIDKey as String: secondaryUID,
                kAudioSubDeviceDriftCompensationKey as String: driftCorrectionOnSecondary ? 1 : 0,
            ],
        ]

        let aggUID = "com.airsync.probe.p0.\(UUID().uuidString)"
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "AirSync P0 Probe",
            kAudioAggregateDeviceUIDKey as String: aggUID,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: isStacked,
            kAudioAggregateDeviceMainSubDeviceKey as String: primaryUID,
            kAudioAggregateDeviceSubDeviceListKey as String: subDevices,
        ]

        var aggID = AudioObjectID(kAudioObjectUnknown)
        let createSt = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &aggID)
        guard createSt == noErr, aggID != kAudioObjectUnknown else {
            var failures = ["Aggregate creation failed or returned no device"]
            if aggID != kAudioObjectUnknown {
                let status = AudioHardwareDestroyAggregateDevice(aggID)
                if !DiagnosticProbeSupport.resourceIsGone(status) { failures.append("Aggregate cleanup failed: \(HALProber.statusString(status))") }
            }
            let after = readAirPlayQuick(airplayUID)
            return P0ProbeResult(
                label: label,
                isStacked: isStacked,
                primaryUID: primaryUID,
                secondaryUID: secondaryUID,
                driftCorrectionOnSecondary: driftCorrectionOnSecondary,
                createStatus: createSt,
                createStatusString: HALProber.statusString(createSt),
                aggregateOutputChannels: nil,
                aggregateOutputBuffers: nil,
                aggregateSampleRate: nil,
                aggregateBufferFrames: nil,
                aggregateDeviceLatency: nil,
                aggregateSafetyOffset: nil,
                aggregateStreamLatencies: [],
                aggregateVolumeSettable: nil,
                aggregateMuteSettable: nil,
                ioProcCreateStatus: nil,
                ioProcStartStatus: nil,
                ioProcStartStatusString: nil,
                callbacksInWindow: 0,
                avgSchedAheadMs: nil,
                airplayBeforeSR: before.sr,
                airplayBeforeStreamLat: before.slat,
                airplayDuringSR: nil,
                airplayDuringStreamLat: nil,
                airplayDuringBufferFrames: nil,
                airplayDuringRunning: nil,
                airplayAfterSR: after.sr,
                airplayAfterStreamLat: after.slat,
                notes: "Aggregate creation failed",
                failures: failures
            )
        }
        // Wait briefly for sub-device composition to settle
        Thread.sleep(forTimeInterval: 0.2)

        let defaults = (AudioDeviceID(0), AudioDeviceID(0), AudioDeviceID(0))
        let aggInfo = HALProber.probeDevice(aggID, defaults: defaults)

        let cbState = P0CallbackState(
            playSoftTone: playSoftTone,
            toneAmplitude: 0.03,
            sampleRate: aggInfo.nominalSampleRate.isFinite && aggInfo.nominalSampleRate > 0 ? aggInfo.nominalSampleRate : 48000
        )
        let lease = DiagnosticCallbackLease(cbState)
        var procID: AudioDeviceIOProcID?
        var failures: [String] = []
        let supported = aggInfo.outputChannels > 0 && !aggInfo.streamsOutput.isEmpty
            && aggInfo.nominalSampleRate.isFinite && (1...768_000).contains(aggInfo.nominalSampleRate)
            && aggInfo.streamsOutput.allSatisfy({ $0.virtualFormat.map(DiagnosticProbeSupport.supportsFloatIO) == true })
        let createProcSt = supported
            ? AudioDeviceCreateIOProcID(aggID, p0TestIOProc, lease.pointer, &procID)
            : kAudioHardwareUnsupportedOperationError
        if !supported { failures.append("Aggregate output must expose native Float32 PCM") }
        var startSt: OSStatus? = nil
        var during: (sr: Double, slat: UInt32, buf: UInt32, running: Bool)? = nil

        if createProcSt == noErr, let validProc = procID {
            let st = AudioDeviceStart(aggID, validProc)
            startSt = st
            if st == noErr {
                Thread.sleep(forTimeInterval: windowSeconds)
                during = readAirPlayQuick(airplayUID)
            }
        }
        if createProcSt != noErr || procID == nil { failures.append("AudioDeviceCreateIOProcID failed or returned no IOProc") }
        if startSt != noErr { failures.append("AudioDeviceStart did not succeed") }
        let quiescent = cbState.gate.deactivateAndWait()
        let ioCleanup = DiagnosticProbeSupport.destroyIOProc(device: aggID, proc: procID)
        lease.finish(unregistered: ioCleanup == noErr && quiescent)
        if ioCleanup != noErr { failures.append("IOProc cleanup failed: \(HALProber.statusString(ioCleanup)); inactive context retained") }
        if !quiescent { failures.append("P0 callback did not drain within one second; context retained") }
        let aggregateAfter = HALProber.probeDevice(aggID, defaults: defaults)
        if aggregateAfter.streamsOutput != aggInfo.streamsOutput { failures.append("Aggregate output format changed during probe") }
        let aggregateCleanup = AudioHardwareDestroyAggregateDevice(aggID)
        if !DiagnosticProbeSupport.resourceIsGone(aggregateCleanup) { failures.append("Aggregate cleanup failed: \(HALProber.statusString(aggregateCleanup))") }
        // "After" now actually means after aggregate teardown.
        let after = readAirPlayQuick(airplayUID)

        var cbCount = 0
        var avgAhead: Double?
        if quiescent {
            cbState.lock.lock()
            cbCount = cbState.callbacks
            avgAhead = cbState.validScheduleCallbacks > 0 ? cbState.schedAheadSumMs / Double(cbState.validScheduleCallbacks) : nil
            if cbState.outputBufferCallbacks == 0 { failures.append("No writable output buffers observed") }
            if cbState.validScheduleCallbacks == 0 { failures.append("No valid output scheduling timestamps observed") }
            cbState.lock.unlock()
        }
        if cbCount == 0 { failures.append("No output callbacks observed") }

        var notes: [String] = []
        if let d = during {
            if d.slat != before.slat || d.sr != before.sr {
                notes.append("AIRPLAY_CHANGED_DURING: sr \(before.sr)->\(d.sr), streamLat \(before.slat)->\(d.slat)")
            } else {
                notes.append("Observed AirPlay HAL signature unchanged (\(d.slat)f @ \(d.sr)Hz)")
            }
        }
        if aggInfo.volumeSettableMain != true {
            notes.append("No master volume control on aggregate (volume keys disabled if set as default)")
        }

        return P0ProbeResult(
            label: label,
            isStacked: isStacked,
            primaryUID: primaryUID,
            secondaryUID: secondaryUID,
            driftCorrectionOnSecondary: driftCorrectionOnSecondary,
            createStatus: createSt,
            createStatusString: HALProber.statusString(createSt),
            aggregateOutputChannels: aggInfo.outputChannels,
            aggregateOutputBuffers: aggInfo.outputBufferLayouts,
            aggregateSampleRate: aggInfo.nominalSampleRate,
            aggregateBufferFrames: aggInfo.bufferFrameSizeOutput,
            aggregateDeviceLatency: aggInfo.deviceLatencyOutput,
            aggregateSafetyOffset: aggInfo.safetyOffsetOutput,
            aggregateStreamLatencies: aggInfo.streamsOutput.compactMap(\.streamLatencyFrames),
            aggregateVolumeSettable: aggInfo.volumeSettableMain,
            aggregateMuteSettable: aggInfo.propertyAccess.first(where: { $0.name == "Mute(main)" })?.isSettable,
            ioProcCreateStatus: createProcSt,
            ioProcStartStatus: startSt,
            ioProcStartStatusString: startSt.map { HALProber.statusString($0) },
            callbacksInWindow: cbCount,
            avgSchedAheadMs: avgAhead,
            airplayBeforeSR: before.sr,
            airplayBeforeStreamLat: before.slat,
            airplayDuringSR: during?.sr,
            airplayDuringStreamLat: during?.slat,
            airplayDuringBufferFrames: during?.buf,
            airplayDuringRunning: during?.running,
            airplayAfterSR: after.sr,
            airplayAfterStreamLat: after.slat,
            notes: notes.joined(separator: "; "),
            failures: failures
        )
    }
}
