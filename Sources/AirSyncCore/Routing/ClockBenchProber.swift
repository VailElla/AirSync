import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

public enum DiagnosticProbeError: Error, CustomStringConvertible {
    case invalidArgument(String)
    case unavailable(String)

    public var description: String {
        switch self {
        case .invalidArgument(let message), .unavailable(let message): return message
        }
    }
}

/// Shared by the opt-in diagnostic probes, never by the production audio path.
enum DiagnosticProbeSupport {
    static func validateDuration(_ seconds: Double) throws {
        guard seconds.isFinite, (0.05...600).contains(seconds) else {
            throw DiagnosticProbeError.invalidArgument("Probe duration must be finite and between 0.05 and 600 seconds")
        }
    }

    static func requireWorkerThread() throws {
        guard !Thread.isMainThread else {
            throw DiagnosticProbeError.invalidArgument("Run CoreAudio probes off the main thread; IOProc creation may wait for TCC")
        }
    }

    static func supportsFloatIO(_ format: ASBDInfo) -> Bool {
        format.sampleRate.isFinite && (1...768_000).contains(format.sampleRate)
            && format.formatID == "lpcm" && format.isFloat && format.bitsPerChannel == 32
            && format.channelsPerFrame > 0 && format.channelsPerFrame <= 64
            && (format.formatFlags & kAudioFormatFlagIsBigEndian) == 0
            && format.framesPerPacket == 1
            && format.bytesPerFrame == (format.isNonInterleaved ? 4 : 4 * format.channelsPerFrame)
    }

    static func destroyIOProc(device: AudioDeviceID, proc: AudioDeviceIOProcID?) -> OSStatus {
        guard let proc else { return noErr }
        var status: OSStatus = noErr
        for attempt in 0..<3 {
            _ = AudioDeviceStop(device, proc)
            status = AudioDeviceDestroyIOProcID(device, proc)
            if resourceIsGone(status) { return noErr }
            if attempt < 2 { Thread.sleep(forTimeInterval: 0.005) }
        }
        return status
    }

    static func resourceIsGone(_ status: OSStatus) -> Bool {
        status == noErr || status == kAudioHardwareBadObjectError || status == kAudioHardwareBadDeviceError
    }

    static func relativeDriftPPM(airplayRate: Double, airplayNominal: Double,
                                 localRate: Double, localNominal: Double) -> Double? {
        let values = [airplayRate, airplayNominal, localRate, localNominal]
        guard values.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        // Compare normalized clock rates: 48 kHz and 44.1 kHz ideal clocks have zero drift.
        let result = ((airplayRate / airplayNominal) / (localRate / localNominal) - 1) * 1_000_000
        return result.isFinite ? result : nil
    }
}

/// The retained reference belongs to HAL until unregistration succeeds. On an OS
/// teardown failure it intentionally survives until process exit, with capture disabled.
final class DiagnosticCallbackLease<State: AnyObject> {
    let pointer: UnsafeMutableRawPointer
    private var released = false

    init(_ state: State) { pointer = Unmanaged.passRetained(state).toOpaque() }

    func finish(unregistered: Bool) {
        guard unregistered, !released else { return }
        released = true
        Unmanaged<State>.fromOpaque(pointer).release()
    }
}

/// A callback that entered before deactivation must finish before its arrays are read.
/// Later callbacks only clear output and return; they cannot mutate captured data.
final class DiagnosticCaptureGate: @unchecked Sendable {
    private let active = Atomic<Bool>(true)
    private let inFlight = Atomic<Int>(0)

    func enter() -> Bool {
        _ = inFlight.wrappingAdd(1, ordering: .sequentiallyConsistent)
        guard active.load(ordering: .sequentiallyConsistent) else {
            _ = inFlight.wrappingSubtract(1, ordering: .sequentiallyConsistent)
            return false
        }
        return true
    }

    func leave() { _ = inFlight.wrappingSubtract(1, ordering: .sequentiallyConsistent) }

    func deactivateAndWait(timeout: Double = 1) -> Bool {
        active.store(false, ordering: .sequentiallyConsistent)
        let deadline = ProcessInfo.processInfo.systemUptime + (timeout.isFinite ? min(1, max(0, timeout)) : 0)
        while inFlight.load(ordering: .sequentiallyConsistent) != 0 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.001)
        }
        return true
    }
}

