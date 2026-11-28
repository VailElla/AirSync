import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

public enum RoutingMode: String, Codable, Sendable, CaseIterable {
    /// Primary P1-A: HomePod remains default output; unmuted Process Tap + BuiltInSpeakerDevice
    /// inside a single private aggregate (`kAudioSubTapDriftCompensationKey: true`).
    /// Software ASRC is disabled (no double drift compensation); FractionalDelayLine aligns timing.
    case p1SingleAggregate

    /// Secondary P1-B: HomePod remains default output; tap-only aggregate writes to lock-free
    /// SPSCRingBuffer; independent BuiltInSpeakerDevice HAL IOProc pulls via PI + Cubic ASRC.
    case p1DecoupledRing

    /// Fallback P2: Muted Process Tap + Non-stacked private aggregate (`BuiltIn + AirPlay`).
    /// Can delay either path (handles `L_local > L_homepod` via negative signed delay).
    case p2MutedFanOut
}

/// High-level listening mode for seamless zero-disconnect switching while HomePod stays mounted in HAL.
public enum OutputListeningMode: String, Codable, CaseIterable, Sendable {
    /// Instant zero-disconnect Mac-only playback (HomePod stays mounted & silenced; local delay bypassed).
    case macOnlyPassthrough
    /// Acoustically time-aligned Mac + HomePod simultaneous dual-speaker playback.
    case dualSync
    /// Pure Apple native HomePod output only (local Process Tap bridge stopped, zero CPU overhead).
    case homePodOnly
}

public struct DualOutputConfig: Codable, Sendable, Equatable {
    public var mode: RoutingMode
    public var homepodUID: String
    public var localUID: String
    /// Base alignment delay in ms (positive delays local BuiltIn; negative delays HomePod in P2 mode).
    /// Does NOT include `manualTrimMs` — effective delay is `initialDelayMs + manualTrimMs`.
    public var initialDelayMs: Double
    public var manualTrimMs: Double
    /// Optional previously calibrated acoustic offset relative to HAL auto alignment (`calibratedBase - halAutoBase`).
    /// Preserved across reconnects and wake events until re-calibrated or explicitly reset via `setDelayMs`.
    public var initialCalibratedHALOffsetMs: Double?
    public var localGain: Float
    public var localMuted: Bool
    public var followSystemVolume: Bool
    /// Signed relative balance offset (`local - homepod`) preserved across reconnects and synced volume steps.
    public var initialLocalVolumeOffset: Float
    /// When true (default for headless CLI), stopping restores pre-session Mac hardware volume.
    /// GUI apps with explicit system volume controls pass false so user-adjusted listening levels persist.
    public var restoreLocalHardwareOnStop: Bool
    /// When true, bypasses local alignment delay (0 ms FractionalDelayLine) and silences HomePod while keeping
    /// HomePod mounted as Default Output for instant zero-disconnect Mac-only listening.
    public var zeroDelayLocalPassthrough: Bool
    public var silenceTCCThresholdCallbacks: Int

    public init(
        mode: RoutingMode = .p1SingleAggregate,
        homepodUID: String,
        localUID: String,
        initialDelayMs: Double = 290.0,
        manualTrimMs: Double = 0.0,
        initialCalibratedHALOffsetMs: Double? = nil,
        localGain: Float = 1.0,
        localMuted: Bool = false,
        followSystemVolume: Bool = true,
        initialLocalVolumeOffset: Float = 0.0,
        restoreLocalHardwareOnStop: Bool = true,
        zeroDelayLocalPassthrough: Bool = false,
        silenceTCCThresholdCallbacks: Int = 250
    ) {
        self.mode = mode
        self.homepodUID = homepodUID
        self.localUID = localUID
        self.initialDelayMs = initialDelayMs
        self.manualTrimMs = manualTrimMs
        self.initialCalibratedHALOffsetMs = initialCalibratedHALOffsetMs
        self.localGain = localGain
        self.localMuted = localMuted
        self.followSystemVolume = followSystemVolume
        self.initialLocalVolumeOffset = initialLocalVolumeOffset
        self.restoreLocalHardwareOnStop = restoreLocalHardwareOnStop
        self.zeroDelayLocalPassthrough = zeroDelayLocalPassthrough
        self.silenceTCCThresholdCallbacks = silenceTCCThresholdCallbacks
    }
}

public struct DualOutputTelemetry: Codable, Sendable {
    public let state: String
    public let mode: RoutingMode
    public let sampleRate: Double
    public let baseDelayMs: Double
    public let manualTrimMs: Double
    public let targetLocalDelayMs: Double
    public let activeLocalDelayMs: Double
    public let targetHomePodDelayMs: Double
    public let activeHomePodDelayMs: Double
    public let tapCallbacks: UInt64
    public let outputCallbacks: UInt64
    public let nonSilentCallbacks: UInt64
    public let suspectedTCCDenied: Bool
    public let peakDBFS: Double
    public let ringFillMs: Double
    public let driftCorrectionPPM: Double
    public let underruns: UInt64
    public let overruns: UInt64
    public let homepodStreamLatencyFrames: UInt32
    public let homepodSampleRate: Double
    public let primaryVolume: Float
    public let primaryMuted: Bool
    public let localVolume: Float
    public let localMuted: Bool
    public let followSystemVolume: Bool
    public let zeroDelayLocalPassthrough: Bool
}

public enum DualOutputError: Error, CustomStringConvertible, Sendable {
    case deviceNotFound(String)
    case tapCreationFailed(OSStatus)
    case aggregateCreationFailed(OSStatus)
    case ioProcCreationFailed(OSStatus)
    case deviceStartFailed(OSStatus)
    case invalidAggregateLayout(expectedBuffers: Int, actualBuffers: Int)
    case cancelled

    public var description: String {
        switch self {
        case .deviceNotFound(let uid): return "Audio device not found: \(uid)"
        case .tapCreationFailed(let st): return "AudioHardwareCreateProcessTap failed: \(HALProber.statusString(st))"
        case .aggregateCreationFailed(let st): return "AudioHardwareCreateAggregateDevice failed: \(HALProber.statusString(st))"
        case .ioProcCreationFailed(let st): return "AudioDeviceCreateIOProcID failed: \(HALProber.statusString(st))"
        case .deviceStartFailed(let st): return "AudioDeviceStart failed: \(HALProber.statusString(st))"
        case .invalidAggregateLayout(let e, let a): return "Aggregate buffer layout mismatch (expected \(e), got \(a))"
        case .cancelled: return "Startup cancelled by stop request"
        }
    }
}

/// Real-time callback context shared lock-free between control plane and CoreAudio RT thread(s).
/// Allocated before `AudioDeviceStart`, destroyed only AFTER `AudioDeviceStop` + `AudioDeviceDestroyIOProcID`.
///
/// Concurrency invariant:
/// - `producerScratch` is accessed EXCLUSIVELY by the tap/producer IOProc thread.
/// - `consumerScratch` is accessed EXCLUSIVELY by the decoupled consumer IOProc thread (P1-B).
/// - `p2HomePodScratch` is accessed EXCLUSIVELY by `p2MutedFanOutIOProc` (same thread as producerScratch).
final class RTContext: @unchecked Sendable {
    let sampleRate: Double
    let delayLineLocal: FractionalDelayLine
    let delayLineHomePod: FractionalDelayLine?
    let localGainSmoother: GainSmoother
    let homepodGainSmoother: GainSmoother?
    let ring: SPSCRingBuffer?
    let reader: SPSCRingBuffer.ReaderCursor?
    let driftController: ClockDriftController?

    // Dedicated per-thread pre-allocated scratch buffers (ZERO cross-thread aliasing!)
    let producerScratch: UnsafeMutablePointer<Float>
    let consumerScratch: UnsafeMutablePointer<Float>
    let p2HomePodScratch: UnsafeMutablePointer<Float>
    let scratchCapacityFrames: Int

    let tapCallbacks = Atomic<UInt64>(0)
    let outputCallbacks = Atomic<UInt64>(0)
    let nonSilentCallbacks = Atomic<UInt64>(0)
    let consecutiveSilent = Atomic<UInt64>(0)
    let peakBits = Atomic<UInt32>(Float(0).bitPattern)
    let lastConsumerHostTime = Atomic<UInt64>(0)
    let lastRatePPMBits = Atomic<UInt64>(Double(0).bitPattern)
    let lastFillFramesBits = Atomic<UInt64>(Double(0).bitPattern)

    // Dynamic P2 sub-device buffer spans (handles both interleaved [2,2] and non-interleaved [1,1,2] layouts)
    let p2LocalBufferStart: Int
    let p2LocalBufferCount: Int
    let p2HomePodBufferStart: Int
    let p2HomePodBufferCount: Int

    private let tb: mach_timebase_info_data_t = {
        var t = mach_timebase_info_data_t()
        mach_timebase_info(&t)
        return t
    }()

    init(
        sampleRate: Double,
        initialLocalDelayFrames: Double,
        initialHomePodDelayFrames: Double,
        localGain: Float,
        localMuted: Bool,
        useDecoupledRing: Bool,
        useP2: Bool,
        p2LocalBufferStart: Int = 0,
        p2LocalBufferCount: Int = 1,
        p2HomePodBufferStart: Int = 1,
        p2HomePodBufferCount: Int = 1
    ) {
        self.sampleRate = sampleRate
        let maxDelayF = Int(sampleRate * 3.0)
        // In decoupled ring mode, hold a steady 25 ms (1200f @ 48kHz) ring buffer for jitter + PI ASRC
        // stability, and put the remaining delay in FractionalDelayLine so live trim/recalibration never
        // perturbs the PI clock-drift loop.
        let ringTargetFrames = useDecoupledRing ? max(512, Int((sampleRate * 0.025).rounded())) : 0
        let delayLineInitial = useDecoupledRing
            ? max(0.0, initialLocalDelayFrames - Double(ringTargetFrames))
            : max(0.0, initialLocalDelayFrames)

        self.delayLineLocal = FractionalDelayLine(
            maxDelayFrames: maxDelayF,
            initialDelaySamples: delayLineInitial
        )
        self.delayLineHomePod = useP2
            ? FractionalDelayLine(maxDelayFrames: maxDelayF, initialDelaySamples: max(0.0, initialHomePodDelayFrames))
            : nil

        self.localGainSmoother = GainSmoother(
            initialGain: 0.0, // Always fade in smoothly on start
            targetGain: localGain,
            rampMs: 20.0,
            sampleRate: sampleRate
        )
        self.localGainSmoother.setMuted(localMuted)

        self.homepodGainSmoother = useP2
            ? GainSmoother(initialGain: 0.0, targetGain: 1.0, rampMs: 15.0, sampleRate: sampleRate)
            : nil

        if useDecoupledRing {
            let r = SPSCRingBuffer(minimumCapacityFrames: 262_144)
            r.writeSilence(frameCount: ringTargetFrames)
            self.ring = r
            self.reader = r.makeReader(initialPreFillFrames: ringTargetFrames)
            self.driftController = ClockDriftController(config: DriftControllerConfig(
                sampleRate: sampleRate,
                targetFillFrames: Double(ringTargetFrames),
                halDriftCorrectionActive: false
            ))
        } else {
            self.ring = nil
            self.reader = nil
            self.driftController = nil
        }

        let cap = 8192
        self.scratchCapacityFrames = cap
        self.producerScratch = UnsafeMutablePointer<Float>.allocate(capacity: cap * 2)
        self.consumerScratch = UnsafeMutablePointer<Float>.allocate(capacity: cap * 2)
        self.p2HomePodScratch = UnsafeMutablePointer<Float>.allocate(capacity: cap * 2)
        self.producerScratch.initialize(repeating: 0, count: cap * 2)
        self.consumerScratch.initialize(repeating: 0, count: cap * 2)
        self.p2HomePodScratch.initialize(repeating: 0, count: cap * 2)

        self.p2LocalBufferStart = p2LocalBufferStart
        self.p2LocalBufferCount = p2LocalBufferCount
        self.p2HomePodBufferStart = p2HomePodBufferStart
        self.p2HomePodBufferCount = p2HomePodBufferCount
    }

