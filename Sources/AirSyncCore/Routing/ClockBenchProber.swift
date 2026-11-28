import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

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
}

public struct DualClockBenchReport: Codable, Sendable {
    public let timestampISO8601: String
    public let durationSeconds: Double
    public let airplay: DeviceClockTelemetry
    public let builtin: DeviceClockTelemetry
    /// Relative clock drift `(airplayMeasuredSR / builtinMeasuredSR - 1) * 1e6` in ppm.
    public let relativeDriftAirPlayVsBuiltInPPM: Double
    public let airplayStreamLatencyBefore: UInt32
    public let airplayStreamLatencyAfter: UInt32
    public let airplaySRBefore: Double
    public let airplaySRAfter: Double
    public let notes: [String]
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
}

private final class ClockCaptureState: @unchecked Sendable {
    let maxRecords: Int
    var nowHostTimes: [UInt64]
    var outHostTimes: [UInt64]
    var outSampleTimes: [Double]
    var rateScalars: [Double]
    var frameCounts: [UInt32]
    var count: Int = 0
    let active = Atomic<Bool>(true)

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
    for (idx, b) in abl.enumerated() {
        if let ptr = b.mData {
            memset(ptr, 0, Int(b.mDataByteSize))
        }
        if idx == 0 {
            let ch = max(1, Int(b.mNumberChannels))
            frames = UInt32((Int(b.mDataByteSize) / MemoryLayout<Float>.size) / ch)
        }
    }

    guard let inClientData else { return noErr }
    let state = Unmanaged<ClockCaptureState>.fromOpaque(inClientData).takeUnretainedValue()
    let idx = state.count
    if state.active.load(ordering: .acquiring) && idx < state.maxRecords {
        state.nowHostTimes[idx] = inNow.pointee.mHostTime
        state.outHostTimes[idx] = inOutputTime.pointee.mFlags.contains(.hostTimeValid) ? inOutputTime.pointee.mHostTime : 0
        state.outSampleTimes[idx] = inOutputTime.pointee.mFlags.contains(.sampleTimeValid) ? inOutputTime.pointee.mSampleTime : -1
        state.rateScalars[idx] = inOutputTime.pointee.mFlags.contains(.rateScalarValid) ? inOutputTime.pointee.mRateScalar : -1
        state.frameCounts[idx] = frames
        state.count = idx + 1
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
        guard n >= 2 else {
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
                mRateScalarMean: nil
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
            if state.rateScalars[i] > 0 {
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
            measuredSR = elapsedSec > 0 ? Double(totalFrames) / elapsedSec : 0
        }

        let driftPPM = device.nominalSampleRate > 0
            ? (measuredSR / device.nominalSampleRate - 1.0) * 1_000_000.0
            : 0.0

        let sortedPeriods = periodsMs.sorted()
        let sortedSched = schedMs.sorted()
        let schedMean = schedMs.isEmpty ? 0 : schedMs.reduce(0, +) / Double(schedMs.count)
        let rateMean = validRateScalars.isEmpty ? nil : validRateScalars.reduce(0, +) / Double(validRateScalars.count)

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
    }

    public static func runDualClockBench(
        airplay: HALDeviceInfo,
        builtin: HALDeviceInfo,
        durationSeconds: Double = 10.0
    ) -> DualClockBenchReport {
        let maxRecs = Int(durationSeconds * 1000) + 2000
        let apState = ClockCaptureState(maxRecords: maxRecs)
        let biState = ClockCaptureState(maxRecords: maxRecs)

        let apBeforeLat = airplay.primaryOutputStreamLatency ?? 0
        let apBeforeSR = airplay.nominalSampleRate

        var apProc: AudioDeviceIOProcID?
        var biProc: AudioDeviceIOProcID?
        let apPtr = Unmanaged.passUnretained(apState).toOpaque()
        let biPtr = Unmanaged.passUnretained(biState).toOpaque()

        var apStartSt = AudioDeviceCreateIOProcID(airplay.objectID, silentClockIOProc, apPtr, &apProc)
        var biStartSt = AudioDeviceCreateIOProcID(builtin.objectID, silentClockIOProc, biPtr, &biProc)

        if apStartSt == noErr, let p = apProc {
            apStartSt = AudioDeviceStart(airplay.objectID, p)
        }
        if biStartSt == noErr, let p = biProc {
            biStartSt = AudioDeviceStart(builtin.objectID, p)
        }

        Thread.sleep(forTimeInterval: durationSeconds)

        apState.active.store(false, ordering: .releasing)
        biState.active.store(false, ordering: .releasing)

        if let p = apProc {
            AudioDeviceStop(airplay.objectID, p)
            AudioDeviceDestroyIOProcID(airplay.objectID, p)
        }
        if let p = biProc {
            AudioDeviceStop(builtin.objectID, p)
            AudioDeviceDestroyIOProcID(builtin.objectID, p)
        }

        let apAfterSR = HALProber.getFloat64(airplay.objectID, selector: kAudioDevicePropertyNominalSampleRate).0 ?? 0
        let apAfterLat = HALProber.probeStreams(airplay.objectID, scope: kAudioDevicePropertyScopeOutput).first?.streamLatencyFrames ?? 0

        let apTel = summarize(device: airplay, startStatus: apStartSt, state: apState)
        let biTel = summarize(device: builtin, startStatus: biStartSt, state: biState)

        let relDriftPPM: Double
        if apTel.measuredSampleRateHz > 0 && biTel.measuredSampleRateHz > 0 {
            relDriftPPM = (apTel.measuredSampleRateHz / biTel.measuredSampleRateHz - 1.0) * 1_000_000.0
        } else {
            relDriftPPM = 0
        }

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
            notes: notes
        )
    }

    /// Probes Process Tap + Aggregate layout for P1 & P2 WITHOUT starting IOProc (so it does not block on interactive TCC prompt).
    public static func probeTapLayoutsNonBlocking(
        airplayUID: String,
        builtinUID: String
    ) -> [TapLayoutProbeResult] {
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
            let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: myProc.map { [$0] } ?? [])
            desc.name = "AirSync Layout Probe"
            desc.uuid = UUID()
            desc.isPrivate = true
            desc.isMixdown = true
            desc.muteBehavior = muteBehavior

            var tapID = AudioObjectID(kAudioObjectUnknown)
            let tapSt = AudioHardwareCreateProcessTap(desc, &tapID)
            guard tapSt == noErr, tapID != kAudioObjectUnknown else {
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
                    notes: "Tap creation failed"
                ))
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
            }

            let apID = HALProber.findDevice(uid: airplayUID)
            let apSR = apID.flatMap { HALProber.getFloat64($0, selector: kAudioDevicePropertyNominalSampleRate).0 } ?? 0
            let apLat = apID.flatMap { HALProber.probeStreams($0, scope: kAudioDevicePropertyScopeOutput).first?.streamLatencyFrames } ?? 0

            if aggID != kAudioObjectUnknown {
                AudioHardwareDestroyAggregateDevice(aggID)
            }
            AudioHardwareDestroyProcessTap(tapID)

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
                notes: "IOProc start skipped in non-blocking layout probe (macOS 27.2 triggers interactive TCC inside AudioDeviceCreateIOProcID -> _TellServerAboutStreamUsage)"
            ))
            Thread.sleep(forTimeInterval: 0.2)
        }
        return out
    }
}