public struct DeviceClockTelemetry: Codable, Sendable {
    public let deviceName: String
    public let deviceUID: String
    public let nominalSampleRate: Double
    public let bufferFrames: UInt32
    public let deviceLatencyFrames: UInt32
    public let safetyOffsetFrames: UInt32
    public let streamLatencyFrames: UInt32
    public let clockDomain: UInt32
    public let startStatus: Int32
    public let startStatusString: String
    public let callbackCount: Int
    public let totalFrames: Int64
    public let elapsedHostSeconds: Double
    /// Effective sample rate measured as (deltaSampleTime / deltaHostSeconds).
    public let measuredSampleRateHz: Double
    /// Drift relative to nominalSampleRate in parts per million (ppm).
    public let driftFromNominalPPM: Double
    /// Callback inter-arrival period stats (ms).
    public let callbackPeriodP50Ms: Double
    public let callbackPeriodP95Ms: Double
    public let callbackPeriodP99Ms: Double
    public let callbackPeriodMaxMs: Double
    /// `inOutputTime.mHostTime - inNow.mHostTime` stats (ms) — reveals what HAL includes in mOutputTime!
    public let schedAheadP50Ms: Double
    public let schedAheadP95Ms: Double
    public let schedAheadMeanMs: Double
    public let sampleTimeDiscontinuities: Int
    public let mRateScalarMean: Double?
    public var failures: [String] = []
}

public struct DualClockBenchReport: Codable, Sendable {
    public let timestampISO8601: String
    public let durationSeconds: Double
    public let airplay: DeviceClockTelemetry
    public let builtin: DeviceClockTelemetry
    /// Relative drift of the two measured/nominal clock-rate ratios, in ppm.
    public let relativeDriftAirPlayVsBuiltInPPM: Double
    public let airplayStreamLatencyBefore: UInt32
    public let airplayStreamLatencyAfter: UInt32
    public let airplaySRBefore: Double
    public let airplaySRAfter: Double
    public let notes: [String]
    public var failures: [String] = []
}

public struct TapLayoutProbeResult: Codable, Sendable {
    public let mode: String
    public let muteBehavior: String
    public let subDeviceUIDs: [String]
    public let tapCreateStatus: Int32
    public let tapCreateStatusString: String
    public let tapFormat: ASBDInfo?
    public let aggCreateStatus: Int32?
    public let aggCreateStatusString: String?
    public let aggInputChannels: Int?
    public let aggOutputChannels: Int?
    public let aggOutputBuffers: [Int]?
    public let aggSampleRate: Double?
    public let aggBufferFrames: UInt32?
    public let aggStreamLatenciesOutput: [UInt32]
    public let aggClockDomain: UInt32?
    public let airplayStreamLatencyDuring: UInt32
    public let airplaySRDuring: Double
    public let notes: String
    public var failures: [String] = []
}

private final class ClockCaptureState: @unchecked Sendable {
    let maxRecords: Int
    var nowHostTimes: [UInt64]
    var outHostTimes: [UInt64]
    var outSampleTimes: [Double]
    var rateScalars: [Double]
    var frameCounts: [UInt32]
    var count: Int = 0
    let gate = DiagnosticCaptureGate()
    var overflowed = false
    var invalidBufferLayout = false

    init(maxRecords: Int) {
        self.maxRecords = maxRecords
        self.nowHostTimes = [UInt64](repeating: 0, count: maxRecords)
        self.outHostTimes = [UInt64](repeating: 0, count: maxRecords)
        self.outSampleTimes = [Double](repeating: 0, count: maxRecords)
        self.rateScalars = [Double](repeating: 0, count: maxRecords)
        self.frameCounts = [UInt32](repeating: 0, count: maxRecords)
    }
}