    deinit {
        let count = scratchCapacityFrames * 2
        producerScratch.deinitialize(count: count)
        consumerScratch.deinitialize(count: count)
        p2HomePodScratch.deinitialize(count: count)
        producerScratch.deallocate()
        consumerScratch.deallocate()
        p2HomePodScratch.deallocate()
    }

    @inline(__always)
    func ticksToSeconds(_ dt: UInt64) -> Double {
        Double(dt) * Double(tb.numer) / Double(tb.denom) / 1e9
    }

    @inline(__always)
    func recordTapPeak(_ peak: Float) {
        tapCallbacks.wrappingAdd(1, ordering: .relaxed)
        if peak > 1e-6 {
            nonSilentCallbacks.wrappingAdd(1, ordering: .relaxed)
            consecutiveSilent.store(0, ordering: .relaxed)
        } else {
            consecutiveSilent.wrappingAdd(1, ordering: .relaxed)
        }
        peakBits.store(peak.bitPattern, ordering: .relaxed)
    }
}

// MARK: - Pure C-convention Real-Time IOProcs (never MainActor-isolated!)

private func extractTapToScratch(
    _ inInputData: UnsafePointer<AudioBufferList>,
    scratch: UnsafeMutablePointer<Float>,
    maxFrames: Int
) -> (frames: Int, peak: Float) {
    let inABL = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
    guard !inABL.isEmpty, let b0Data = inABL[0].mData, inABL[0].mDataByteSize > 0 else {
        return (0, 0)
    }
    var peak: Float = 0
    let ch0 = max(1, Int(inABL[0].mNumberChannels))
    let framesRaw = (Int(inABL[0].mDataByteSize) / MemoryLayout<Float>.size) / ch0
    var frames = min(framesRaw, maxFrames)
    if inABL.count == 1 && ch0 >= 2 {
        // Interleaved stereo/multi-channel
        let src = b0Data.assumingMemoryBound(to: Float.self)
        for i in 0..<frames {
            let l = src[i * ch0]
            let r = src[i * ch0 + 1]
            scratch[i * 2] = l
            scratch[i * 2 + 1] = r
            let p = max(abs(l), abs(r))
            if p > peak { peak = p }
        }
    } else if inABL.count >= 2, let b1Data = inABL[1].mData, inABL[1].mDataByteSize > 0 {
        // Non-interleaved stereo — clamp against both buffers' sizes!
        let frames1 = Int(inABL[1].mDataByteSize) / MemoryLayout<Float>.size
        frames = min(frames, frames1)
        let srcL = b0Data.assumingMemoryBound(to: Float.self)
        let srcR = b1Data.assumingMemoryBound(to: Float.self)
        for i in 0..<frames {
            let l = srcL[i]
            let r = srcR[i]
            scratch[i * 2] = l
            scratch[i * 2 + 1] = r
            let p = max(abs(l), abs(r))
            if p > peak { peak = p }
        }
    } else {
        // Mono
        let src = b0Data.assumingMemoryBound(to: Float.self)
        for i in 0..<frames {
            let v = src[i]
            scratch[i * 2] = v
            scratch[i * 2 + 1] = v
            let p = abs(v)
            if p > peak { peak = p }
        }
    }
    return (frames, peak)
}

private func writeInterleavedToOutputBuffer(
    src: UnsafePointer<Float>,
    frames: Int,
    outBuf: AudioBuffer
) {
    guard let mData = outBuf.mData, outBuf.mDataByteSize > 0 else { return }
    let ch = max(1, Int(outBuf.mNumberChannels))
    let maxDstFrames = (Int(outBuf.mDataByteSize) / MemoryLayout<Float>.size) / ch
    let count = min(frames, maxDstFrames)
    let dst = mData.assumingMemoryBound(to: Float.self)
    if ch >= 2 {
        for i in 0..<count {
            dst[i * ch] = src[i * 2]
            dst[i * ch + 1] = src[i * 2 + 1]
            if ch > 2 {
                for c in 2..<ch { dst[i * ch + c] = 0 }
            }
        }
    } else {
        for i in 0..<count {
            dst[i] = 0.5 * (src[i * 2] + src[i * 2 + 1])
        }
    }
}

/// Writes interleaved stereo PCM into a sub-device's AudioBufferList span (`startIndex ..< startIndex + count`),
/// seamlessly supporting both single-buffer interleaved (`count == 1`) and planar non-interleaved (`count >= 2`).
private func writeInterleavedToBufferSpan(
    src: UnsafePointer<Float>,
    frames: Int,
    outABL: UnsafeMutableAudioBufferListPointer,
    startIndex: Int,
    count: Int
) {
    guard startIndex >= 0, count >= 1, startIndex < outABL.count else { return }
    if count == 1 || startIndex + 1 >= outABL.count {
        writeInterleavedToOutputBuffer(src: src, frames: frames, outBuf: outABL[startIndex])
    } else if let dstL = outABL[startIndex].mData?.assumingMemoryBound(to: Float.self),
              let dstR = outABL[startIndex + 1].mData?.assumingMemoryBound(to: Float.self) {
        let capL = Int(outABL[startIndex].mDataByteSize) / MemoryLayout<Float>.size
        let capR = Int(outABL[startIndex + 1].mDataByteSize) / MemoryLayout<Float>.size
        let n = min(frames, min(capL, capR))
        for i in 0..<n {
            dstL[i] = src[i * 2]
            dstR[i] = src[i * 2 + 1]
        }
    }
}

/// P1-A Single-Aggregate IOProc: Tap input -> FractionalDelayLine -> GainSmoother -> BuiltIn output.
private func p1SingleAggregateIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inClientData else { return noErr }
    let ctx = Unmanaged<RTContext>.fromOpaque(inClientData).takeUnretainedValue()
    let outABL = UnsafeMutableAudioBufferListPointer(outOutputData)
    for b in outABL {
        if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) }
    }
    ctx.outputCallbacks.wrappingAdd(1, ordering: .relaxed)

    let (frames, peak) = extractTapToScratch(inInputData, scratch: ctx.producerScratch, maxFrames: ctx.scratchCapacityFrames)
    ctx.recordTapPeak(peak)
    guard frames > 0, !outABL.isEmpty else { return noErr }

    ctx.delayLineLocal.processInterleaved(
        input: ctx.producerScratch,
        output: ctx.producerScratch,
        frameCount: frames
    )
    ctx.localGainSmoother.applyInterleaved(buffer: ctx.producerScratch, frameCount: frames, channels: 2)

    writeInterleavedToBufferSpan(src: ctx.producerScratch, frames: frames, outABL: outABL, startIndex: 0, count: outABL.count)
    return noErr
}

/// P1-B Producer IOProc (Tap-only aggregate): writes captured audio to lock-free SPSCRingBuffer.
/// Uses `ctx.producerScratch` EXCLUSIVELY (never aliases consumer's scratch!).
func p1RingProducerIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inClientData else { return noErr }
    let ctx = Unmanaged<RTContext>.fromOpaque(inClientData).takeUnretainedValue()
    let (frames, peak) = extractTapToScratch(inInputData, scratch: ctx.producerScratch, maxFrames: ctx.scratchCapacityFrames)
    ctx.recordTapPeak(peak)
    if frames > 0 {
        let ht = inNow.pointee.mFlags.contains(.hostTimeValid) ? inNow.pointee.mHostTime : mach_absolute_time()
        let nowSec = ctx.ticksToSeconds(ht)
        ctx.ring?.writeInterleaved(from: ctx.producerScratch, frameCount: frames, channels: 2, hostTimeSeconds: nowSec)
    }
    return noErr
}

/// P1-B Consumer IOProc (BuiltInSpeakerDevice): runs PI + cubic ASRC off SPSCRingBuffer.
/// Uses `ctx.consumerScratch` EXCLUSIVELY (never aliases producer's scratch!).
func p1RingConsumerIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inClientData else { return noErr }
    let ctx = Unmanaged<RTContext>.fromOpaque(inClientData).takeUnretainedValue()
    let outABL = UnsafeMutableAudioBufferListPointer(outOutputData)
    for b in outABL {
        if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) }
    }
    ctx.outputCallbacks.wrappingAdd(1, ordering: .relaxed)
    guard let reader = ctx.reader, let controller = ctx.driftController, !outABL.isEmpty else { return noErr }

    let ch0 = max(1, Int(outABL[0].mNumberChannels))
    let frames = min((Int(outABL[0].mDataByteSize) / MemoryLayout<Float>.size) / ch0, ctx.scratchCapacityFrames)
    guard frames > 0 else { return noErr }

    let targetF = Int(controller.config.targetFillFrames.rounded())
    // Startup gate: on macOS 27.2 a tap-only aggregate can take ~150-200ms after AudioDeviceStart to deliver
    // its first callback while BuiltInSpeakerDevice starts within ~10ms. Outputting silence until the producer
    // is actively delivering frames eliminates startup underruns and PI wind-up completely.
    if ctx.lastConsumerHostTime.load(ordering: .relaxed) == 0 {
        let tapCount = ctx.tapCallbacks.load(ordering: .acquiring)
        let written = ctx.ring?.totalFramesWritten ?? 0
        if tapCount < 2 && written <= UInt64(targetF + frames) {
            return noErr
        }
    }

    let validNowHT = inNow.pointee.mFlags.contains(.hostTimeValid) && inNow.pointee.mHostTime > 0
    let nowHT = validNowHT ? inNow.pointee.mHostTime : max(1, mach_absolute_time())
    let prevHT = ctx.lastConsumerHostTime.exchange(nowHT, ordering: .relaxed)
    let nominalDt = Double(frames) / ctx.sampleRate
    let dt: Double
    if prevHT == 0 || nowHT <= prevHT {
        dt = nominalDt
    } else {
        let measuredDt = ctx.ticksToSeconds(nowHT &- prevHT)
        dt = (measuredDt > 0.0 && measuredDt < 1.0) ? measuredDt : nominalDt
    }
    let nowSec = ctx.ticksToSeconds(nowHT)

    // Align reader cleanly on very first active consumer callback (accounting for sub-block timestamp interpolation)
    // so continuous fill starts right at targetFillFrames with zero startup transient!
    if prevHT == 0 {
        reader.reset(targetFillFrames: targetF)
        let initFill = reader.continuousFillFrames(atHostTimeSeconds: nowSec, nominalSampleRate: ctx.sampleRate)
        let extra = Int((initFill - controller.config.targetFillFrames).rounded())
        if extra > 0 && extra < targetF / 2 {
            reader.reset(targetFillFrames: targetF - extra)
        }
    }

    let fill = reader.continuousFillFrames(atHostTimeSeconds: nowSec, nominalSampleRate: ctx.sampleRate)
    let ratio = controller.update(currentFillFrames: fill, dtSeconds: dt)
    ctx.lastFillFramesBits.store(fill.bitPattern, ordering: .relaxed)
    ctx.lastRatePPMBits.store(((ratio - 1.0) * 1_000_000.0).bitPattern, ordering: .relaxed)

    _ = reader.readResampledInterleaved(
        into: ctx.consumerScratch,
        frameCount: frames,
        rateRatio: ratio,
        targetRecoverFill: Int(controller.config.targetFillFrames.rounded())
    )
    ctx.delayLineLocal.processInterleaved(
        input: ctx.consumerScratch,
        output: ctx.consumerScratch,
        frameCount: frames
    )
    ctx.localGainSmoother.applyInterleaved(buffer: ctx.consumerScratch, frameCount: frames, channels: 2)

    writeInterleavedToBufferSpan(src: ctx.consumerScratch, frames: frames, outABL: outABL, startIndex: 0, count: outABL.count)
    return noErr
}