private func silentClockIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    // Always write exact silence so we never disturb live playback
    let abl = UnsafeMutableAudioBufferListPointer(outOutputData)
    var frames: UInt32 = 0
    var invalidBufferLayout = false
    for (idx, b) in abl.enumerated() {
        if let ptr = b.mData {
            memset(ptr, 0, Int(b.mDataByteSize))
        }
        if idx == 0 {
            let ch = max(1, Int(b.mNumberChannels))
            frames = UInt32((Int(b.mDataByteSize) / MemoryLayout<Float>.size) / ch)
            invalidBufferLayout = b.mData == nil || b.mNumberChannels == 0
                || UInt64(b.mDataByteSize) % (UInt64(ch) * 4) != 0
        }
    }

    guard let inClientData else { return noErr }
    let state = Unmanaged<ClockCaptureState>.fromOpaque(inClientData).takeUnretainedValue()
    guard state.gate.enter() else { return noErr }
    defer { state.gate.leave() }
    state.invalidBufferLayout = state.invalidBufferLayout || invalidBufferLayout
    let idx = state.count
    if idx < state.maxRecords {
        state.nowHostTimes[idx] = inNow.pointee.mFlags.contains(.hostTimeValid) ? inNow.pointee.mHostTime : 0
        state.outHostTimes[idx] = inOutputTime.pointee.mFlags.contains(.hostTimeValid) ? inOutputTime.pointee.mHostTime : 0
        state.outSampleTimes[idx] = inOutputTime.pointee.mFlags.contains(.sampleTimeValid) ? inOutputTime.pointee.mSampleTime : -1
        state.rateScalars[idx] = inOutputTime.pointee.mFlags.contains(.rateScalarValid) ? inOutputTime.pointee.mRateScalar : -1
        state.frameCounts[idx] = frames
        state.count = idx + 1
    } else {
        state.overflowed = true
    }
    return noErr
}

public enum ClockBenchProber {
    private static let tb: mach_timebase_info_data_t = {
        var t = mach_timebase_info_data_t()
        mach_timebase_info(&t)
        return t
    }()

    private static func ticksToSeconds(_ dt: Int64) -> Double {
        Double(dt) * Double(tb.numer) / Double(tb.denom) / 1e9
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = p * Double(sorted.count - 1)
        let lo = Int(floor(idx))
        let hi = Int(ceil(idx))
        if lo == hi { return sorted[lo] }
        return sorted[lo] + (sorted[hi] - sorted[lo]) * (idx - Double(lo))
    }

    private static func summarize(
        device: HALDeviceInfo,
        startStatus: OSStatus,
        state: ClockCaptureState
    ) -> DeviceClockTelemetry {
        let n = state.count
        let invalidTimestamps = (0..<n).contains {
            state.nowHostTimes[$0] == 0 || state.outHostTimes[$0] == 0
                || !state.outSampleTimes[$0].isFinite || state.outSampleTimes[$0] < 0
                || state.frameCounts[$0] == 0
                || ($0 > 0 && (state.nowHostTimes[$0] <= state.nowHostTimes[$0 - 1]
                               || state.outHostTimes[$0] <= state.outHostTimes[$0 - 1]))
        }
        guard n >= 2, !state.overflowed, !state.invalidBufferLayout, !invalidTimestamps else {
            return DeviceClockTelemetry(
                deviceName: device.name,
                deviceUID: device.uid,
                nominalSampleRate: device.nominalSampleRate,
                bufferFrames: device.bufferFrameSizeOutput ?? 0,
                deviceLatencyFrames: device.deviceLatencyOutput ?? 0,
                safetyOffsetFrames: device.safetyOffsetOutput ?? 0,
                streamLatencyFrames: device.primaryOutputStreamLatency ?? 0,
                clockDomain: device.clockDomain ?? 0,
                startStatus: startStatus,
                startStatusString: HALProber.statusString(startStatus),
                callbackCount: n,
                totalFrames: 0,
                elapsedHostSeconds: 0,
                measuredSampleRateHz: 0,
                driftFromNominalPPM: 0,
                callbackPeriodP50Ms: 0,
                callbackPeriodP95Ms: 0,
                callbackPeriodP99Ms: 0,
                callbackPeriodMaxMs: 0,
                schedAheadP50Ms: 0,
                schedAheadP95Ms: 0,
                schedAheadMeanMs: 0,
                sampleTimeDiscontinuities: 0,
                mRateScalarMean: nil,
                failures: [n < 2 ? "Insufficient clock callbacks" :
                    (state.overflowed ? "Clock capture capacity exceeded" : "Invalid or non-monotonic clock timestamps/frames")]
            )
        }

        // Skip first 5 warmup callbacks if enough samples exist
        let startIdx = n > 20 ? 5 : 0
        let endIdx = n - 1

        var periodsMs: [Double] = []
        periodsMs.reserveCapacity(endIdx - startIdx)
        var schedMs: [Double] = []
        schedMs.reserveCapacity(endIdx - startIdx + 1)
        var validRateScalars: [Double] = []
        var totalFrames: Int64 = 0
        var discontinuities = 0

        for i in startIdx...endIdx {
            totalFrames += Int64(state.frameCounts[i])
            if state.outHostTimes[i] != 0 {
                let ahead = ticksToSeconds(Int64(bitPattern: state.outHostTimes[i] &- state.nowHostTimes[i])) * 1000.0
                schedMs.append(ahead)
            }
            if state.rateScalars[i].isFinite && state.rateScalars[i] > 0 {
                validRateScalars.append(state.rateScalars[i])
            }
            if i > startIdx {
                let dtMs = ticksToSeconds(Int64(bitPattern: state.nowHostTimes[i] &- state.nowHostTimes[i - 1])) * 1000.0
                periodsMs.append(dtMs)
                if state.outSampleTimes[i] >= 0 && state.outSampleTimes[i - 1] >= 0 {
                    let expected = Double(state.frameCounts[i - 1])
                    let actual = state.outSampleTimes[i] - state.outSampleTimes[i - 1]
                    if abs(actual - expected) > 1.0 {
                        discontinuities += 1
                    }
                }
            }
        }

        // Compute effective sample rate using linear regression on (hostTimeSec, sampleTime)
        // for high precision immune to endpoint callback jitter.
        let t0 = state.outHostTimes[startIdx] != 0 ? state.outHostTimes[startIdx] : state.nowHostTimes[startIdx]
        let s0 = state.outSampleTimes[startIdx]
        var sumT = 0.0, sumS = 0.0, sumTT = 0.0, sumTS = 0.0
        var regCount = 0
        for i in startIdx...endIdx {
            let ht = state.outHostTimes[i] != 0 ? state.outHostTimes[i] : state.nowHostTimes[i]
            let st = state.outSampleTimes[i]
            if st >= 0 {
                let t = ticksToSeconds(Int64(bitPattern: ht &- t0))
                let s = st - s0
                sumT += t
                sumS += s
                sumTT += t * t
                sumTS += t * s
                regCount += 1
            }
        }
        let elapsedSec = ticksToSeconds(Int64(bitPattern: state.nowHostTimes[endIdx] &- state.nowHostTimes[startIdx]))
        let measuredSR: Double
        if regCount >= 2 {
            let denom = Double(regCount) * sumTT - sumT * sumT
            if abs(denom) > 1e-12 {
                measuredSR = (Double(regCount) * sumTS - sumT * sumS) / denom
            } else {
                measuredSR = elapsedSec > 0 ? (state.outSampleTimes[endIdx] - s0) / elapsedSec : 0
            }
        } else {
            // The last callback's frames occur after the last timestamp interval.
            measuredSR = elapsedSec > 0 ? Double(totalFrames - Int64(state.frameCounts[endIdx])) / elapsedSec : 0
        }

        let driftPPM = device.nominalSampleRate > 0
            ? (measuredSR / device.nominalSampleRate - 1.0) * 1_000_000.0
            : 0.0

        let sortedPeriods = periodsMs.sorted()
        let sortedSched = schedMs.sorted()
        let schedMean = schedMs.isEmpty ? 0 : schedMs.reduce(0, +) / Double(schedMs.count)
        let rateMean = validRateScalars.isEmpty ? nil : validRateScalars.reduce(0, +) / Double(validRateScalars.count)

        var result = DeviceClockTelemetry(
            deviceName: device.name,
            deviceUID: device.uid,
            nominalSampleRate: device.nominalSampleRate,
            bufferFrames: device.bufferFrameSizeOutput ?? 0,
            deviceLatencyFrames: device.deviceLatencyOutput ?? 0,
            safetyOffsetFrames: device.safetyOffsetOutput ?? 0,
            streamLatencyFrames: device.primaryOutputStreamLatency ?? 0,
            clockDomain: device.clockDomain ?? 0,
            startStatus: startStatus,
            startStatusString: HALProber.statusString(startStatus),
            callbackCount: n,
            totalFrames: totalFrames,
            elapsedHostSeconds: elapsedSec,
            measuredSampleRateHz: measuredSR,
            driftFromNominalPPM: driftPPM,
            callbackPeriodP50Ms: percentile(sortedPeriods, 0.50),
            callbackPeriodP95Ms: percentile(sortedPeriods, 0.95),
            callbackPeriodP99Ms: percentile(sortedPeriods, 0.99),
            callbackPeriodMaxMs: sortedPeriods.last ?? 0,
            schedAheadP50Ms: percentile(sortedSched, 0.50),
            schedAheadP95Ms: percentile(sortedSched, 0.95),
            schedAheadMeanMs: schedMean,
            sampleTimeDiscontinuities: discontinuities,
            mRateScalarMean: rateMean
        )
        if measuredSR <= 0 || !measuredSR.isFinite || !driftPPM.isFinite {
            result.failures.append("Clock regression did not produce a finite positive rate")
        }
        if discontinuities > 0 { result.failures.append("Sample-time discontinuities invalidate continuous drift measurement") }
        return result
    }