/// P2 Muted Fan-Out IOProc: writes to both Local and HomePod buffer spans with independent delay lines.
func p2MutedFanOutIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inClientData else { return noErr }
    let ctx = Unmanaged<RTContext>.fromOpaque(inClientData).takeUnretainedValue()
    let outABL = UnsafeMutableAudioBufferListPointer(outOutputData)
    for b in outABL {
        if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) }
    }
    ctx.outputCallbacks.wrappingAdd(1, ordering: .relaxed)

    let (frames, peak) = extractTapToScratch(inInputData, scratch: ctx.producerScratch, maxFrames: ctx.scratchCapacityFrames)
    ctx.recordTapPeak(peak)
    guard frames > 0, outABL.count >= (ctx.p2LocalBufferCount + ctx.p2HomePodBufferCount) else { return noErr }

    // 1. Render HomePod slot into dedicated `p2HomePodScratch` before local delay mutates `producerScratch`
    if let dlHP = ctx.delayLineHomePod {
        dlHP.processInterleaved(input: ctx.producerScratch, output: ctx.p2HomePodScratch, frameCount: frames)
    } else {
        memcpy(ctx.p2HomePodScratch, ctx.producerScratch, frames * 2 * MemoryLayout<Float>.size)
    }
    ctx.homepodGainSmoother?.applyInterleaved(buffer: ctx.p2HomePodScratch, frameCount: frames, channels: 2)
    writeInterleavedToBufferSpan(
        src: ctx.p2HomePodScratch,
        frames: frames,
        outABL: outABL,
        startIndex: ctx.p2HomePodBufferStart,
        count: ctx.p2HomePodBufferCount
    )

    // 2. Render Local slot in-place in `producerScratch`
    ctx.delayLineLocal.processInterleaved(input: ctx.producerScratch, output: ctx.producerScratch, frameCount: frames)
    ctx.localGainSmoother.applyInterleaved(buffer: ctx.producerScratch, frameCount: frames, channels: 2)
    writeInterleavedToBufferSpan(
        src: ctx.producerScratch,
        frames: frames,
        outABL: outABL,
        startIndex: ctx.p2LocalBufferStart,
        count: ctx.p2LocalBufferCount
    )
    return noErr
}

// MARK: - DualOutputEngine

/// Production CoreAudio dual-output engine implementing P1-A, P1-B, and P2 with
/// non-blocking TCC-safe startup, click-free delay/gain control, volume following, sleep/wake & reconnect resilience.
public final class DualOutputEngine: @unchecked Sendable {
    private let controlQueue = DispatchQueue(label: "com.airsync.dual-engine.control")
    private let calibrationQueue = DispatchQueue(label: "com.airsync.dual-engine.calibration", qos: .userInitiated)
    /// Lightweight lock ONLY for fast state/telemetry reads (NEVER held across CoreAudio blocking calls!).
    private let stateLock = NSLock()
    private let stopRequested = Atomic<Bool>(false)
    private let calibrationCancelled = Atomic<Bool>(false)

    // Owned by controlQueue; mirrored under stateLock for non-blocking telemetry/state reads.
    private var config: DualOutputConfig?
    private var sampleRate: Double = 48_000.0
    private var stateMachine = SyncStateMachine()
    private var cachedHomePodSR: Double = 0
    private var cachedHomePodStreamLat: UInt32 = 0
    private var calibrationProbeOffsetMs: Double = 0.0
    private var passthroughZeroDelay: Bool = false
    /// Measured acoustic residual relative to HAL auto alignment (`calibratedBase - halAutoBase`), preserved across reconnects.
    private var calibratedHALOffsetMs: Double?
    private var preSessionLocalDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var preSessionLocalVolume: Float32?
    private var preSessionLocalMuted: Bool?
    private var preSessionLocalSampleRate: Double?
    private var shouldRestorePreSessionLocalVolume: Bool = false
    private var reconnectRetryWorkItem: DispatchWorkItem?
    private var reconnectRetryAttempt: Int = 0

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var tapAggregateID = AudioObjectID(kAudioObjectUnknown)
    private var tapIOProcID: AudioDeviceIOProcID?
    private var localDeviceID = AudioObjectID(kAudioObjectUnknown)
    private var localIOProcID: AudioDeviceIOProcID?
    private var homepodDeviceID = AudioObjectID(kAudioObjectUnknown)

    private var rtContext: RTContext?
    private var volumeFollower: VolumeFollower?
    private var halMonitor: HALMonitor?

    public var onLog: (@Sendable (String) -> Void)?
    public var onStateChanged: (@Sendable (SyncState) -> Void)?
    /// Fired whenever `DualOutputEngine` updates `initialDelayMs` internally (adaptive streamLatency or calibration).
    public var onBaseDelayChanged: (@Sendable (Double, String) -> Void)?
    /// Fired whenever hardware or user-driven HomePod/Mac volume or mute state changes during an active session.
    public var onVolumeChanged: (@Sendable (VolumeSnapshot) -> Void)?

    public init() {}

    deinit {
        stopSync()
    }

    /// Non-blocking state read (safe to call from `@MainActor` even while `AudioDeviceCreateIOProcID` awaits TCC!).
    public var currentState: SyncState {
        stateLock.lock()
        let s = stateMachine.state
        stateLock.unlock()
        return s
    }

    /// Current calibrated acoustic residual relative to HAL auto alignment, if calibrated.
    public var currentCalibratedHALOffsetMs: Double? {
        stateLock.lock()
        let v = calibratedHALOffsetMs
        stateLock.unlock()
        return v
    }

    /// True while running in instant zero-disconnect Mac-only passthrough mode (delay bypassed, HomePod silenced).
    public var isZeroDelayLocalPassthrough: Bool {
        stateLock.lock()
        let v = passthroughZeroDelay
        stateLock.unlock()
        return v
    }

    /// Starts the engine asynchronously on `controlQueue` so macOS 27.2's synchronous TCC IPC
    /// inside `AudioDeviceCreateIOProcID` never freezes `@MainActor` / UI.
    public func startAsync(config: DualOutputConfig, completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        stopRequested.store(false, ordering: .releasing)
        controlQueue.async { [weak self] in
            guard let self else { return }
            do {
                try self.startPipelineInternal(config: config, isInitialUserStart: true)
                completion(.success(()))
            } catch {
                self.teardownResources(fadeOut: false, stopMonitor: true, restoreLocalHardware: true)
                if case DualOutputError.cancelled = error {
                    completion(.failure(error))
                    return
                }
                self.emitState(.pipelineFailed("\(error)"))
                completion(.failure(error))
            }
        }
    }

    /// Synchronous start (for CLI usage).
    public func startSync(config: DualOutputConfig) throws {
        stopRequested.store(false, ordering: .releasing)
        try controlQueue.sync {
            do {
                try startPipelineInternal(config: config, isInitialUserStart: true)
            } catch {
                teardownResources(fadeOut: false, stopMonitor: true, restoreLocalHardware: true)
                if case DualOutputError.cancelled = error {
                    throw error
                }
                emitState(.pipelineFailed("\(error)"))
                throw error
            }
        }
    }