    public static func runDualClockBench(
        airplay: HALDeviceInfo,
        builtin: HALDeviceInfo,
        durationSeconds: Double = 10.0
    ) throws -> DualClockBenchReport {
        try DiagnosticProbeSupport.requireWorkerThread()
        try DiagnosticProbeSupport.validateDuration(durationSeconds)
        guard airplay.objectID != builtin.objectID, airplay.uid != builtin.uid else {
            throw DiagnosticProbeError.invalidArgument("Clock bench requires two distinct output endpoints")
        }
        for device in [airplay, builtin] {
            guard HALProber.findLiveOutputDevice(uid: device.uid) == device.objectID,
                  device.nominalSampleRate.isFinite, (1...768_000).contains(device.nominalSampleRate),
                  !device.streamsOutput.isEmpty,
                  device.streamsOutput.allSatisfy({ $0.virtualFormat.map(DiagnosticProbeSupport.supportsFloatIO) == true }) else {
                throw DiagnosticProbeError.unavailable("Live Float32 output format required for \(device.uid)")
            }
        }
        // Capacity is bounded; unusually fast callbacks fail explicitly if this fills.
        let callbacksPerSecond = [airplay, builtin].map {
            $0.nominalSampleRate / Double(max(1, $0.bufferFrameSizeOutput ?? 1))
        }.max() ?? 1000
        let maxRecs = Int(min(1_000_000, ceil(durationSeconds * max(1000, callbacksPerSecond) * 1.5) + 2000))
        let apState = ClockCaptureState(maxRecords: maxRecs)
        let biState = ClockCaptureState(maxRecords: maxRecs)

        let apBeforeLat = airplay.primaryOutputStreamLatency ?? 0
        let apBeforeSR = airplay.nominalSampleRate

        var apProc: AudioDeviceIOProcID?
        var biProc: AudioDeviceIOProcID?
        let apLease = DiagnosticCallbackLease(apState)
        let biLease = DiagnosticCallbackLease(biState)

        var apStartSt = AudioDeviceCreateIOProcID(airplay.objectID, silentClockIOProc, apLease.pointer, &apProc)
        var biStartSt = AudioDeviceCreateIOProcID(builtin.objectID, silentClockIOProc, biLease.pointer, &biProc)
        if apStartSt == noErr && apProc == nil { apStartSt = kAudioHardwareUnspecifiedError }
        if biStartSt == noErr && biProc == nil { biStartSt = kAudioHardwareUnspecifiedError }

        if apStartSt == noErr, let p = apProc {
            apStartSt = AudioDeviceStart(airplay.objectID, p)
        }
        if biStartSt == noErr, let p = biProc {
            biStartSt = AudioDeviceStart(builtin.objectID, p)
        }

        if apStartSt == noErr && biStartSt == noErr { Thread.sleep(forTimeInterval: durationSeconds) }

        let apQuiescent = apState.gate.deactivateAndWait()
        let biQuiescent = biState.gate.deactivateAndWait()
        let apCleanup = DiagnosticProbeSupport.destroyIOProc(device: airplay.objectID, proc: apProc)
        let biCleanup = DiagnosticProbeSupport.destroyIOProc(device: builtin.objectID, proc: biProc)
        apLease.finish(unregistered: apCleanup == noErr && apQuiescent)
        biLease.finish(unregistered: biCleanup == noErr && biQuiescent)

        let apAfterSR = HALProber.getFloat64(airplay.objectID, selector: kAudioDevicePropertyNominalSampleRate).0 ?? 0
        let apAfterLat = HALProber.probeStreams(airplay.objectID, scope: kAudioDevicePropertyScopeOutput).first?.streamLatencyFrames ?? 0

        // Never read mutable capture arrays when an old callback has not drained.
        var apTel = summarize(device: airplay, startStatus: apStartSt,
                              state: apQuiescent ? apState : ClockCaptureState(maxRecords: 0))
        var biTel = summarize(device: builtin, startStatus: biStartSt,
                              state: biQuiescent ? biState : ClockCaptureState(maxRecords: 0))
        for (status, label) in [(apCleanup, "AirPlay"), (biCleanup, "Local")] where status != noErr {
            if label == "AirPlay" { apTel.failures.append("IOProc cleanup failed: \(HALProber.statusString(status)); inactive context retained") }
            else { biTel.failures.append("IOProc cleanup failed: \(HALProber.statusString(status)); inactive context retained") }
        }
        if !apQuiescent { apTel.failures.append("AirPlay callback did not drain within one second") }
        if !biQuiescent { biTel.failures.append("Local callback did not drain within one second") }
        if apStartSt != noErr { apTel.failures.append("AirPlay IOProc create/start failed") }
        if biStartSt != noErr { biTel.failures.append("Local IOProc create/start failed") }
        for device in [airplay, builtin] {
            let after = HALProber.probeDevice(device.objectID, defaults: (0, 0, 0))
            if !after.isAlive || after.uid != device.uid || after.streamsOutput != device.streamsOutput
                || after.nominalSampleRate != device.nominalSampleRate {
                if device.objectID == airplay.objectID { apTel.failures.append("Endpoint or format changed during clock bench") }
                else { biTel.failures.append("Endpoint or format changed during clock bench") }
            }
        }
        if apTel.elapsedHostSeconds < durationSeconds * 0.8 { apTel.failures.append("Incomplete AirPlay clock capture duration") }
        if biTel.elapsedHostSeconds < durationSeconds * 0.8 { biTel.failures.append("Incomplete local clock capture duration") }

        let relDriftPPM: Double
        relDriftPPM = DiagnosticProbeSupport.relativeDriftPPM(
            airplayRate: apTel.measuredSampleRateHz, airplayNominal: airplay.nominalSampleRate,
            localRate: biTel.measuredSampleRateHz, localNominal: builtin.nominalSampleRate) ?? 0

        var notes: [String] = []
        notes.append(String(format: "AirPlay mOutputTime-mNow = %.2f ms vs streamLatency = %.2f ms (confirms whether mOutputTime excludes streamLatency)", apTel.schedAheadMeanMs, airplay.streamLatencyMs))
        notes.append(String(format: "BuiltIn mOutputTime-mNow = %.2f ms vs dev+safety+stream = %.2f ms", biTel.schedAheadMeanMs, builtin.deviceLatencyMs + builtin.safetyOffsetMs + builtin.streamLatencyMs))
        notes.append(String(format: "Measured relative clock drift (AirPlay vs BuiltIn) = %+.2f ppm over %.2fs", relDriftPPM, durationSeconds))

        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return DualClockBenchReport(
            timestampISO8601: fmt.string(from: Date()),
            durationSeconds: durationSeconds,
            airplay: apTel,
            builtin: biTel,
            relativeDriftAirPlayVsBuiltInPPM: relDriftPPM,
            airplayStreamLatencyBefore: apBeforeLat,
            airplayStreamLatencyAfter: apAfterLat,
            airplaySRBefore: apBeforeSR,
            airplaySRAfter: apAfterSR,
            notes: notes,
            failures: apTel.failures.map { "AirPlay: \($0)" } + biTel.failures.map { "Local: \($0)" }
        )
    }

    /// Probes Process Tap + Aggregate layout for P1 & P2 WITHOUT starting IOProc (so it does not block on interactive TCC prompt).
    public static func probeTapLayoutsNonBlocking(
        airplayUID: String,
        builtinUID: String,
        globalCapture: Bool = false
    ) throws -> [TapLayoutProbeResult] {
        try DiagnosticProbeSupport.requireWorkerThread()
        guard airplayUID != builtinUID,
              HALProber.findLiveOutputDevice(uid: airplayUID) != nil,
              HALProber.findLiveOutputDevice(uid: builtinUID) != nil else {
            throw DiagnosticProbeError.unavailable("Tap layouts require two distinct live output endpoints")
        }
        let cases: [(String, CATapMuteBehavior, String, [String])] = [
            ("P1-i: Unmuted Tap + BuiltInSpeakerDevice", .unmuted, "unmuted", [builtinUID]),
            ("P1-ii: Unmuted Tap-only (no sub-device)", .unmuted, "unmuted", []),
            ("P1-iii: Unmuted Tap + AirPlay", .unmuted, "unmuted", [airplayUID]),
            ("P2-i: Muted Tap + BuiltIn(master) + AirPlay(drift)", .mutedWhenTapped, "mutedWhenTapped", [builtinUID, airplayUID]),
            ("P2-ii: Muted Tap + AirPlay(master) + BuiltIn(drift)", .mutedWhenTapped, "mutedWhenTapped", [airplayUID, builtinUID]),
        ]

        let myProc = HALProber.processObjectID(forPID: getpid())
        var out: [TapLayoutProbeResult] = []

        for (mode, muteBehavior, muteStr, subs) in cases {
            var failures: [String] = []
            let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: myProc.map { [$0] } ?? [])
            desc.name = "AirSync Layout Probe"
            desc.uuid = UUID()
            desc.isPrivate = true
            desc.isMixdown = globalCapture
            if !globalCapture { desc.deviceUID = airplayUID; desc.stream = 0 }
            desc.muteBehavior = muteBehavior

            var tapID = AudioObjectID(kAudioObjectUnknown)
            let tapSt = AudioHardwareCreateProcessTap(desc, &tapID)
            guard tapSt == noErr, tapID != kAudioObjectUnknown else {
                failures.append("Tap creation failed or returned no tap")
                if tapID != kAudioObjectUnknown {
                    let cleanup = AudioHardwareDestroyProcessTap(tapID)
                    if !DiagnosticProbeSupport.resourceIsGone(cleanup) { failures.append("Tap cleanup failed: \(HALProber.statusString(cleanup))") }
                }
                let apID = HALProber.findDevice(uid: airplayUID)
                let apSR = apID.flatMap { HALProber.getFloat64($0, selector: kAudioDevicePropertyNominalSampleRate).0 } ?? 0
                let apLat = apID.flatMap { HALProber.probeStreams($0, scope: kAudioDevicePropertyScopeOutput).first?.streamLatencyFrames } ?? 0
                out.append(TapLayoutProbeResult(
                    mode: mode, muteBehavior: muteStr, subDeviceUIDs: subs,
                    tapCreateStatus: tapSt, tapCreateStatusString: HALProber.statusString(tapSt),
                    tapFormat: nil, aggCreateStatus: nil, aggCreateStatusString: nil,
                    aggInputChannels: nil, aggOutputChannels: nil, aggOutputBuffers: nil,
                    aggSampleRate: nil, aggBufferFrames: nil, aggStreamLatenciesOutput: [],
                    aggClockDomain: nil, airplayStreamLatencyDuring: apLat, airplaySRDuring: apSR,
                    notes: "Tap creation failed",
                    failures: failures
                ))
                if failures.contains(where: { $0.contains("cleanup") }) { break }
                continue
            }

            let tapFmt = HALProber.getASBD(tapID, selector: kAudioTapPropertyFormat)

            var aggDesc: [String: Any] = [
                kAudioAggregateDeviceNameKey as String: "AirSync Layout Probe Agg",
                kAudioAggregateDeviceUIDKey as String: "com.airsync.layout.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey as String: true,
                kAudioAggregateDeviceIsStackedKey as String: false,
                kAudioAggregateDeviceTapAutoStartKey as String: true,
                kAudioAggregateDeviceTapListKey as String: [[
                    kAudioSubTapUIDKey as String: desc.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey as String: true,
                ]],
            ]
            if let master = subs.first {
                aggDesc[kAudioAggregateDeviceMainSubDeviceKey as String] = master
                aggDesc[kAudioAggregateDeviceSubDeviceListKey as String] = subs.enumerated().map { idx, uid in
                    [
                        kAudioSubDeviceUIDKey as String: uid,
                        kAudioSubDeviceDriftCompensationKey as String: idx == 0 ? 0 : 1,
                    ] as [String: Any]
                }
            }

            var aggID = AudioObjectID(kAudioObjectUnknown)
            let aggSt = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID)
            var aggInfo: HALDeviceInfo? = nil
            if aggSt == noErr, aggID != kAudioObjectUnknown {
                Thread.sleep(forTimeInterval: 0.15)
                aggInfo = HALProber.probeDevice(aggID, defaults: (0, 0, 0))
            } else { failures.append("Aggregate creation failed or returned no device") }
            if tapFmt.map(DiagnosticProbeSupport.supportsFloatIO) != true { failures.append("Missing or unsupported tap format") }
            if (aggInfo?.inputChannels ?? 0) == 0 { failures.append("Aggregate exposes no tap input channels") }