    /// Non-blocking async stop (safe to call from `@MainActor` even while `AudioDeviceCreateIOProcID` awaits TCC!).
    public func stopAsync(completion: (@Sendable () -> Void)? = nil) {
        stopRequested.store(true, ordering: .releasing)
        calibrationCancelled.store(true, ordering: .releasing)
        controlQueue.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            self.stopInternalOnControlQueue()
            completion?()
        }
    }

    /// Synchronous stop (for CLI exit / deinit).
    public func stopSync() {
        stopRequested.store(true, ordering: .releasing)
        calibrationCancelled.store(true, ordering: .releasing)
        controlQueue.sync {
            stopInternalOnControlQueue()
        }
    }

    /// Notifies engine that macOS is entering sleep (pauses pipeline cleanly via `SyncStateMachine`).
    public func handleSystemWillSleep() {
        calibrationCancelled.store(true, ordering: .releasing)
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.cancelReconnectRetry()
            let actions = self.mutateStateMachine { $0.handle(.systemWillSleep) }
            self.executeActions(actions)
        }
    }

    /// Notifies engine that macOS woke from sleep (restarts dual output or falls back to local speakers).
    public func handleSystemDidWake() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let savedHPUID = self.stateMachine.homepodUID
            self.stateLock.unlock()
            let hpPresent: Bool
            if let uid = savedHPUID, HALProber.findLiveOutputDevice(uid: uid) != nil {
                hpPresent = true
            } else if let newDev = HALProber.findFirstLiveOutputDevice(transport: kAudioDeviceTransportTypeAirPlay),
                      let newUID = HALProber.getString(newDev, selector: kAudioDevicePropertyDeviceUID).0 {
                // HomePod reappeared with a fresh UID after wake
                let actions = self.mutateStateMachine { $0.handle(.homepodReappeared(newUID: newUID)) }
                self.executeActions(actions)
                return
            } else {
                hpPresent = false
            }
            let actions = self.mutateStateMachine { $0.handle(.systemDidWake(homepodPresent: hpPresent)) }
            self.executeActions(actions)
        }
    }

    /// Updates base alignment delay in milliseconds (click-free slew or raised-cosine crossfade).
    /// Positive values delay local BuiltIn; negative values delay HomePod when in P2 mode.
    public func setDelayMs(_ delayMs: Double) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            let clamped = max(-3000.0, min(3000.0, delayMs.isFinite ? delayMs : 0.0))
            self.stateLock.lock()
            self.config?.initialDelayMs = clamped
            self.calibratedHALOffsetMs = nil
            let cfg = self.config
            let ctx = self.rtContext
            let sr = self.sampleRate
            self.stateLock.unlock()
            if let cfg, let ctx {
                self.applyDelayTargets(cfg: cfg, ctx: ctx, sampleRate: sr)
            }
        }
    }

    /// Atomically applies a freshly probed HAL auto-alignment delay, clearing any saved acoustic offset,
    /// optionally resetting `manualTrimMs` to `0.0`, and syncing cached HomePod `streamLatency` / `sampleRate`
    /// so subsequent adaptive HAL events compute deltas from this exact snapshot.
    public func applyAutoHALDelay(
        _ baseDelayMs: Double,
        resetManualTrim: Bool = true,
        homepodStreamLatencyFrames: UInt32? = nil,
        homepodSampleRate: Double? = nil,
        completion: (@Sendable (DualOutputTelemetry) -> Void)? = nil
    ) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            let finiteBase = baseDelayMs.isFinite ? baseDelayMs : 0.0
            self.stateLock.lock()
            if var cfg = self.config {
                if resetManualTrim {
                    cfg.manualTrimMs = 0.0
                }
                if cfg.mode == .p2MutedFanOut {
                    cfg.initialDelayMs = max(-3000.0, min(3000.0, finiteBase))
                } else {
                    cfg.initialDelayMs = max(min(0.0, -cfg.manualTrimMs), min(3000.0, finiteBase))
                }
                self.config = cfg
            }
            self.calibratedHALOffsetMs = nil
            if let hpLat = homepodStreamLatencyFrames, hpLat > 0 {
                self.cachedHomePodStreamLat = hpLat
            }
            if let hpSR = homepodSampleRate, hpSR > 0 {
                self.cachedHomePodSR = hpSR
            }
            let updatedCfg = self.config
            let ctx = self.rtContext
            let sr = self.sampleRate
            let liveLat = self.cachedHomePodStreamLat
            let liveSR = self.cachedHomePodSR
            self.stateLock.unlock()

            if let updatedCfg, let ctx {
                self.applyDelayTargets(cfg: updatedCfg, ctx: ctx, sampleRate: sr)
                self.onLog?(String(
                    format: "Auto HAL delay applied: base=%.2f ms, trim=%+.2f ms (HomePod %uf @ %.0f Hz)",
                    updatedCfg.initialDelayMs, updatedCfg.manualTrimMs, liveLat, liveSR
                ))
            }
            if let completion {
                completion(self.telemetrySnapshot())
            }
        }
    }

    internal func installTestContextForUnitTests(
        config: DualOutputConfig,
        rtContext: RTContext,
        sampleRate: Double = 48_000.0,
        calibratedHALOffsetMs: Double? = nil,
        cachedHomePodStreamLat: UInt32 = 0,
        cachedHomePodSR: Double = 48_000.0
    ) {
        controlQueue.sync {
            stateLock.lock()
            self.config = config
            self.rtContext = rtContext
            self.sampleRate = sampleRate
            self.calibratedHALOffsetMs = calibratedHALOffsetMs
            self.cachedHomePodStreamLat = cachedHomePodStreamLat
            self.cachedHomePodSR = cachedHomePodSR
            self.passthroughZeroDelay = config.zeroDelayLocalPassthrough
            stateLock.unlock()
        }
    }

    /// Seamlessly toggles instant zero-disconnect Mac-only passthrough mode while running:
    /// - `true`: silences HomePod (preserving HAL mount & pre-mute tap), unmutes Mac, and crossfades
    ///   `FractionalDelayLine` smoothly down to 0 ms for low-latency Mac speaker listening.
    /// - `false`: restores HomePod's previous mute state and smoothly crossfades `FractionalDelayLine`
    ///   back to the calibrated dual-speaker alignment delay (`baseDelayMs + manualTrimMs`).
    public func setZeroDelayLocalPassthrough(
        _ enabled: Bool,
        completion: (@Sendable (DualOutputTelemetry) -> Void)? = nil
    ) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self.passthroughZeroDelay = enabled
            self.config?.zeroDelayLocalPassthrough = enabled
            if enabled {
                self.config?.localMuted = false
            }
            let cfg = self.config
            let ctx = self.rtContext
            let sr = self.sampleRate
            let vf = self.volumeFollower
            self.stateLock.unlock()

            if let cfg, let ctx {
                self.applyDelayTargets(cfg: cfg, ctx: ctx, sampleRate: sr)
                if enabled {
                    ctx.localGainSmoother.setMuted(false)
                }
            }
            vf?.setPrimarySilencedForLocalOnly(enabled)
            self.onLog?(enabled
                ? "Switched instantaneously to Mac-only zero-delay passthrough (HomePod kept mounted & muted)"
                : "Switched instantaneously back to synchronized Mac + HomePod dual output")
            if let completion {
                completion(self.telemetrySnapshot())
            }
        }
    }

    /// Updates manual fine trim in milliseconds (e.g. -50 .. +50 ms).
    public func setManualTrimMs(_ trimMs: Double) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            let clamped = max(-500.0, min(500.0, trimMs.isFinite ? trimMs : 0.0))
            self.stateLock.lock()
            self.config?.manualTrimMs = clamped
            let cfg = self.config
            let ctx = self.rtContext
            let sr = self.sampleRate
            self.stateLock.unlock()
            if let cfg, let ctx {
                self.applyDelayTargets(cfg: cfg, ctx: ctx, sampleRate: sr)
            }
        }
    }

    public func setLocalGain(_ gain: Float) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self.config?.localGain = gain
            let ctx = self.rtContext
            self.stateLock.unlock()
            ctx?.localGainSmoother.setTargetGain(gain)
        }
    }

    public func setLocalMuted(_ muted: Bool) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self.config?.localMuted = muted
            let follow = self.config?.followSystemVolume ?? true
            let ctx = self.rtContext
            let vf = self.volumeFollower
            self.stateLock.unlock()
            let mirroredMute = vf?.currentSnapshot().shouldMirrorMuteToLocal ?? false
            let hwLocalMuted = vf?.isLocalMuted ?? false
            ctx?.localGainSmoother.setMuted(muted || hwLocalMuted || (follow && mirroredMute))
        }
    }

    /// Live-toggles volume sync mode (HomePod + Mac linked vs independent) without stopping dual output.
    public func setFollowSystemVolume(_ enabled: Bool) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self.config?.followSystemVolume = enabled
            let vf = self.volumeFollower
            self.stateLock.unlock()
            vf?.setMirrorEnabled(enabled)
        }
    }

    /// Synchronously sets BOTH HomePod and Mac hardware volumes while preserving relative balance offset.
    public func setSyncedMasterVolume(_ value: Float) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            if value > 0.001 {
                self.config?.localMuted = false
            }
            let vf = self.volumeFollower
            self.stateLock.unlock()
            vf?.setSyncedMasterVolume(value)
        }
    }

    /// Synchronously mutes or unmutes BOTH HomePod and Mac.
    public func setSyncedMasterMuted(_ muted: Bool) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self.config?.localMuted = muted
            let vf = self.volumeFollower
            self.stateLock.unlock()
            vf?.setSyncedMasterMute(muted)
        }
    }

    /// Adjusts HomePod hardware volume independently without overwriting Mac volume.
    public func setHomePodVolume(_ value: Float) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let vf = self.volumeFollower
            self.stateLock.unlock()
            vf?.setPrimaryVolumeIndependent(value)
        }
    }

    /// Mutes or unmutes HomePod independently while keeping Mac playing (pre-mute Process Tap!).
    public func setHomePodMuted(_ muted: Bool) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let vf = self.volumeFollower
            self.stateLock.unlock()
            vf?.setPrimaryMuteIndependent(muted)
        }
    }

    /// Adjusts Mac hardware volume independently without changing HomePod volume.
    public func setLocalHardwareVolume(_ value: Float) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            if value > 0.001 {
                self.config?.localMuted = false
            }
            let vf = self.volumeFollower
            self.stateLock.unlock()
            vf?.setLocalVolumeIndependent(value)
        }
    }

    /// Mutes or unmutes Mac speaker independently (hardware mute + click-free DSP fade) without affecting HomePod.
    public func setLocalHardwareMuted(_ muted: Bool) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self.config?.localMuted = muted
            let vf = self.volumeFollower
            let ctx = self.rtContext
            let follow = self.config?.followSystemVolume ?? true
            self.stateLock.unlock()
            vf?.setLocalMuteIndependent(muted)
            let mirroredMute = vf?.currentSnapshot().shouldMirrorMuteToLocal ?? false
            ctx?.localGainSmoother.setMuted(muted || (follow && mirroredMute))
        }
    }

    /// Aligns Mac hardware volume equal to HomePod volume and resets balance offset to 0.
    public func alignVolumesEqual() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self.config?.initialLocalVolumeOffset = 0.0
            let vf = self.volumeFollower
            self.stateLock.unlock()
            vf?.alignEqualToPrimary()
        }
    }

    /// Non-blocking snapshot of live HomePod & Mac volumes while the engine is active.
    public func currentVolumeSnapshot() -> VolumeSnapshot? {
        stateLock.lock()
        let vf = volumeFollower
        stateLock.unlock()
        return vf?.currentSnapshot()
    }

    /// Cancels any in-flight interactive acoustic calibration immediately.
    public func cancelAcousticCalibration() {
        calibrationCancelled.store(true, ordering: .releasing)
    }

    /// Runs optional on-demand live acoustic calibration while the engine is `.active`.
    /// Uses `/usr/bin/afplay` (separate PID -> not excluded by Process Tap) and opens the built-in
    /// microphone ONLY for the brief measurement window (~5-6s), closing it unconditionally on completion.
    public func runInteractiveAcousticCalibration(
        amplitude: Float = 0.30,
        completion: @escaping @Sendable (Result<AcousticCalibrationResult, Error>) -> Void
    ) {
        controlQueue.async { [weak self] in
            guard let self else {
                completion(.failure(AcousticCalibrationError.cancelled))
                return
            }
            self.stateLock.lock()
            let curState = self.stateMachine.state
            let cfg = self.config
            let vf = self.volumeFollower
            self.stateLock.unlock()

            guard curState == .active, let cfg else {
                completion(.failure(AcousticCalibrationError.engineNotActive))
                return
            }
            let primaryMuted = vf?.isPrimaryMuted ?? false
            let localMutedHW = vf?.isLocalMuted ?? false
            let localOnly = self.isZeroDelayLocalPassthrough
            if localOnly || cfg.localMuted || localMutedHW || cfg.localGain < 0.05 || primaryMuted {
                completion(.failure(AcousticCalibrationError.localMutedOrZeroGain))
                return
            }

            let actions = self.mutateStateMachine { $0.handle(.calibrationRequested) }
            guard !actions.isEmpty else {
                completion(.failure(AcousticCalibrationError.engineNotActive))
                return
            }
            self.calibrationCancelled.store(false, ordering: .releasing)

            let startBaseDelay = cfg.initialDelayMs
            let startTrim = cfg.manualTrimMs
            let mode = cfg.mode

            self.calibrationQueue.async { [weak self] in
                guard let self else {
                    completion(.failure(AcousticCalibrationError.cancelled))
                    return
                }
                do {
                    // Wait briefly for tap producer + ring PI loop to reach steady state before measuring
                    // (prevents biasing calibration if invoked immediately after AudioDeviceStart).
                    let settleDeadline = Date().addingTimeInterval(3.0)
                    while Date() < settleDeadline {
                        if self.calibrationCancelled.load(ordering: .acquiring) || self.stopRequested.load(ordering: .acquiring) {
                            throw AcousticCalibrationError.cancelled
                        }
                        let snap = self.telemetrySnapshot()
                        let producerReady = snap.tapCallbacks >= 15
                        let ringReady = (mode != .p1DecoupledRing)
                            || (snap.ringFillMs > 0.0 && abs(snap.ringFillMs - 25.0) < 0.75)
                        if producerReady && ringReady {
                            break
                        }
                        Thread.sleep(forTimeInterval: 0.05)
                    }

                    let result = try AcousticCalibrator.runLiveTwoOffsetCalibration(
                        currentBaseDelayMs: startBaseDelay,
                        amplitude: amplitude,
                        isCancelled: { [weak self] in
                            guard let self else { return true }
                            return self.calibrationCancelled.load(ordering: .acquiring)
                                || self.stopRequested.load(ordering: .acquiring)
                        },
                        setProbeOffsetMs: { [weak self] offset in
                            self?.setCalibrationProbeOffsetMs(offset)
                        },
                        onProgress: { [weak self] msg in
                            self?.onLog?(msg)
                        }
                    )

                    let finalBase: Double
                    if mode == .p2MutedFanOut {
                        finalBase = max(-3000.0, min(3000.0, result.newBaseDelayMs))
                    } else {
                        let minBase = min(0.0, -startTrim)
                        finalBase = max(minBase, min(3000.0, result.newBaseDelayMs))
                    }

                    let calibratedResult = AcousticCalibrationResult(
                        previousBaseDelayMs: result.previousBaseDelayMs,
                        newBaseDelayMs: finalBase,
                        residualErrorMs: result.residualErrorMs,
                        suggestedDeltaMs: result.suggestedDeltaMs,
                        consistencyErrorMs: result.consistencyErrorMs,
                        validBurstsOffset1: result.validBurstsOffset1,
                        validBurstsOffset2: result.validBurstsOffset2,
                        medianDeltaOffset1Ms: result.medianDeltaOffset1Ms,
                        medianDeltaOffset2Ms: result.medianDeltaOffset2Ms
                    )

                    self.controlQueue.async { [weak self] in
                        guard let self else {
                            completion(.failure(AcousticCalibrationError.cancelled))
                            return
                        }
                        self.stateLock.lock()
                        self.calibrationProbeOffsetMs = 0.0
                        let stillCalibrating = (self.stateMachine.state == .calibrating)
                        let activeCfg = self.config
                        self.stateLock.unlock()

                        guard stillCalibrating else {
                            completion(.failure(AcousticCalibrationError.cancelled))
                            return
                        }

                        // Record calibrated acoustic residual vs current HAL auto estimate so reconnects
                        // & sleep/wake adapt to HAL streamLatency shifts WITHOUT wiping out calibration!
                        if let activeCfg {
                            let snap = HALProber.snapshot(outputsOnly: true)
                            if let hpInfo = snap.devices.first(where: { $0.uid == activeCfg.homepodUID }),
                               let locInfo = snap.devices.first(where: { $0.uid == activeCfg.localUID }) {
                                let (_, halBase) = Self.computeAutoAlignment(
                                    mode: activeCfg.mode,
                                    homepod: hpInfo,
                                    local: locInfo,
                                    manualTrimMs: activeCfg.manualTrimMs
                                )
                                let liveLat = hpInfo.primaryOutputStreamLatency ?? 0
                                self.stateLock.lock()
                                self.calibratedHALOffsetMs = finalBase - halBase
                                if liveLat > 0 {
                                    self.cachedHomePodStreamLat = liveLat
                                }
                                self.stateLock.unlock()
                            }
                        }

                        let finActions = self.mutateStateMachine { $0.handle(.calibrationFinished(offsetMs: finalBase)) }
                        self.executeActions(finActions)
                        completion(.success(calibratedResult))
                    }
                } catch {
                    self.controlQueue.async { [weak self] in
                        guard let self else {
                            completion(.failure(error))
                            return
                        }
                        self.stateLock.lock()
                        self.calibrationProbeOffsetMs = 0.0
                        let curCfg = self.config
                        let liveCtx = self.rtContext
                        let sr = self.sampleRate
                        self.stateLock.unlock()
                        if let curCfg, let liveCtx {
                            self.applyDelayTargets(cfg: curCfg, ctx: liveCtx, sampleRate: sr)
                        }
                        self.emitState(.calibrationFailed("\(error)"))
                        // Reconcile any adaptive streamLatency shift that occurred while .calibrating
                        self.reconcileAdaptiveHomePodStreamLatencyIfActive()
                        completion(.failure(error))
                    }
                }
            }
        }
    }

    private func setCalibrationProbeOffsetMs(_ offsetMs: Double) {
        stateLock.lock()
        calibrationProbeOffsetMs = offsetMs
        let cfg = config
        let ctx = rtContext
        let sr = sampleRate
        stateLock.unlock()
        if let cfg, let ctx {
            applyDelayTargets(cfg: cfg, ctx: ctx, sampleRate: sr)
        }
    }

    /// Non-blocking telemetry snapshot safe to call on `@MainActor` even while `controlQueue` awaits TCC.
    public func telemetrySnapshot() -> DualOutputTelemetry {
        stateLock.lock()
        let curState = stateMachine.state
        let cfg = config
        let sr = sampleRate
        let ctx = rtContext
        let vf = volumeFollower
        let hpSR = cachedHomePodSR
        let hpLat = cachedHomePodStreamLat
        stateLock.unlock()

        let mode = cfg?.mode ?? .p1SingleAggregate
        let tapCbs = ctx?.tapCallbacks.load(ordering: .relaxed) ?? 0
        let outCbs = ctx?.outputCallbacks.load(ordering: .relaxed) ?? 0
        let nonSilent = ctx?.nonSilentCallbacks.load(ordering: .relaxed) ?? 0
        let consecSilent = ctx?.consecutiveSilent.load(ordering: .relaxed) ?? 0
        let peak = Float(bitPattern: ctx?.peakBits.load(ordering: .relaxed) ?? 0)
        let peakDB = peak > 1e-6 ? 20.0 * log10(Double(peak)) : -120.0
        let threshold = UInt64(cfg?.silenceTCCThresholdCallbacks ?? 250)
        let suspectedTCC = (nonSilent == 0 && consecSilent >= threshold)

        // Feed audio/silence TCC telemetry signals asynchronously into SyncStateMachine if needed
        if nonSilent > 0 && (curState == .awaitingTCC || curState == .tccDenied) {
            controlQueue.async { [weak self] in
                self?.emitState(.audioSignalDetected)
            }
        } else if suspectedTCC && (curState == .active || curState == .awaitingTCC) {
            controlQueue.async { [weak self] in
                self?.emitState(.silentCallbacksThresholdReached)
            }
        }

        let fillFrames = Double(bitPattern: ctx?.lastFillFramesBits.load(ordering: .relaxed) ?? 0)
        let ppm = Double(bitPattern: ctx?.lastRatePPMBits.load(ordering: .relaxed) ?? 0)

        let targetLocalDLMs = (ctx?.delayLineLocal.targetDelaySamples ?? 0) / max(1.0, sr) * 1000.0
        let activeLocalDLMs = (ctx?.delayLineLocal.activeDelaySamples ?? 0) / max(1.0, sr) * 1000.0
        let targetHPDelayMs = (ctx?.delayLineHomePod?.targetDelaySamples ?? 0) / max(1.0, sr) * 1000.0
        let activeHPDelayMs = (ctx?.delayLineHomePod?.activeDelaySamples ?? 0) / max(1.0, sr) * 1000.0

        let ringMs = fillFrames / max(1.0, sr) * 1000.0
        let totalTargetLocalMs = (mode == .p1DecoupledRing)
            ? ((ctx?.driftController?.config.targetFillFrames ?? 0) / max(1.0, sr) * 1000.0 + targetLocalDLMs)
            : targetLocalDLMs
        let totalActiveLocalMs = (mode == .p1DecoupledRing) ? (ringMs + activeLocalDLMs) : activeLocalDLMs

        return DualOutputTelemetry(
            state: "\(curState)",
            mode: mode,
            sampleRate: sr,
            baseDelayMs: cfg?.initialDelayMs ?? 0.0,
            manualTrimMs: cfg?.manualTrimMs ?? 0.0,
            targetLocalDelayMs: totalTargetLocalMs,
            activeLocalDelayMs: totalActiveLocalMs,
            targetHomePodDelayMs: targetHPDelayMs,
            activeHomePodDelayMs: activeHPDelayMs,
            tapCallbacks: tapCbs,
            outputCallbacks: outCbs,
            nonSilentCallbacks: nonSilent,
            suspectedTCCDenied: suspectedTCC,
            peakDBFS: peakDB,
            ringFillMs: ringMs,
            driftCorrectionPPM: ppm,
            underruns: ctx?.reader?.underrunCount ?? 0,
            overruns: ctx?.reader?.overrunCount ?? 0,
            homepodStreamLatencyFrames: hpLat,
            homepodSampleRate: hpSR,
            primaryVolume: vf?.currentPrimaryVolume ?? 0.0,
            primaryMuted: vf?.isPrimaryMuted ?? false,
            localVolume: vf?.currentLocalVolume ?? 0.0,
            localMuted: (cfg?.localMuted ?? false) || (vf?.isLocalMuted ?? false),
            followSystemVolume: cfg?.followSystemVolume ?? true,
            zeroDelayLocalPassthrough: isZeroDelayLocalPassthrough
        )
    }

    // MARK: - Private Helpers

    /// Computes non-ring pipeline overhead (ms) empirically calibrated on macOS 27.2 hardware.
    /// Note: For `p1DecoupledRing`, `DualOutputEngine` already accounts for the 25 ms ring inside `initialDelayMs`
    /// (`delayLine = totalDelay - ringTarget`), so this MUST NOT include the 25 ms ring (prevents double-subtraction!).
    public static func recommendedPipelineOverheadMs(
        mode: RoutingMode,
        homepodBufferMs: Double,
        localBufferMs: Double
    ) -> Double {
        switch mode {
        case .p1SingleAggregate:
            // Empirically measured 16.49 ms on macOS 27.2: BuiltIn(10.67ms) + AirPlay(2.67ms) + tap mixdown(~3.15ms)
            return localBufferMs + homepodBufferMs + 3.15
        case .p1DecoupledRing:
            // Empirically measured 4.18 ms non-ring overhead (25ms ring is subtracted once inside RTContext)
            return homepodBufferMs + 1.5
        case .p2MutedFanOut:
            // Both streams traverse the same aggregate callback, so shared aggregate overhead largely cancels
            return 0.0
        }
    }

    /// Computes base HAL alignment plan (WITHOUT `manualTrimMs` baked into `baseDelayMs` so trim is never double-applied!).
    /// Returns the `AlignmentPlan` (reflecting `manualTrimMs` for display) AND the separate `baseDelayMs` (signed for P2).
    public static func computeAutoAlignment(
        mode: RoutingMode,
        homepod: HALDeviceInfo,
        local: HALDeviceInfo,
        manualTrimMs: Double = 0.0
    ) -> (plan: AlignmentPlan, baseDelayMs: Double) {
        let hpB = OutputLatencyBreakdown(
            deviceName: homepod.name,
            sampleRate: homepod.nominalSampleRate,
            bufferFrames: Int(homepod.bufferFrameSizeOutput ?? 128),
            safetyOffsetFrames: Int(homepod.safetyOffsetOutput ?? 0),
            deviceLatencyFrames: Int(homepod.deviceLatencyOutput ?? 0),
            streamLatencyFrames: Int(homepod.primaryOutputStreamLatency ?? 0)
        )
        let locB = OutputLatencyBreakdown(
            deviceName: local.name,
            sampleRate: local.nominalSampleRate,
            bufferFrames: Int(local.bufferFrameSizeOutput ?? 512),
            safetyOffsetFrames: Int(local.safetyOffsetOutput ?? 0),
            deviceLatencyFrames: Int(local.deviceLatencyOutput ?? 0),
            streamLatencyFrames: Int(local.primaryOutputStreamLatency ?? 0)
        )
        let overhead = recommendedPipelineOverheadMs(
            mode: mode,
            homepodBufferMs: homepod.bufferDurationMs,
            localBufferMs: local.bufferDurationMs
        )
        let basePlan = LatencyEstimator.computeAlignment(
            homepod: hpB,
            local: locB,
            localPipelineOverheadMs: overhead,
            manualTrimMs: 0.0
        )
        let displayPlan = LatencyEstimator.computeAlignment(
            homepod: hpB,
            local: locB,
            localPipelineOverheadMs: overhead,
            manualTrimMs: manualTrimMs
        )
        let baseDelayMs: Double
        if basePlan.canAlignInP1 {
            baseDelayMs = basePlan.localAdditionalDelayMs
        } else if mode == .p2MutedFanOut {
            // Negative signed delay delays HomePod in P2 when local is slower than HomePod!
            baseDelayMs = -basePlan.uncompensatedLocalLagMs
        } else {
            baseDelayMs = 0.0
        }
        return (displayPlan, baseDelayMs)
    }

    /// Computes `(localDelayMs, homepodDelayMs)` from signed effective delay `initialDelayMs + manualTrimMs`.
    internal static func splitSignedDelay(mode: RoutingMode, signedDelayMs: Double) -> (localMs: Double, homepodMs: Double) {
        switch mode {
        case .p1SingleAggregate, .p1DecoupledRing:
            return (max(0.0, signedDelayMs), 0.0)
        case .p2MutedFanOut:
            if signedDelayMs >= 0.0 {
                return (signedDelayMs, 0.0)
            } else {
                return (0.0, -signedDelayMs)
            }
        }
    }

    private func applyDelayTargets(cfg: DualOutputConfig, ctx: RTContext, sampleRate: Double) {
        stateLock.lock()
        let probeOffset = calibrationProbeOffsetMs
        let passthrough = passthroughZeroDelay
        stateLock.unlock()
        if passthrough {
            ctx.delayLineLocal.setTargetDelaySamples(0.0)
            ctx.delayLineHomePod?.setTargetDelaySamples(0.0)
            return
        }
        let signedMs = cfg.initialDelayMs + cfg.manualTrimMs + probeOffset
        let (localMs, hpMs) = Self.splitSignedDelay(mode: cfg.mode, signedDelayMs: signedMs)
        let ringMs = (cfg.mode == .p1DecoupledRing)
            ? ((ctx.driftController?.config.targetFillFrames ?? 0) / max(1.0, sampleRate) * 1000.0)
            : 0.0
        let localDLMs = max(0.0, localMs - ringMs)
        ctx.delayLineLocal.setTargetDelaySamples(localDLMs * sampleRate / 1000.0)
        ctx.delayLineHomePod?.setTargetDelaySamples(hpMs * sampleRate / 1000.0)
    }

    private func cancelReconnectRetry() {
        reconnectRetryWorkItem?.cancel()
        reconnectRetryWorkItem = nil
    }

    private func scheduleReconnectRetryIfNeeded() {
        cancelReconnectRetry()
        stateLock.lock()
        let curState = stateMachine.state
        stateLock.unlock()
        let isRetryableError: Bool
        if case .error = curState {
            isRetryableError = true
        } else {
            isRetryableError = false
        }
        guard (curState == .fallbackLocalOnly || isRetryableError), !stopRequested.load(ordering: .acquiring) else { return }

        reconnectRetryAttempt += 1
        let delaySec = min(10.0, pow(2.0, Double(min(reconnectRetryAttempt, 4))))
        onLog?(String(format: "Scheduling reconnect retry #%d in %.0fs...", reconnectRetryAttempt, delaySec))
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.stopRequested.load(ordering: .acquiring) else { return }
            self.stateLock.lock()
            let st = self.stateMachine.state
            let cfg = self.config
            self.stateLock.unlock()
            if st == .fallbackLocalOnly {
                if let reappeared = HALProber.findFirstLiveOutputDevice(transport: kAudioDeviceTransportTypeAirPlay),
                   let newUID = HALProber.getString(reappeared, selector: kAudioDevicePropertyDeviceUID).0 {
                    let actions = self.mutateStateMachine { $0.handle(.homepodReappeared(newUID: newUID)) }
                    self.executeActions(actions)
                }
            } else if case .error = st, let cfg {
                if HALProber.findLiveOutputDevice(uid: cfg.localUID) != nil {
                    let liveHPUID: String?
                    if HALProber.findLiveOutputDevice(uid: cfg.homepodUID) != nil {
                        liveHPUID = cfg.homepodUID
                    } else if let reappeared = HALProber.findFirstLiveOutputDevice(transport: kAudioDeviceTransportTypeAirPlay),
                              let newUID = HALProber.getString(reappeared, selector: kAudioDevicePropertyDeviceUID).0 {
                        liveHPUID = newUID
                    } else {
                        liveHPUID = nil
                    }
                    var actions = self.mutateStateMachine { $0.handle(.localDeviceReappearedWithHomePodState(homepodUID: liveHPUID)) }
                    if actions.isEmpty, let hpUID = liveHPUID {
                        actions = self.mutateStateMachine { $0.handle(.homepodReappeared(newUID: hpUID)) }
                    }
                    if !actions.isEmpty {
                        self.executeActions(actions)
                    }
                }
            }
        }
        reconnectRetryWorkItem = item
        controlQueue.asyncAfter(deadline: .now() + delaySec, execute: item)
    }

    private func mutateStateMachine(_ body: (inout SyncStateMachine) -> [SyncAction]) -> [SyncAction] {
        stateLock.lock()
        let actions = body(&stateMachine)
        let newState = stateMachine.state
        stateLock.unlock()
        onStateChanged?(newState)
        return actions
    }

    private func emitState(_ event: SyncEvent) {
        let actions = mutateStateMachine { $0.handle(event) }
        for act in actions {
            if case .log(let msg) = act {
                onLog?(msg)
            }
        }
    }

    private func stopInternalOnControlQueue() {
        cancelReconnectRetry()
        reconnectRetryAttempt = 0
        let actions = mutateStateMachine { $0.handle(.userStop) }
        for act in actions {
            switch act {
            case .restoreDefaultOutput(let uid):
                if let devID = HALProber.findLiveOutputDevice(uid: uid) {
                    _ = HALProber.setDefaultOutputDevice(devID)
                }
            case .log(let msg):
                onLog?(msg)
            default:
                break
            }
        }
        teardownResources(fadeOut: true, stopMonitor: true, restoreLocalHardware: true)
        stateLock.lock()
        self.config = nil
        self.calibrationProbeOffsetMs = 0.0
        self.calibratedHALOffsetMs = nil
        stateLock.unlock()
    }

    private func startPipelineInternal(config: DualOutputConfig, isInitialUserStart: Bool) throws {
        if stopRequested.load(ordering: .acquiring) {
            throw DualOutputError.cancelled
        }
        cancelReconnectRetry()
        teardownResources(fadeOut: false, stopMonitor: false, restoreLocalHardware: false)

        stateLock.lock()
        self.config = config
        self.calibrationProbeOffsetMs = 0.0
        self.passthroughZeroDelay = config.zeroDelayLocalPassthrough
        if isInitialUserStart {
            self.calibratedHALOffsetMs = config.initialCalibratedHALOffsetMs
        }
        stateLock.unlock()

        guard let hpID = HALProber.findLiveOutputDevice(uid: config.homepodUID) else {
            throw DualOutputError.deviceNotFound(config.homepodUID)
        }
        guard let locID = HALProber.findLiveOutputDevice(uid: config.localUID) else {
            throw DualOutputError.deviceNotFound(config.localUID)
        }
        self.homepodDeviceID = hpID
        self.localDeviceID = locID

        // Capture true pre-session local hardware volume/mute ONCE per user session so
        // disconnect fallback keeps the user's current listening volume (no loud blast!) while
        // final stop restores the original pre-session local hardware volume cleanly.
        if isInitialUserStart {
            if config.followSystemVolume && config.restoreLocalHardwareOnStop {
                let hw = VolumeFollower.readHardwareState(locID)
                self.preSessionLocalDeviceID = locID
                self.preSessionLocalVolume = hw.volume
                self.preSessionLocalMuted = hw.muted
                self.shouldRestorePreSessionLocalVolume = true
            } else {
                self.preSessionLocalDeviceID = kAudioObjectUnknown
                self.preSessionLocalVolume = nil
                self.preSessionLocalMuted = nil
                self.shouldRestorePreSessionLocalVolume = false
            }
            self.preSessionLocalSampleRate = nil
        }

        let hpSR = HALProber.getFloat64(hpID, selector: kAudioDevicePropertyNominalSampleRate).0 ?? 48_000.0
        let hpLat = HALProber.primaryOutputStreamLatency(hpID) ?? 0
        stateLock.lock()
        self.cachedHomePodSR = hpSR
        self.cachedHomePodStreamLat = hpLat
        stateLock.unlock()

        if isInitialUserStart {
            let defID = HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice)
            let defUID = HALProber.getString(defID, selector: kAudioDevicePropertyDeviceUID).0 ?? config.homepodUID
            emitState(.userStart(homepodUID: config.homepodUID, localUID: config.localUID, initialDefaultUID: defUID))
        }

        // 1. Create HomePod-scoped Process Tap excluding own process:
        //    - Prevents acoustic/digital loopback from our own process.
        //    - Scoping to `config.homepodUID` stream 0 prevents capturing macOS System Alert Sounds routed to
        //      `DefaultSystemOutputDevice` (BuiltInSpeakerDevice), eliminating the +350ms double-echo on alerts!
        let myProc = HALProber.processObjectID(forPID: getpid())
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: myProc.map { [$0] } ?? [])
        tapDesc.name = "AirSync HomePod Audio Tap"
        tapDesc.uuid = UUID()
        tapDesc.isPrivate = true
        tapDesc.deviceUID = config.homepodUID
        tapDesc.stream = 0
        tapDesc.isMixdown = false
        tapDesc.muteBehavior = (config.mode == .p2MutedFanOut) ? .mutedWhenTapped : .unmuted

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        var tapSt = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        if tapSt != noErr || newTapID == kAudioObjectUnknown {
            // Safe fallback to global stereo mixdown tap if device-scoped tap is unsupported on a device
            tapDesc.deviceUID = nil
            tapDesc.stream = nil
            tapDesc.isMixdown = true
            tapSt = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        }
        guard tapSt == noErr, newTapID != kAudioObjectUnknown else {
            throw DualOutputError.tapCreationFailed(tapSt)
        }
        self.tapID = newTapID

        let tapFmt = HALProber.getASBD(newTapID, selector: kAudioTapPropertyFormat)
        var locSR = HALProber.getFloat64(locID, selector: kAudioDevicePropertyNominalSampleRate).0 ?? 48_000.0
        // In decoupled ring mode, consumer runs directly on `locID` while producer runs at `tapFmt.sampleRate`.
        // Align `locID` nominal sample rate to `tapSR` if mismatched (saving original rate to restore on stop).
        if config.mode == .p1DecoupledRing, let tapSR = tapFmt?.sampleRate, tapSR > 0, abs(locSR - tapSR) > 1.0 {
            let srSt = HALProber.setNominalSampleRate(locID, rate: tapSR)
            if srSt == noErr {
                if self.preSessionLocalSampleRate == nil {
                    self.preSessionLocalDeviceID = locID
                    self.preSessionLocalSampleRate = locSR
                }
                Thread.sleep(forTimeInterval: 0.05)
                locSR = HALProber.getFloat64(locID, selector: kAudioDevicePropertyNominalSampleRate).0 ?? tapSR
                onLog?("Aligned local output sample rate \(Int(preSessionLocalSampleRate ?? 0))Hz -> \(Int(locSR))Hz to match tap stream")
            } else {
                onLog?("WARNING: Local sample rate (\(Int(locSR))Hz) differs from tap (\(Int(tapSR))Hz) and could not be aligned (\(HALProber.statusString(srSt)))")
            }
        }

        // 2. Build private aggregate device per routing mode
        var aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "AirSync Private Aggregate",
            kAudioAggregateDeviceUIDKey as String: "com.airsync.agg.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
        ]

        let tapDriftComp = (config.mode != .p1DecoupledRing)
        aggDesc[kAudioAggregateDeviceTapListKey as String] = [[
            kAudioSubTapUIDKey as String: tapDesc.uuid.uuidString,
            kAudioSubTapDriftCompensationKey as String: tapDriftComp,
        ]]

        switch config.mode {
        case .p1SingleAggregate:
            aggDesc[kAudioAggregateDeviceMainSubDeviceKey as String] = config.localUID
            aggDesc[kAudioAggregateDeviceSubDeviceListKey as String] = [
                [kAudioSubDeviceUIDKey as String: config.localUID]
            ]
        case .p1DecoupledRing:
            // Tap-only aggregate (no sub-device); consumer runs independent HAL IOProc on localUID
            break
        case .p2MutedFanOut:
            aggDesc[kAudioAggregateDeviceMainSubDeviceKey as String] = config.localUID
            aggDesc[kAudioAggregateDeviceSubDeviceListKey as String] = [
                [kAudioSubDeviceUIDKey as String: config.localUID, kAudioSubDeviceDriftCompensationKey as String: 0],
                [kAudioSubDeviceUIDKey as String: config.homepodUID, kAudioSubDeviceDriftCompensationKey as String: 1],
            ]
        }

        var newAggID = AudioObjectID(kAudioObjectUnknown)
        let aggSt = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &newAggID)
        guard aggSt == noErr, newAggID != kAudioObjectUnknown else {
            throw DualOutputError.aggregateCreationFailed(aggSt)
        }
        self.tapAggregateID = newAggID

        // Use the actual running IOProc clock sample rate (aggregate SR for single-aggregate/P2; tap/local SR for ring).
        let aggSR = HALProber.getFloat64(newAggID, selector: kAudioDevicePropertyNominalSampleRate).0
        let activeSR: Double
        switch config.mode {
        case .p1SingleAggregate, .p2MutedFanOut:
            activeSR = (aggSR != nil && aggSR! > 0) ? aggSR! : (locSR > 0 ? locSR : (tapFmt?.sampleRate ?? 48_000.0))
        case .p1DecoupledRing:
            activeSR = (tapFmt?.sampleRate ?? 0) > 0 ? tapFmt!.sampleRate : locSR
        }
        stateLock.lock()
        self.sampleRate = activeSR
        stateLock.unlock()

        // Compute dynamic P2 buffer spans (works for interleaved [2,2] AND non-interleaved [1,1,2] interfaces!)
        var p2LocalStart = 0
        var p2LocalCount = 1
        var p2HPStart = 1
        var p2HPCount = 1
        if config.mode == .p2MutedFanOut {
            let locBufCount = max(1, HALProber.channelCounts(locID, scope: kAudioDevicePropertyScopeOutput).buffers.count)
            let hpBufCount = max(1, HALProber.channelCounts(hpID, scope: kAudioDevicePropertyScopeOutput).buffers.count)
            let outBufCount = HALProber.channelCounts(newAggID, scope: kAudioDevicePropertyScopeOutput).buffers.count
            let expected = locBufCount + hpBufCount
            guard outBufCount >= expected else {
                throw DualOutputError.invalidAggregateLayout(expectedBuffers: expected, actualBuffers: outBufCount)
            }
            p2LocalStart = 0
            p2LocalCount = locBufCount
            p2HPStart = locBufCount
            p2HPCount = hpBufCount
        }

        // 3. Allocate RTContext (pre-allocated delay lines, ring buffer, gain smoothers, separate per-thread scratch)
        let signedDelayMs = config.initialDelayMs + config.manualTrimMs
        let (localDelayMs, hpDelayMs) = Self.splitSignedDelay(mode: config.mode, signedDelayMs: signedDelayMs)
        let initialLocalFrames: Double
        let initialHomePodFrames: Double
        if config.zeroDelayLocalPassthrough {
            // Bypass FractionalDelayLine completely on startup when launching straight into Mac-only passthrough
            initialLocalFrames = (config.mode == .p1DecoupledRing)
                ? Double(max(512, Int((activeSR * 0.025).rounded())))
                : 0.0
            initialHomePodFrames = 0.0
        } else {
            initialLocalFrames = localDelayMs * activeSR / 1000.0
            initialHomePodFrames = hpDelayMs * activeSR / 1000.0
        }
        let ctx = RTContext(
            sampleRate: activeSR,
            initialLocalDelayFrames: initialLocalFrames,
            initialHomePodDelayFrames: initialHomePodFrames,
            localGain: config.localGain,
            localMuted: config.zeroDelayLocalPassthrough ? false : config.localMuted,
            useDecoupledRing: config.mode == .p1DecoupledRing,
            useP2: config.mode == .p2MutedFanOut,
            p2LocalBufferStart: p2LocalStart,
            p2LocalBufferCount: p2LocalCount,
            p2HomePodBufferStart: p2HPStart,
            p2HomePodBufferCount: p2HPCount
        )
        stateLock.lock()
        self.rtContext = ctx
        stateLock.unlock()

        // 4. Start VolumeFollower (tracks HomePod & Mac volumes; proven pre-volume/pre-mute tap -> zero vol²
        //    and supports both synchronized master/keyboard volume AND independent HomePod / Mac volume & mute!)
        let vf = VolumeFollower(
            primaryDeviceID: hpID,
            localDeviceID: locID,
            mirrorHardwareVolumeToLocal: config.followSystemVolume,
            initialBalanceOffset: config.initialLocalVolumeOffset,
            initialPrimarySilencedForLocalOnly: config.zeroDelayLocalPassthrough
        )
        vf.onDetailedVolumeChanged = { [weak self] snap in
            guard let self else { return }
            self.stateLock.lock()
            self.config?.initialLocalVolumeOffset = snap.balanceOffset
            let userMuted = self.config?.localMuted ?? false
            let follow = self.config?.followSystemVolume ?? true
            let liveCtx = self.rtContext
            self.stateLock.unlock()
            if snap.primarySilencedForLocalOnly {
                liveCtx?.localGainSmoother.setMuted(userMuted || snap.localMuted)
                liveCtx?.homepodGainSmoother?.setMuted(true)
            } else {
                liveCtx?.localGainSmoother.setMuted(userMuted || snap.localMuted || (follow && snap.shouldMirrorMuteToLocal))
                liveCtx?.homepodGainSmoother?.setMuted(snap.primaryMuted)
            }
            self.onVolumeChanged?(snap)
        }
        stateLock.lock()
        self.volumeFollower = vf
        stateLock.unlock()
        vf.start()

        // 5. Create & Start IOProcs (NOTE: macOS 27.2 may block here awaiting TCC System Audio Recording approval!)
        emitState(.ioProcCreating)
        let clientPtr = Unmanaged.passUnretained(ctx).toOpaque()

        switch config.mode {
        case .p1SingleAggregate:
            var procID: AudioDeviceIOProcID?
            let cSt = AudioDeviceCreateIOProcID(newAggID, p1SingleAggregateIOProc, clientPtr, &procID)
            guard cSt == noErr, let validProc = procID else {
                throw DualOutputError.ioProcCreationFailed(cSt)
            }
            self.tapIOProcID = validProc
            if stopRequested.load(ordering: .acquiring) { throw DualOutputError.cancelled }
            let sSt = AudioDeviceStart(newAggID, validProc)
            guard sSt == noErr else { throw DualOutputError.deviceStartFailed(sSt) }

        case .p1DecoupledRing:
            var prodProc: AudioDeviceIOProcID?
            let c1 = AudioDeviceCreateIOProcID(newAggID, p1RingProducerIOProc, clientPtr, &prodProc)
            guard c1 == noErr, let validProd = prodProc else {
                throw DualOutputError.ioProcCreationFailed(c1)
            }
            self.tapIOProcID = validProd
            if stopRequested.load(ordering: .acquiring) { throw DualOutputError.cancelled }

            var consProc: AudioDeviceIOProcID?
            let c2 = AudioDeviceCreateIOProcID(locID, p1RingConsumerIOProc, clientPtr, &consProc)
            guard c2 == noErr, let validCons = consProc else {
                throw DualOutputError.ioProcCreationFailed(c2)
            }
            self.localIOProcID = validCons
            if stopRequested.load(ordering: .acquiring) { throw DualOutputError.cancelled }

            let s1 = AudioDeviceStart(newAggID, validProd)
            guard s1 == noErr else { throw DualOutputError.deviceStartFailed(s1) }
            let s2 = AudioDeviceStart(locID, validCons)
            guard s2 == noErr else { throw DualOutputError.deviceStartFailed(s2) }

        case .p2MutedFanOut:
            var procID: AudioDeviceIOProcID?
            let cSt = AudioDeviceCreateIOProcID(newAggID, p2MutedFanOutIOProc, clientPtr, &procID)
            guard cSt == noErr, let validProc = procID else {
                throw DualOutputError.ioProcCreationFailed(cSt)
            }
            self.tapIOProcID = validProc
            if stopRequested.load(ordering: .acquiring) { throw DualOutputError.cancelled }
            let sSt = AudioDeviceStart(newAggID, validProc)
            guard sSt == noErr else { throw DualOutputError.deviceStartFailed(sSt) }
        }

        // 6. Start / refresh HAL Monitor so reconnected HomePod's new AudioDeviceID is always watched!
        let mon = halMonitor ?? HALMonitor { [weak self] event in
            self?.handleHALEvent(event)
        }
        mon.start(watchDeviceIDs: [hpID, locID])
        self.halMonitor = mon
        self.reconnectRetryAttempt = 0

        onBaseDelayChanged?(config.initialDelayMs, "Dual-output pipeline started")
        let startedActions = mutateStateMachine { $0.handle(.pipelineStarted) }
        executeActions(startedActions)
    }

    private func reconcileAdaptiveHomePodStreamLatencyIfActive() {
        stateLock.lock()
        let curState = stateMachine.state
        let cfg = config
        let curSR = sampleRate
        let prevLat = cachedHomePodStreamLat
        let liveCtx = rtContext
        stateLock.unlock()

        guard let cfg, let hpID = HALProber.findLiveOutputDevice(uid: cfg.homepodUID) else { return }
        let hpSR = HALProber.getFloat64(hpID, selector: kAudioDevicePropertyNominalSampleRate).0 ?? 0
        let hpLat = HALProber.primaryOutputStreamLatency(hpID) ?? 0

        stateLock.lock()
        self.cachedHomePodSR = hpSR
        // Only overwrite cachedHomePodStreamLat when .active (or uninitialized) so a latency shift
        // occurring during .calibrating is never swallowed if calibration is cancelled/fails!
        if curState == .active || prevLat == 0 {
            self.cachedHomePodStreamLat = hpLat
        }
        let updatedCfg = self.config
        stateLock.unlock()

        // macOS 27.2 AirPlay adaptively adjusts kAudioStreamPropertyLatency (e.g. 15600f <-> 17760f = ±45ms).
        // Automatically shift base delay by exact delta (click-free crossfade) while keeping user's manualTrimMs!
        let denomSR = hpSR > 0 ? hpSR : curSR
        if curState == .active, prevLat > 0, hpLat > 0, hpLat != prevLat, denomSR > 0, curSR > 0,
           let liveCtx, var nextCfg = updatedCfg {
            let deltaFrames = Int64(hpLat) - Int64(prevLat)
            let deltaMs = Double(deltaFrames) / denomSR * 1000.0
            let rawNext = nextCfg.initialDelayMs + deltaMs
            if nextCfg.mode == .p2MutedFanOut {
                nextCfg.initialDelayMs = max(-3000.0, min(3000.0, rawNext))
            } else {
                nextCfg.initialDelayMs = max(min(0.0, -nextCfg.manualTrimMs), min(3000.0, rawNext))
            }
            stateLock.lock()
            self.config?.initialDelayMs = nextCfg.initialDelayMs
            stateLock.unlock()
            applyDelayTargets(cfg: nextCfg, ctx: liveCtx, sampleRate: curSR)
            let reason = String(
                format: "HomePod streamLatency adapted %uf -> %uf (%+.2f ms)",
                prevLat, hpLat, deltaMs
            )
            onBaseDelayChanged?(nextCfg.initialDelayMs, reason)
            onLog?(String(
                format: "%@; smoothly updated local delay to %.2f ms",
                reason, nextCfg.initialDelayMs + nextCfg.manualTrimMs
            ))
        }
    }

    private func handleHALEvent(_ event: HALEvent) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let curState = self.stateMachine.state
            let cfg = self.config
            let curSR = self.sampleRate
            let prevHPSR = self.cachedHomePodSR
            self.stateLock.unlock()

            guard curState != .idle, let cfg else { return }
            self.onLog?("HAL event: \(event.source) \(event.selector) -> \(event.detail)")

            // Refresh cached HomePod HAL metadata when live and track adaptive AirPlay streamLatency changes!
            self.reconcileAdaptiveHomePodStreamLatencyIfActive()

            // 1. Check HomePod reappearance FIRST when in local fallback (requires isAlive && outputChannels > 0)
            if curState == .fallbackLocalOnly {
                if let reappeared = HALProber.findFirstLiveOutputDevice(transport: kAudioDeviceTransportTypeAirPlay),
                   let newUID = HALProber.getString(reappeared, selector: kAudioDevicePropertyDeviceUID).0 {
                    self.cancelReconnectRetry()
                    let actions = self.mutateStateMachine { $0.handle(.homepodReappeared(newUID: newUID)) }
                    self.executeActions(actions)
                }
                return
            }

            // 2. Check recovery from error state (local device restored with same/new/absent HomePod, or live HomePod appeared)
            if case .error = curState {
                if HALProber.findLiveOutputDevice(uid: cfg.localUID) != nil {
                    let liveHPUID: String?
                    if HALProber.findLiveOutputDevice(uid: cfg.homepodUID) != nil {
                        liveHPUID = cfg.homepodUID
                    } else if let reappeared = HALProber.findFirstLiveOutputDevice(transport: kAudioDeviceTransportTypeAirPlay),
                              let newUID = HALProber.getString(reappeared, selector: kAudioDevicePropertyDeviceUID).0 {
                        liveHPUID = newUID
                    } else {
                        liveHPUID = nil
                    }
                    var actions = self.mutateStateMachine { $0.handle(.localDeviceReappearedWithHomePodState(homepodUID: liveHPUID)) }
                    if actions.isEmpty, let hpUID = liveHPUID {
                        actions = self.mutateStateMachine { $0.handle(.homepodReappeared(newUID: hpUID)) }
                    }
                    if !actions.isEmpty {
                        self.executeActions(actions)
                    }
                }
                return
            }

            // 3. Detect HomePod disappearance (missing, !isAlive, or outputChannels == 0)
            if HALProber.findLiveOutputDevice(uid: cfg.homepodUID) == nil {
                self.calibrationCancelled.store(true, ordering: .releasing)
                self.cancelReconnectRetry()
                let actions = self.mutateStateMachine { $0.handle(.homepodDisconnected) }
                self.executeActions(actions)
                return
            }

            // 4. Detect Local device disappearance (missing, !isAlive, or outputChannels == 0)
            if HALProber.findLiveOutputDevice(uid: cfg.localUID) == nil {
                self.calibrationCancelled.store(true, ordering: .releasing)
                let actions = self.mutateStateMachine { $0.handle(.localDeviceDisconnected) }
                self.executeActions(actions)
                return
            }

            // 5. Detect sample-rate change on EITHER HomePod OR Local output while active
            if event.selector.contains("nsrt") {
                if let hpID = HALProber.findLiveOutputDevice(uid: cfg.homepodUID),
                   let currentHPSR = HALProber.getFloat64(hpID, selector: kAudioDevicePropertyNominalSampleRate).0,
                   prevHPSR > 0, abs(currentHPSR - prevHPSR) > 1.0 {
                    let actions = self.mutateStateMachine { $0.handle(.sampleRateChanged(newRate: currentHPSR)) }
                    self.executeActions(actions)
                    return
                }
                if let locID = HALProber.findLiveOutputDevice(uid: cfg.localUID),
                   let currentLocSR = HALProber.getFloat64(locID, selector: kAudioDevicePropertyNominalSampleRate).0,
                   curSR > 0, abs(currentLocSR - curSR) > 1.0 {
                    let actions = self.mutateStateMachine { $0.handle(.sampleRateChanged(newRate: currentLocSR)) }
                    self.executeActions(actions)
                    return
                }
            }
        }
    }

    private func executeActions(_ actions: [SyncAction]) {
        for act in actions {
            switch act {
            case .stopDualPipeline(let fade):
                // Keep HALMonitor alive during fallback/disconnect/sleep so we catch reconnect,
                // and preserve current listening volume (do NOT blast pre-session volume onto local fallback!).
                teardownResources(fadeOut: fade, stopMonitor: false, restoreLocalHardware: false)
            case .switchDefaultOutputToLocalFallback(let locUID):
                if let locID = HALProber.findLiveOutputDevice(uid: locUID) {
                    _ = HALProber.setDefaultOutputDevice(locID)
                    onLog?("Switched Default Output to Mac local fallback (\(locUID))")
                }
            case .restoreDefaultOutput(let uid):
                if let devID = HALProber.findLiveOutputDevice(uid: uid) {
                    _ = HALProber.setDefaultOutputDevice(devID)
                }
            case .startDualPipeline(let hpUID, let locUID):
                stateLock.lock()
                self.config?.homepodUID = hpUID
                self.config?.localUID = locUID
                let nextCfg = self.config
                stateLock.unlock()
                if let cfg = nextCfg {
                    do {
                        try startPipelineInternal(config: cfg, isInitialUserStart: false)
                    } catch {
                        onLog?("Reconnect pipeline start failed: \(error); cleaning up and returning to safe state")
                        teardownResources(fadeOut: false, stopMonitor: false, restoreLocalHardware: false)
                        let failActions = mutateStateMachine { $0.handle(.pipelineFailed("\(error)")) }
                        for fa in failActions {
                            switch fa {
                            case .switchDefaultOutputToLocalFallback(let fbLocUID):
                                if let locID = HALProber.findLiveOutputDevice(uid: fbLocUID) {
                                    _ = HALProber.setDefaultOutputDevice(locID)
                                    onLog?("Switched Default Output to Mac local fallback (\(fbLocUID))")
                                }
                            case .log(let msg):
                                onLog?(msg)
                            default:
                                break
                            }
                        }
                        scheduleReconnectRetryIfNeeded()
                    }
                }
            case .warmRestartPipeline(let reason):
                onLog?("Warm-restarting pipeline (\(reason))...")
                stateLock.lock()
                let curCfg = self.config
                stateLock.unlock()
                if let cfg = curCfg {
                    teardownResources(fadeOut: true, stopMonitor: false, restoreLocalHardware: false)
                    do {
                        try startPipelineInternal(config: cfg, isInitialUserStart: false)
                    } catch {
                        onLog?("Warm-restart failed: \(error)")
                        teardownResources(fadeOut: false, stopMonitor: false, restoreLocalHardware: false)
                        if HALProber.findLiveOutputDevice(uid: cfg.homepodUID) == nil {
                            let discActions = mutateStateMachine { $0.handle(.homepodDisconnected) }
                            executeActions(discActions)
                        } else {
                            emitState(.pipelineFailed("\(error)"))
                        }
                    }
                }
            case .runAcousticCalibration:
                // Re-probe HAL non-overlapping alignment automatically on reconnect (adapts if HomePod latency changed),
                // preserving BOTH user's manualTrimMs AND any previously measured acoustic calibration residual!
                // Never opens the microphone automatically.
                stateLock.lock()
                let curCfg = self.config
                let calOffset = self.calibratedHALOffsetMs
                stateLock.unlock()
                if let cfg = curCfg {
                    var recomputedBase = cfg.initialDelayMs
                    let snap = HALProber.snapshot(outputsOnly: true)
                    if let hpInfo = snap.devices.first(where: { $0.uid == cfg.homepodUID }),
                       let locInfo = snap.devices.first(where: { $0.uid == cfg.localUID }) {
                        let (_, halBaseMs) = Self.computeAutoAlignment(mode: cfg.mode, homepod: hpInfo, local: locInfo, manualTrimMs: cfg.manualTrimMs)
                        let rawBase = halBaseMs + (calOffset ?? 0.0)
                        if cfg.mode == .p2MutedFanOut {
                            recomputedBase = max(-3000.0, min(3000.0, rawBase))
                        } else {
                            recomputedBase = max(min(0.0, -cfg.manualTrimMs), min(3000.0, rawBase))
                        }
                    }
                    let offsetNote = calOffset.map { String(format: ", preserved acoustic offset=%+.2f ms", $0) } ?? ""
                    onLog?("Post-reconnect HAL alignment refreshed (base=\(String(format: "%.2f", recomputedBase)) ms, trim=\(String(format: "%+.2f", cfg.manualTrimMs)) ms\(offsetNote))")
                    let calActions = mutateStateMachine { $0.handle(.calibrationFinished(offsetMs: recomputedBase)) }
                    executeActions(calActions)
                }
            case .applyCalibratedDelayMs(let offsetMs):
                stateLock.lock()
                self.config?.initialDelayMs = offsetMs
                let cfg = self.config
                let ctx = self.rtContext
                let sr = self.sampleRate
                stateLock.unlock()
                if let cfg, let ctx {
                    applyDelayTargets(cfg: cfg, ctx: ctx, sampleRate: sr)
                }
                onBaseDelayChanged?(offsetMs, String(format: "Applied calibrated base delay %.2f ms", offsetMs))
            case .notifyTCCRequired:
                onLog?("System Audio Recording permission required (open Privacy & Security > System Audio Recording)")
            case .log(let msg):
                onLog?(msg)
            }
        }
    }

    private func teardownResources(fadeOut: Bool, stopMonitor: Bool = false, restoreLocalHardware: Bool = false) {
        stateLock.lock()
        let liveCtx = rtContext
        stateLock.unlock()

        if fadeOut, let ctx = liveCtx {
            ctx.localGainSmoother.setMuted(true)
            ctx.homepodGainSmoother?.setMuted(true)
            // Wait 30 ms for smooth click-free fade-out ramp before halting IOProcs
            Thread.sleep(forTimeInterval: 0.03)
        }

        if stopMonitor {
            halMonitor?.stop()
            halMonitor = nil
        }

        if let proc = localIOProcID, localDeviceID != kAudioObjectUnknown {
            AudioDeviceStop(localDeviceID, proc)
            AudioDeviceDestroyIOProcID(localDeviceID, proc)
            localIOProcID = nil
        }
        if let proc = tapIOProcID, tapAggregateID != kAudioObjectUnknown {
            AudioDeviceStop(tapAggregateID, proc)
            AudioDeviceDestroyIOProcID(tapAggregateID, proc)
            tapIOProcID = nil
        }
        if tapAggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(tapAggregateID)
            tapAggregateID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }

        stateLock.lock()
        let vf = volumeFollower
        volumeFollower = nil
        rtContext = nil
        passthroughZeroDelay = false
        stateLock.unlock()

        vf?.restorePrimaryMuteIfSilencedForLocalOnly()
        vf?.stop(restoreLocalHardware: false)

        if restoreLocalHardware {
            if shouldRestorePreSessionLocalVolume, preSessionLocalDeviceID != kAudioObjectUnknown {
                VolumeFollower.restoreHardwareState(
                    preSessionLocalDeviceID,
                    volume: preSessionLocalVolume,
                    muted: preSessionLocalMuted
                )
            }
            if let origSR = preSessionLocalSampleRate, preSessionLocalDeviceID != kAudioObjectUnknown {
                _ = HALProber.setNominalSampleRate(preSessionLocalDeviceID, rate: origSR)
            }
            shouldRestorePreSessionLocalVolume = false
            preSessionLocalDeviceID = kAudioObjectUnknown
            preSessionLocalVolume = nil
            preSessionLocalMuted = nil
            preSessionLocalSampleRate = nil
        }
    }
}