            let apID = HALProber.findDevice(uid: airplayUID)
            let apSR = apID.flatMap { HALProber.getFloat64($0, selector: kAudioDevicePropertyNominalSampleRate).0 } ?? 0
            let apLat = apID.flatMap { HALProber.probeStreams($0, scope: kAudioDevicePropertyScopeOutput).first?.streamLatencyFrames } ?? 0

            if aggID != kAudioObjectUnknown {
                let cleanup = AudioHardwareDestroyAggregateDevice(aggID)
                if !DiagnosticProbeSupport.resourceIsGone(cleanup) { failures.append("Aggregate cleanup failed: \(HALProber.statusString(cleanup))") }
            }
            let tapCleanup = AudioHardwareDestroyProcessTap(tapID)
            if !DiagnosticProbeSupport.resourceIsGone(tapCleanup) { failures.append("Tap cleanup failed: \(HALProber.statusString(tapCleanup))") }

            out.append(TapLayoutProbeResult(
                mode: mode,
                muteBehavior: muteStr,
                subDeviceUIDs: subs,
                tapCreateStatus: tapSt,
                tapCreateStatusString: HALProber.statusString(tapSt),
                tapFormat: tapFmt,
                aggCreateStatus: aggSt,
                aggCreateStatusString: HALProber.statusString(aggSt),
                aggInputChannels: aggInfo?.inputChannels,
                aggOutputChannels: aggInfo?.outputChannels,
                aggOutputBuffers: aggInfo?.outputBufferLayouts,
                aggSampleRate: aggInfo?.nominalSampleRate,
                aggBufferFrames: aggInfo?.bufferFrameSizeOutput,
                aggStreamLatenciesOutput: aggInfo?.streamsOutput.compactMap(\.streamLatencyFrames) ?? [],
                aggClockDomain: aggInfo?.clockDomain,
                airplayStreamLatencyDuring: apLat,
                airplaySRDuring: apSR,
                notes: "Layout inspection only; IOProc start and audio capture are not verified. Capture scope: \(globalCapture ? "explicit global mixdown" : airplayUID)",
                failures: failures
            ))
            if failures.contains(where: { $0.contains("cleanup") }) { break }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return out
    }
}
