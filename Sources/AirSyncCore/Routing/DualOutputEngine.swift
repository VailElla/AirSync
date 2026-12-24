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

/// Listening modes that keep HomePod selected as the system output.
public enum OutputListeningMode: String, Codable, CaseIterable, Sendable {
    /// The local bridge plays without the additional alignment delay. HomePod stays muted.
    case macOnlyPassthrough
    /// Acoustically time-aligned Mac + HomePod simultaneous dual-speaker playback.
    case dualSync
    /// Apple native HomePod output with the local bridge stopped.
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
    /// Applied only with a matching initialCalibrationContext; reconnect, sleep and format changes invalidate it.
    public var initialCalibratedHALOffsetMs: Double?
    public var initialCalibrationContext: CalibrationProfileContext?
    public var localGain: Float
    /// Explicit DSP mute, independent of system hardware mute changes.
    public var localMuted: Bool
    public var followSystemVolume: Bool
    /// Signed relative balance offset (`local - homepod`) preserved across reconnects and synced volume steps.
    public var initialLocalVolumeOffset: Float
    /// When true (default for headless CLI), stopping restores pre-session Mac hardware volume.
    /// GUI apps with explicit system volume controls pass false so user-adjusted listening levels persist.
    public var restoreLocalHardwareOnStop: Bool
    /// Bypass the alignment delay and mute HomePod. Missing values in older configurations mean false.
    public var zeroDelayLocalPassthrough: Bool?
    public var silenceTCCThresholdCallbacks: Int

    public init(
        mode: RoutingMode = .p1SingleAggregate,
        homepodUID: String,
        localUID: String,
        initialDelayMs: Double = 290.0,
        manualTrimMs: Double = 0.0,
        initialCalibratedHALOffsetMs: Double? = nil,
        initialCalibrationContext: CalibrationProfileContext? = nil,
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
        self.initialCalibrationContext = initialCalibrationContext
        self.localGain = localGain
        self.localMuted = localMuted
        self.followSystemVolume = followSystemVolume
        self.initialLocalVolumeOffset = initialLocalVolumeOffset
        self.restoreLocalHardwareOnStop = restoreLocalHardwareOnStop
        self.zeroDelayLocalPassthrough = zeroDelayLocalPassthrough ? true : nil
        self.silenceTCCThresholdCallbacks = silenceTCCThresholdCallbacks
    }
}

public struct DualOutputTelemetry: Codable, Sendable {
    public let state: String
    public let mode: RoutingMode
    public let homepodUID: String
    public let localUID: String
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
    public let zeroDelayLocalPassthrough: Bool?
}

struct CalibrationReadiness {
    static let ringToleranceMs = 0.75
    static let minimumSpeakerVolume: Float = 0.10

    static func checkOutputLevels(_ volume: VolumeSnapshot?, localMuted: Bool, localGain: Float) throws {
        if localMuted || localGain < 0.05 || volume?.primaryMuted == true || volume?.localMuted == true {
            throw AcousticCalibrationError.localMutedOrZeroGain
        }
        guard let volume else { return }
        var quiet = [String]()
        if volume.primaryAvailable && volume.primaryVolume < minimumSpeakerVolume { quiet.append("HomePod") }
        if volume.localAvailable && volume.localVolume < minimumSpeakerVolume { quiet.append("Mac") }
        if !quiet.isEmpty { throw AcousticCalibrationError.outputVolumeTooLow(quiet.joined(separator: " / ")) }
    }

    struct Sample {
        let produced, outputs, underruns, overruns: UInt64
        let ringFillMs: Double

        init(_ ctx: RTContext) {
            produced = ctx.ring?.totalFramesWritten ?? ctx.tapCallbacks.load(ordering: .relaxed)
            outputs = ctx.outputCallbacks.load(ordering: .relaxed)
            underruns = ctx.reader?.underrunCount ?? 0
            overruns = ctx.reader?.overrunCount ?? 0
            ringFillMs = Double(bitPattern: ctx.lastFillFramesBits.load(ordering: .relaxed)) / ctx.sampleRate * 1000
        }
    }
    private var previous: Sample?
    private var observedAt: TimeInterval = 0
    private var stableSince: TimeInterval?

    mutating func observe(_ sample: Sample, at now: TimeInterval, ringTargetMs: Double, maxCallbackGap: TimeInterval) -> Bool {
        guard let previous, now - observedAt <= maxCallbackGap,
              previous.underruns == sample.underruns, previous.overruns == sample.overruns,
              ringTargetMs == 0 || abs(sample.ringFillMs - ringTargetMs) < Self.ringToleranceMs else {
            self.previous = sample
            observedAt = now
            stableSince = nil
            return false
        }
        guard sample.produced > previous.produced, sample.outputs > previous.outputs else { return false }
        self.previous = sample
        observedAt = now
        if let stableSince { return now - stableSince >= 0.25 }
        stableSince = now
        return false
    }
}

public enum DualOutputError: Error, CustomStringConvertible, Sendable {
    case deviceNotFound(String)
    case tapCreationFailed(OSStatus)
    case aggregateCreationFailed(OSStatus)
    case ioProcCreationFailed(OSStatus)
    case deviceStartFailed(OSStatus)
    case invalidAggregateLayout(expectedBuffers: Int, actualBuffers: Int)
    case cancelled
    case routeChanged
    case monitoringFailed
    case cleanupFailed
    case homePodMuteUnavailable
    case listeningModeUnavailable
    case unsupportedFormat(String)
    case invalidConfiguration(String)

    public var description: String {
        switch self {
        case .deviceNotFound(let uid): return "Audio device not found: \(uid)"
        case .tapCreationFailed(let st): return "AudioHardwareCreateProcessTap failed: \(HALProber.statusString(st))"
        case .aggregateCreationFailed(let st): return "AudioHardwareCreateAggregateDevice failed: \(HALProber.statusString(st))"
        case .ioProcCreationFailed(let st): return "AudioDeviceCreateIOProcID failed: \(HALProber.statusString(st))"
        case .deviceStartFailed(let st): return "AudioDeviceStart failed: \(HALProber.statusString(st))"
        case .invalidAggregateLayout(let e, let a): return "Aggregate buffer layout mismatch (expected \(e), got \(a))"
        case .cancelled: return "Startup cancelled by stop request"
        case .routeChanged: return "The selected HomePod is no longer the confirmed system output"
        case .cleanupFailed: return "The previous audio session could not be cleaned up. Check HomePod mute and restart AirSync."
        case .monitoringFailed: return "Failed to register required audio route listeners"
        case .homePodMuteUnavailable: return "Could not confirm the HomePod mute change"
        case .listeningModeUnavailable: return "Listening modes can only change during playback outside calibration"
        case .unsupportedFormat(let detail): return "Unsupported audio format: \(detail)"
        case .invalidConfiguration(let detail): return "Invalid dual-output configuration: \(detail)"
        }
    }
}

enum RTCallbackFault: UInt8, Sendable {
    case inputBlockChanged = 1
    case outputBlockChanged = 2

    var description: String {
        switch self {
        case .inputBlockChanged: return "Audio input callback exceeded its validated frame count or mono/stereo layout"
        case .outputBlockChanged: return "Audio output callback exceeded its validated frame count or mono/stereo layout"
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
    let producerFrameLimit: Int
    let consumerFrameLimit: Int
    let callbackFault = Atomic<UInt8>(0)
    let callbackFaultReported = Atomic<Bool>(false)

    let active = Atomic<Bool>(true)
    let tapCallbacks = Atomic<UInt64>(0)
    let outputCallbacks = Atomic<UInt64>(0)
    let nonSilentCallbacks = Atomic<UInt64>(0)
    let calibrationActiveFrames = Atomic<UInt64>(0)
    let consecutiveSilent = Atomic<UInt64>(0)
    let peakBits = Atomic<UInt32>(Float(0).bitPattern)
    let lastConsumerHostTime = Atomic<UInt64>(0)
    let lastRatePPMBits = Atomic<UInt64>(Double(0).bitPattern)
    let lastFillFramesBits = Atomic<UInt64>(Double(0).bitPattern)
    let prepareRingForCalibration = Atomic<Bool>(false)
    var waitingForRingRefill = false // Consumer IOProc only.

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
        p2HomePodBufferCount: Int = 1,
        producerFrameLimit: Int = 8192,
        consumerFrameLimit: Int = 8192
    ) {
        self.sampleRate = sampleRate
        self.producerFrameLimit = max(1, min(8192, producerFrameLimit))
        self.consumerFrameLimit = max(1, min(8192, consumerFrameLimit))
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

    /// Error-only atomics: never allocate, log or schedule control work from a HAL callback.
    @inline(__always)
    func stopForCallbackFault(_ fault: RTCallbackFault) {
        _ = callbackFault.compareExchange(expected: 0, desired: fault.rawValue, ordering: .relaxed)
        active.store(false, ordering: .releasing)
    }

    @inline(__always)
    func ticksToSeconds(_ dt: UInt64) -> Double {
        Double(dt) * Double(tb.numer) / Double(tb.denom) / 1e9
    }

    @inline(__always)
    func recordTapPeak(_ peak: Float, frames: Int) {
        tapCallbacks.wrappingAdd(1, ordering: .relaxed)
        // Exclude dither and near-silence from the calibration playback check.
        if peak > 0.001 { calibrationActiveFrames.wrappingAdd(UInt64(frames), ordering: .relaxed) }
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

/// Validates the byte stride and the only layouts this stereo DSP can represent.
/// This reuses the frame-count calculation needed by each callback and never allocates.
@inline(__always)
private func stereoFrameCount(_ buffers: UnsafeMutableAudioBufferListPointer,
                              start: Int = 0, count: Int? = nil, limit: Int) -> Int? {
    let count = count ?? buffers.count
    guard start >= 0, count >= 1, count <= 2, start + count <= buffers.count else { return nil }
    let first = buffers[start]
    let channels = Int(first.mNumberChannels)
    guard channels == 1 || (count == 1 && channels == 2) else { return nil }
    let stride = MemoryLayout<Float>.size * channels
    guard Int(first.mDataByteSize) % stride == 0 else { return nil }
    let frames = Int(first.mDataByteSize) / stride
    guard frames <= limit else { return nil }
    if count == 2 {
        let second = buffers[start + 1]
        guard second.mNumberChannels == 1, second.mDataByteSize == first.mDataByteSize else { return nil }
    }
    return frames
}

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
    let ch0 = Int(inABL[0].mNumberChannels)
    guard var frames = stereoFrameCount(inABL, limit: maxFrames) else { return (-1, 0) }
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
    guard ctx.active.load(ordering: .acquiring) else { return noErr }
    ctx.outputCallbacks.wrappingAdd(1, ordering: .relaxed)

    let (frames, peak) = extractTapToScratch(inInputData, scratch: ctx.producerScratch, maxFrames: ctx.producerFrameLimit)
    guard frames >= 0 else { ctx.stopForCallbackFault(.inputBlockChanged); return noErr }
    ctx.recordTapPeak(peak, frames: frames)
    guard frames > 0, !outABL.isEmpty else { return noErr }
    guard let outputFrames = stereoFrameCount(outABL, limit: ctx.consumerFrameLimit), outputFrames == frames else {
        ctx.stopForCallbackFault(.outputBlockChanged)
        return noErr
    }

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
    guard ctx.active.load(ordering: .acquiring) else { return noErr }
    let (frames, peak) = extractTapToScratch(inInputData, scratch: ctx.producerScratch, maxFrames: ctx.producerFrameLimit)
    guard frames >= 0 else { ctx.stopForCallbackFault(.inputBlockChanged); return noErr }
    ctx.recordTapPeak(peak, frames: frames)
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
    guard ctx.active.load(ordering: .acquiring) else { return noErr }
    ctx.outputCallbacks.wrappingAdd(1, ordering: .relaxed)
    guard let reader = ctx.reader, let controller = ctx.driftController, !outABL.isEmpty else { return noErr }

    guard let frames = stereoFrameCount(outABL, limit: ctx.consumerFrameLimit) else {
        ctx.stopForCallbackFault(.outputBlockChanged)
        return noErr
    }
    guard frames > 0 else { return noErr }

    let targetF = Int(controller.config.targetFillFrames.rounded())
    // Startup gate: on macOS 27.2 a tap-only aggregate can take ~150-200ms after AudioDeviceStart to deliver
    // its first callback while BuiltInSpeakerDevice starts within ~10ms. Outputting silence until the producer
    // is actively delivering frames eliminates startup underruns and PI wind-up completely.
    if ctx.lastConsumerHostTime.load(ordering: .relaxed) == 0 {
        let tapCount = ctx.tapCallbacks.load(ordering: .acquiring)
        let written = ctx.ring?.totalFramesWritten ?? 0
        if written <= UInt64(targetF) || (tapCount < 2 && written <= UInt64(targetF + frames)) {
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

    var fill = reader.continuousFillFrames(atHostTimeSeconds: nowSec, nominalSampleRate: ctx.sampleRate)
    if ctx.prepareRingForCalibration.load(ordering: .acquiring) {
        ctx.prepareRingForCalibration.store(false, ordering: .relaxed)
        if abs(fill - Double(targetF)) >= ctx.sampleRate * CalibrationReadiness.ringToleranceMs / 1000 {
            ctx.waitingForRingRefill = true
        }
    }
    if ctx.waitingForRingRefill && reader.resumeAtTarget(targetF, now: nowSec, sampleRate: ctx.sampleRate, blockFrames: frames) {
        controller.reset()
        ctx.waitingForRingRefill = false
        fill = reader.continuousFillFrames(atHostTimeSeconds: nowSec, nominalSampleRate: ctx.sampleRate)
    }
    if ctx.waitingForRingRefill {
        // Clock silence through the delay line while unread frames accumulate.
        // This drains pending audio and avoids replaying it when the producer resumes.
        memset(ctx.consumerScratch, 0, frames * 2 * MemoryLayout<Float>.size)
        ctx.lastFillFramesBits.store(Double(0).bitPattern, ordering: .relaxed)
        ctx.lastRatePPMBits.store(Double(0).bitPattern, ordering: .relaxed)
    } else {
        let ratio = controller.update(currentFillFrames: fill, dtSeconds: dt)
        let delivered = reader.readResampledInterleaved(
            into: ctx.consumerScratch, frameCount: frames, rateRatio: ratio, targetRecoverFill: targetF)
        ctx.waitingForRingRefill = delivered < frames
        ctx.lastFillFramesBits.store(fill.bitPattern, ordering: .relaxed)
        ctx.lastRatePPMBits.store(((ratio - 1.0) * 1_000_000.0).bitPattern, ordering: .relaxed)
    }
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
    guard ctx.active.load(ordering: .acquiring) else { return noErr }
    ctx.outputCallbacks.wrappingAdd(1, ordering: .relaxed)

    let (frames, peak) = extractTapToScratch(inInputData, scratch: ctx.producerScratch, maxFrames: ctx.producerFrameLimit)
    guard frames >= 0 else { ctx.stopForCallbackFault(.inputBlockChanged); return noErr }
    ctx.recordTapPeak(peak, frames: frames)
    guard frames > 0, !outABL.isEmpty else { return noErr }
    guard outABL.count == ctx.p2LocalBufferCount + ctx.p2HomePodBufferCount,
          let localFrames = stereoFrameCount(outABL, start: ctx.p2LocalBufferStart,
              count: ctx.p2LocalBufferCount, limit: ctx.consumerFrameLimit),
          let homepodFrames = stereoFrameCount(outABL, start: ctx.p2HomePodBufferStart,
              count: ctx.p2HomePodBufferCount, limit: ctx.consumerFrameLimit),
          localFrames == frames, homepodFrames == frames else {
        ctx.stopForCallbackFault(.outputBlockChanged)
        return noErr
    }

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

/// Cancellation generations are control-plane only; no locks are added to the audio callbacks.
final class EngineOperationEpoch: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0
    @discardableResult func advance() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        value &+= 1
        return value
    }
    var current: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return value
    }
    func matches(_ expected: UInt64) -> Bool { current == expected }
}

private struct OutputFormatSignature: Equatable, Sendable {
    struct Stream: Equatable, Sendable {
        let id: UInt32
        let virtual: ASBDInfo?
        let physical: ASBDInfo?
    }
    let rate: Double
    let bufferFrames: UInt32
    let channelLayout: [Int]
    let clockDomain: UInt32?
    let streams: [Stream]

    static func read(_ device: AudioDeviceID) -> Self {
        Self(rate: HALProber.getFloat64(device, selector: kAudioDevicePropertyNominalSampleRate).0 ?? 0,
             bufferFrames: HALProber.getUInt32(device, selector: kAudioDevicePropertyBufferFrameSize).0 ?? 0,
             channelLayout: HALProber.channelCounts(device, scope: kAudioDevicePropertyScopeOutput).buffers,
             clockDomain: HALProber.getUInt32(device, selector: kAudioDevicePropertyClockDomain).0,
             streams: HALProber.probeStreams(device, scope: kAudioDevicePropertyScopeOutput).map {
                 Stream(id: $0.streamID, virtual: $0.virtualFormat, physical: $0.physicalFormat)
             })
    }
}

public enum RouteRevalidationReason: Sendable {
    case receiverReappeared
    case systemWoke
    case defaultOutputChanged
}

/// Production CoreAudio dual-output engine implementing P1-A, P1-B, and P2 with
/// non-blocking TCC-safe startup, click-free delay/gain control, volume following, sleep/wake & reconnect resilience.
public final class DualOutputEngine: @unchecked Sendable {
    private let controlQueue = DispatchQueue(label: "com.airsync.dual-engine.control")
    private let controlQueueKey = DispatchSpecificKey<UInt8>()
    private let calibrationQueueKey = DispatchSpecificKey<UInt8>()
    private let callbackLock = NSLock()
    private let sessionEpoch = EngineOperationEpoch()
    private let routeEpoch = EngineOperationEpoch()
    private var activeRouteEpoch: UInt64 = 0
    private let pipelineEpoch = EngineOperationEpoch()
    private let calibrationEpoch = EngineOperationEpoch()
    private let sleeping = Atomic<Bool>(false)
    private var activeSessionEpoch: UInt64 = 0
    private var routeRevalidationNotified = false
    private var measurementLatency: [UInt32?]?
    private var pendingLatencyReconcile = false
    private var driverCleanupFailed = false
    private let calibrationQueue = DispatchQueue(label: "com.airsync.dual-engine.calibration", qos: .userInitiated)
    /// Lightweight lock ONLY for fast state/telemetry reads (NEVER held across CoreAudio blocking calls!).
    private let stateLock = NSLock()
    private let stopRequested = Atomic<Bool>(false)
    private let calibrationCancellation = EngineOperationEpoch()

    // Owned by controlQueue; mirrored under stateLock for non-blocking telemetry/state reads.
    private var config: DualOutputConfig?
    private var sampleRate: Double = 48_000.0
    private var stateMachine = SyncStateMachine()
    private var cachedHomePodFormat: OutputFormatSignature?
    private var cachedLocalFormat: OutputFormatSignature?
    private var cachedHomePodSR: Double = 0
    private var cachedHomePodStreamLat: UInt32 = 0
    private var calibrationProbeOffsetMs: Double = 0.0
    /// Measured acoustic residual relative to HAL auto alignment (`calibratedBase - halAutoBase`), preserved across reconnects.
    private var calibratedHALOffsetMs: Double?
    private var preSessionLocalUID: String?
    private var modifiedLocalSampleRate: Double?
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
    private var lastVolumeSnapshot: VolumeSnapshot?
    private var halMonitor: HALMonitor?

    private var stored_onLog: (@Sendable (String) -> Void)?
    public var onLog: (@Sendable (String) -> Void)? {
        get { callbackLock.lock(); defer { callbackLock.unlock() }; return stored_onLog }
        set { callbackLock.lock(); stored_onLog = newValue; callbackLock.unlock() }
    }
    private var stored_onStateChanged: (@Sendable (SyncState) -> Void)?
    public var onStateChanged: (@Sendable (SyncState) -> Void)? {
        get { callbackLock.lock(); defer { callbackLock.unlock() }; return stored_onStateChanged }
        set { callbackLock.lock(); stored_onStateChanged = newValue; callbackLock.unlock() }
    }
    /// Fired whenever `DualOutputEngine` updates `initialDelayMs` internally (adaptive streamLatency or calibration).
    private var stored_onBaseDelayChanged: (@Sendable (Double, String) -> Void)?
    public var onBaseDelayChanged: (@Sendable (Double, String) -> Void)? {
        get { callbackLock.lock(); defer { callbackLock.unlock() }; return stored_onBaseDelayChanged }
        set { callbackLock.lock(); stored_onBaseDelayChanged = newValue; callbackLock.unlock() }
    }
    /// Fired whenever hardware or user-driven HomePod/Mac volume or mute state changes during an active session.
    private var externalVolumeHandler: (@Sendable (GroupVolumeChange) -> Void)?
    public var onExternalVolumeChange: (@Sendable (GroupVolumeChange) -> Void)? {
        get { callbackLock.withLock { externalVolumeHandler } }
        set { callbackLock.withLock { externalVolumeHandler = newValue } }
    }

    private var stored_onVolumeChanged: (@Sendable (VolumeSnapshot) -> Void)?
    public var onVolumeChanged: (@Sendable (VolumeSnapshot) -> Void)? {
        get { callbackLock.lock(); defer { callbackLock.unlock() }; return stored_onVolumeChanged }
        set { callbackLock.lock(); stored_onVolumeChanged = newValue; callbackLock.unlock() }
    }
    private var stored_onCalibrationInvalidated: (@Sendable (String) -> Void)?
    public var onCalibrationInvalidated: (@Sendable (String) -> Void)? {
        get { callbackLock.lock(); defer { callbackLock.unlock() }; return stored_onCalibrationInvalidated }
        set { callbackLock.lock(); stored_onCalibrationInvalidated = newValue; callbackLock.unlock() }
    }
    private var stored_onRouteRevalidationRequired: (@Sendable (RouteRevalidationReason) -> Void)?
    public var onRouteRevalidationRequired: (@Sendable (RouteRevalidationReason) -> Void)? {
        get { callbackLock.lock(); defer { callbackLock.unlock() }; return stored_onRouteRevalidationRequired }
        set { callbackLock.lock(); stored_onRouteRevalidationRequired = newValue; callbackLock.unlock() }
    }

    public enum Role: Sendable {
        case standalone
        case menuOutput
        case additionalSpeakers

        var allowsLocalFallback: Bool { self != .additionalSpeakers }
        var preserveLocalVolumeOnStart: Bool { self != .standalone }

        func mutesLocal(_ snapshot: VolumeSnapshot, softwareMuted: Bool) -> Bool {
            (self == .additionalSpeakers && snapshot.primaryMuted)
                || snapshot.mutesLocalPlayback(softwareMuted: softwareMuted)
        }
    }

    private let role: Role

    public init(role: Role = .standalone) {
        self.role = role
        controlQueue.setSpecific(key: controlQueueKey, value: 1)
        calibrationQueue.setSpecific(key: calibrationQueueKey, value: 1)
    }

    private func serialized<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: controlQueueKey) != nil { return try body() }
        return try controlQueue.sync(execute: body)
    }

    private var sessionCanContinue: Bool {
        sessionEpoch.matches(activeSessionEpoch) && !stopRequested.load(ordering: .acquiring)
            && !sleeping.load(ordering: .acquiring)
    }

    private func invalidateCalibration(_ reason: String) {
        calibrationEpoch.advance()
        calibrationCancellation.advance()
        stateLock.lock()
        calibratedHALOffsetMs = nil
        config?.initialCalibratedHALOffsetMs = nil
        config?.initialCalibrationContext = nil
        config?.manualTrimMs = 0
        calibrationProbeOffsetMs = 0
        let cfg = config
        let ctx = rtContext
        let sr = sampleRate
        stateLock.unlock()
        if let cfg, let ctx,
           Self.updatingAlignment(cfg, sampleRate: sr, baseDelayMs: nil, manualTrimMs: nil) != nil {
            applyDelayTargets(cfg: cfg, ctx: ctx, sampleRate: sr)
        }
        onCalibrationInvalidated?(reason)
    }

    deinit {
        stopSync()
    }

    /// Non-blocking state read (safe to call from `@MainActor` even while `AudioDeviceCreateIOProcID` awaits TCC!).
    public var currentState: SyncState {
        let pipeline = pipelineEpoch.current
        stateLock.lock()
        let state = stateMachine.state
        let ctx = rtContext
        stateLock.unlock()
        if let reason = reportCallbackFaultIfNeeded(ctx, pipeline: pipeline) { return .error(reason) }
        return state
    }

    /// Only non-realtime callers enter here. The first observer schedules one control-queue
    /// cleanup; a stale pipeline's fault cannot tear down its replacement.
    private func reportCallbackFaultIfNeeded(_ ctx: RTContext?, pipeline: UInt64) -> String? {
        guard let ctx, let fault = RTCallbackFault(rawValue: ctx.callbackFault.load(ordering: .acquiring)) else { return nil }
        if !ctx.callbackFaultReported.exchange(true, ordering: .acquiringAndReleasing) {
            controlQueue.async { [weak self] in
                guard let self, self.pipelineEpoch.matches(pipeline), self.sessionCanContinue else { return }
                self.invalidateCalibration("unexpectedCallbackFormat")
                let actions = self.mutateStateMachine { $0.handle(.pipelineFailed(fault.description)) }
                self.executeActions(actions)
            }
        }
        return fault.description
    }

    /// Current calibrated acoustic residual relative to HAL auto alignment, if calibrated.
    public var currentCalibratedHALOffsetMs: Double? {
        stateLock.lock()
        let v = calibratedHALOffsetMs
        stateLock.unlock()
        return v
    }

    /// Starts the engine asynchronously on `controlQueue` so macOS 27.2's synchronous TCC IPC
    /// inside `AudioDeviceCreateIOProcID` never freezes `@MainActor` / UI.
    public func startAsync(config: DualOutputConfig, completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        let request = sessionEpoch.advance()
        stopRequested.store(true, ordering: .releasing)
        calibrationEpoch.advance()
        controlQueue.async { [weak self] in
            guard let self, self.sessionEpoch.matches(request) else {
                completion(.failure(DualOutputError.cancelled))
                return
            }
            self.activeSessionEpoch = request
            self.stopRequested.store(false, ordering: .releasing)
            do {
                try self.startPipelineInternal(config: config, isInitialUserStart: true)
                guard self.sessionCanContinue else { throw DualOutputError.cancelled }
                completion(.success(()))
            } catch {
                self.teardownResources(fadeOut: false, stopMonitor: true, restoreLocalHardware: true)
                if self.sessionCanContinue { self.emitState(.pipelineFailed("\(error)")) }
                completion(.failure(error))
            }
        }
    }

    /// Synchronous CLI entry point; reentrant use on the control queue never deadlocks.
    public func startSync(config: DualOutputConfig) throws {
        let request = sessionEpoch.advance()
        stopRequested.store(true, ordering: .releasing)
        calibrationEpoch.advance()
        try serialized {
            guard sessionEpoch.matches(request) else { throw DualOutputError.cancelled }
            activeSessionEpoch = request
            stopRequested.store(false, ordering: .releasing)
            do {
                try startPipelineInternal(config: config, isInitialUserStart: true)
                guard sessionCanContinue else { throw DualOutputError.cancelled }
            } catch {
                teardownResources(fadeOut: false, stopMonitor: true, restoreLocalHardware: true)
                if sessionCanContinue { emitState(.pipelineFailed("\(error)")) }
                throw error
            }
        }
    }

    public func stopAsync(completion: (@Sendable () -> Void)? = nil) {
        let request = sessionEpoch.advance()
        stopRequested.store(true, ordering: .releasing)
        calibrationCancellation.advance()
        calibrationEpoch.advance()
        controlQueue.async { [weak self] in
            guard let self else { completion?(); return }
            if self.sessionEpoch.matches(request) { self.stopInternalOnControlQueue() }
            // Let the canceled microphone/afplay worker finish all defers before advertising
            // a completed stop. Never wait for it while holding the control queue.
            self.calibrationQueue.async { completion?() }
        }
    }

    public func stopSync() {
        let request = sessionEpoch.advance()
        stopRequested.store(true, ordering: .releasing)
        calibrationCancellation.advance()
        calibrationEpoch.advance()
        serialized {
            if sessionEpoch.matches(request) { stopInternalOnControlQueue() }
        }
        if DispatchQueue.getSpecific(key: controlQueueKey) == nil,
           DispatchQueue.getSpecific(key: calibrationQueueKey) == nil {
            calibrationQueue.sync {}
        }
    }

    /// Query after stopSync or the stopAsync completion, never from an audio callback.
    public var didCleanlyStop: Bool {
        serialized { currentState == .idle && !driverCleanupFailed && rtContext == nil }
    }

    public func handleSystemWillSleep() {
        sleeping.store(true, ordering: .releasing)
        calibrationCancellation.advance()
        calibrationEpoch.advance()
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.cancelReconnectRetry()
            self.invalidateCalibration("systemWillSleep")
            let actions = self.mutateStateMachine { $0.handle(.systemWillSleep) }
            self.executeActions(actions)
        }
    }

    public func handleSystemDidWake() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.sleeping.store(false, ordering: .releasing)
            guard self.currentState == .sleeping, !self.stopRequested.load(ordering: .acquiring) else { return }
            // A generic AirPlay UID may now represent another receiver. The UI must re-confirm
            // the saved Bonjour identity through the native route picker before starting again.
            self.routeRevalidationNotified = true
            self.onRouteRevalidationRequired?(.systemWoke)
        }
    }

    /// Updates base alignment delay in milliseconds (click-free slew or raised-cosine crossfade).
    /// Invalid requests preserve the current value. Completion always receives the actual base,
    /// or nil when the session no longer has a configuration.
    public func setDelayMs(_ delayMs: Double, completion: (@Sendable (Double?) -> Void)? = nil) {
        enqueueAlignmentUpdate(baseDelayMs: delayMs, manualTrimMs: nil) { telemetry in
            completion?(telemetry?.baseDelayMs)
        }
    }

    /// Updates manual fine trim in milliseconds. Completion reports the applied value, including
    /// the unchanged value when the requested total delay cannot be produced by this route.
    public func setManualTrimMs(_ trimMs: Double, completion: (@Sendable (Double?) -> Void)? = nil) {
        enqueueAlignmentUpdate(baseDelayMs: nil, manualTrimMs: trimMs) { telemetry in
            completion?(telemetry?.manualTrimMs)
        }
    }

    /// Atomically updates base and trim so a valid final alignment is not rejected because an
    /// intermediate base-only or trim-only state would be impossible. Completion runs on the
    /// control queue and always reports the actual configuration, or nil after a stopped session.
    public func setAlignment(baseDelayMs: Double, manualTrimMs: Double,
                             completion: (@Sendable (DualOutputTelemetry?) -> Void)? = nil) {
        enqueueAlignmentUpdate(baseDelayMs: baseDelayMs, manualTrimMs: manualTrimMs, completion: completion)
    }

    /// Probe the active route on the control queue and acknowledge only a realizable reset.
    public func applyAutoHALDelay(completion: @escaping @Sendable (DualOutputTelemetry?) -> Void) {
        let session = sessionEpoch.current
        let pipeline = pipelineEpoch.current
        controlQueue.async { [weak self] in
            guard let self, self.sessionEpoch.matches(session), self.pipelineEpoch.matches(pipeline),
                  self.sessionCanContinue, self.currentState.canRequestAcousticCalibration,
                  self.refreshAlignmentFromHAL(preserveAcousticOffset: false, resetManualTrim: true) else {
                completion(nil)
                return
            }
            completion(self.telemetrySnapshot())
        }
    }

    /// Keep the current route and change the alignment delay only after the hardware mute is confirmed.
    public func setZeroDelayLocalPassthrough(
        _ enabled: Bool,
        completion: @escaping @Sendable (Result<DualOutputTelemetry, DualOutputError>) -> Void
    ) {
        let session = sessionEpoch.current
        let pipeline = pipelineEpoch.current
        controlQueue.async { [weak self] in
            guard let self, self.sessionEpoch.matches(session), self.pipelineEpoch.matches(pipeline),
                  self.sessionCanContinue else { completion(.failure(.cancelled)); return }
            let state = self.currentState
            let (config, ctx, follower, rate) = self.stateLock.withLock {
                (self.config, self.rtContext, self.volumeFollower, self.sampleRate)
            }
            guard state == .active || state == .awaitingTCC || state == .tccDenied,
                  let config, let ctx, let follower else {
                completion(.failure(.listeningModeUnavailable))
                return
            }
            guard (try? self.verifySelectedRoute(config: config, homepodID: self.homepodDeviceID,
                                                localID: self.localDeviceID)) != nil else {
                completion(.failure(.routeChanged))
                return
            }
            guard follower.setPrimarySilencedForLocalOnly(enabled) else {
                completion(.failure(.homePodMuteUnavailable))
                return
            }
            guard self.sessionCanContinue, self.routeEpoch.matches(self.activeRouteEpoch) else {
                completion(.failure(.routeChanged))
                return
            }
            // The follower's callback can also update the volume balance under stateLock.
            let applied = self.stateLock.withLock {
                self.config?.zeroDelayLocalPassthrough = enabled ? true : nil
                return self.config ?? config
            }
            self.applyDelayTargets(cfg: applied, ctx: ctx, sampleRate: rate)
            completion(.success(self.telemetrySnapshot()))
        }
    }

    private func enqueueAlignmentUpdate(baseDelayMs: Double?, manualTrimMs: Double?,
                                        completion: (@Sendable (DualOutputTelemetry?) -> Void)?) {
        let session = sessionEpoch.current
        controlQueue.async { [weak self] in
            guard let self else { completion?(nil); return }
            self.stateLock.lock()
            let previous = self.config
            let sr = self.sampleRate
            self.stateLock.unlock()
            guard let previous else { completion?(nil); return }
            guard self.sessionEpoch.matches(session),
                  let next = Self.updatingAlignment(previous, sampleRate: sr,
                      baseDelayMs: baseDelayMs, manualTrimMs: manualTrimMs) else {
                self.onLog?("Rejected stale or unrealizable alignment request; retained current delay")
                completion?(self.telemetrySnapshot())
                return
            }
            self.cancelAcousticCalibration()
            self.stateLock.lock()
            self.config = next
            self.calibrationProbeOffsetMs = 0
            if baseDelayMs != nil {
                self.calibratedHALOffsetMs = nil
                self.config?.initialCalibratedHALOffsetMs = nil
            }
            let ctx = self.rtContext
            self.stateLock.unlock()
            if let ctx { self.applyDelayTargets(cfg: next, ctx: ctx, sampleRate: sr) }
            completion?(self.telemetrySnapshot())
        }
    }

    public func setLocalGain(_ gain: Float) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.cancelAcousticCalibration()
            let safeGain = gain.isFinite ? max(0, min(2, gain)) : 0
            self.stateLock.lock()
            self.config?.localGain = safeGain
            let ctx = self.rtContext
            self.stateLock.unlock()
            ctx?.localGainSmoother.setTargetGain(safeGain)
        }
    }

    public func setLocalMuted(_ muted: Bool) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.cancelAcousticCalibration()
            self.stateLock.lock()
            self.config?.localMuted = muted
            let ctx = self.rtContext
            let vf = self.volumeFollower
            self.stateLock.unlock()
            ctx?.localGainSmoother.setMuted(vf.map { self.role.mutesLocal($0.currentSnapshot(), softwareMuted: muted) } ?? muted)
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

    public func applyGroupChange(_ change: GroupVolumeChange) {
        guard role == .additionalSpeakers else { return }
        let pipeline = pipelineEpoch.current
        controlQueue.async { [weak self] in
            guard let self, self.pipelineEpoch.matches(pipeline), self.sessionCanContinue else { return }
            self.stateLock.withLock { self.volumeFollower }?.applyGroupChange(change)
        }
    }

    /// Synchronously sets BOTH HomePod and Mac hardware volumes while preserving relative balance offset.
    public func setSyncedMasterVolume(_ value: Float) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            guard self.config?.zeroDelayLocalPassthrough != true else { self.stateLock.unlock(); return }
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
            guard self.config?.zeroDelayLocalPassthrough != true else { self.stateLock.unlock(); return }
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
            let vf = self.volumeFollower
            self.stateLock.unlock()
            vf?.setLocalMuteIndependent(muted)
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
        calibrationCancellation.advance()
        // The old worker keeps its generation until its own cleanup runs; a subsequent
        // measurement always advances it, so an old defer cannot clear the new probe.
    }

    /// Runs optional on-demand live acoustic calibration while the engine is `.active`.
    /// Uses `/usr/bin/afplay` (separate PID -> not excluded by Process Tap) and opens the built-in
    /// microphone only during this measurement.
    public func runInteractiveAcousticCalibration(
        amplitude: Float = 0.30,
        onProbeProgress: (@Sendable (Int, Int) -> Void)? = nil,
        completion: @escaping @Sendable (Result<AcousticCalibrationResult, Error>) -> Void
    ) {
        // Bind cancellation to the request before queueing any HAL or microphone work.
        let cancellation = calibrationCancellation.current
        let session = sessionEpoch.current
        let pipeline = pipelineEpoch.current
        controlQueue.async { [weak self] in
            guard let self, self.calibrationCancellation.matches(cancellation),
                  self.sessionEpoch.matches(session), self.pipelineEpoch.matches(pipeline) else {
                completion(.failure(AcousticCalibrationError.cancelled))
                return
            }
            self.stateLock.lock()
            let curState = self.stateMachine.state
            let cfg = self.config
            let vf = self.volumeFollower
            self.stateLock.unlock()

            guard curState.canRequestAcousticCalibration, let cfg, let calibrationContext = self.rtContext else {
                completion(.failure(AcousticCalibrationError.engineNotActive))
                return
            }
            do {
                try CalibrationReadiness.checkOutputLevels(vf?.currentSnapshot(),
                    localMuted: cfg.zeroDelayLocalPassthrough == true || cfg.localMuted, localGain: cfg.localGain)
            } catch {
                completion(.failure(error))
                return
            }

            if let vf {
                self.onLog?(String(format: "Calibration start: HomePod %.0f%%, Mac %.0f%%, local gain %.0f%%, base %.2f ms, trim %+.2f ms",
                                   Double(vf.currentPrimaryVolume) * 100, Double(vf.currentLocalVolume) * 100,
                                   Double(cfg.localGain) * 100, cfg.initialDelayMs, cfg.manualTrimMs))
            }
            let measuredHomePodID = self.homepodDeviceID
            let largestProbe = AcousticCalibrator.secondProbeMs + AcousticCalibrator.confirmationStepMs
            guard Self.isDelayRealizable(mode: cfg.mode, sampleRate: calibrationContext.sampleRate,
                                         signedDelayMs: cfg.initialDelayMs + cfg.manualTrimMs + largestProbe) else {
                completion(.failure(AcousticCalibrationError.delayOutOfRange))
                return
            }
            let measuredLocalID = self.localDeviceID
            let initialHomePodFormat = OutputFormatSignature.read(measuredHomePodID)
            let initialLocalFormat = OutputFormatSignature.read(measuredLocalID)
            self.measurementLatency = nil
            self.pendingLatencyReconcile = false
            let actions = self.mutateStateMachine { $0.handle(.calibrationRequested) }
            guard !actions.isEmpty else {
                completion(.failure(AcousticCalibrationError.engineNotActive))
                return
            }
            let measurement = self.calibrationEpoch.advance()

            let startBaseDelay = cfg.initialDelayMs
            let startTrim = cfg.manualTrimMs
            let mode = cfg.mode

            self.calibrationQueue.async { [weak self] in
                guard let self else {
                    completion(.failure(AcousticCalibrationError.cancelled))
                    return
                }
                do {
                    if !self.calibrationCancellation.matches(cancellation) { throw AcousticCalibrationError.cancelled }
                    let initial = CalibrationReadiness.Sample(calibrationContext)
                    let initialActivity = calibrationContext.calibrationActiveFrames.load(ordering: .relaxed)
                    let clock = try AcousticCalibrator.startCalibrationClock()
                    defer {
                        AcousticCalibrator.terminateAndReap(clock.player)
                        try? FileManager.default.removeItem(at: clock.file)
                    }
                    let settleDeadline = ProcessInfo.processInfo.systemUptime + 8.0
                    let ringTarget = Self.minimumLocalDelayMs(mode: mode, sampleRate: calibrationContext.sampleRate)
                    let maxBlockFrames = max(calibrationContext.producerFrameLimit, calibrationContext.consumerFrameLimit)
                    let maxGap = max(0.2, 2 * Double(maxBlockFrames) / calibrationContext.sampleRate)
                    var needsPrime = mode == .p1DecoupledRing
                    var readiness = CalibrationReadiness()
                    var settled: CalibrationReadiness.Sample?
                    while ProcessInfo.processInfo.systemUptime < settleDeadline {
                        if !self.calibrationCancellation.matches(cancellation) || !self.sessionEpoch.matches(session)
                            || !self.pipelineEpoch.matches(pipeline) || !self.calibrationEpoch.matches(measurement)
                            || self.stopRequested.load(ordering: .acquiring) {
                            throw AcousticCalibrationError.cancelled
                        }
                        guard clock.player.isRunning else {
                            throw AcousticCalibrationError.chirpPlaybackFailed("Calibration audio stream exited during startup")
                        }
                        let snap = CalibrationReadiness.Sample(calibrationContext)
                        guard calibrationContext.calibrationActiveFrames.load(ordering: .relaxed) == initialActivity else {
                            throw AcousticCalibrationError.otherAudioPlaying
                        }
                        if needsPrime, snap.produced > initial.produced {
                            calibrationContext.prepareRingForCalibration.store(true, ordering: .releasing)
                            needsPrime = false
                        }
                        if readiness.observe(snap, at: ProcessInfo.processInfo.systemUptime, ringTargetMs: ringTarget, maxCallbackGap: maxGap) {
                            settled = snap
                            break
                        }
                        Thread.sleep(forTimeInterval: 0.05)
                    }

                    guard let settled else {
                        let end = CalibrationReadiness.Sample(calibrationContext)
                        self.onLog?(String(format: "Calibration readiness: producer +%llu, output +%llu, ring %.2f ms (target %.2f ms)",
                                           end.produced &- initial.produced, end.outputs &- initial.outputs, end.ringFillMs, ringTarget))
                        throw end.produced == initial.produced ? AcousticCalibrationError.pipelineNoInput : .pipelineNotReady
                    }
                    // Starting an idle AirPlay stream can change its latency. Bind the
                    // measurement to the running route before the first acoustic probe.
                    let initialLatency = try self.controlQueue.sync {
                        guard self.calibrationEpoch.matches(measurement), self.pipelineEpoch.matches(pipeline),
                              self.sessionEpoch.matches(session), self.calibrationCancellation.matches(cancellation)
                        else { throw AcousticCalibrationError.cancelled }
                        let latency = Self.calibrationLatencySignature(homepod: measuredHomePodID, local: measuredLocalID)
                        self.measurementLatency = latency
                        return latency
                    }
                    let result = try AcousticCalibrator.runLiveCalibration(
                        currentBaseDelayMs: startBaseDelay,
                        amplitude: amplitude,
                        capturedSignalCount: { calibrationContext.calibrationActiveFrames.load(ordering: .relaxed) },
                        maximumSignalCountPerBurst: CalibrationTapWindow.maximumBurstFrames(
                            sampleRate: calibrationContext.sampleRate, blockFrames: calibrationContext.producerFrameLimit),
                        probeIsApplied: { offset in
                            Self.probeDelayIsApplied(offset, config: cfg, ctx: calibrationContext)
                        },
                        canApplyProbe: { offset in
                            Self.isDelayRealizable(mode: mode, sampleRate: calibrationContext.sampleRate,
                                                  signedDelayMs: startBaseDelay + startTrim + offset)
                        },
                        onProbeProgress: onProbeProgress,
                        isCancelled: { [weak self] in
                            guard let self else { return true }
                            return !self.calibrationCancellation.matches(cancellation)
                                || self.stopRequested.load(ordering: .acquiring)
                                || !self.sessionEpoch.matches(session) || !self.pipelineEpoch.matches(pipeline)
                                || !self.calibrationEpoch.matches(measurement)
                        },
                        setProbeOffsetMs: { [weak self] offset in
                            self?.setCalibrationProbeOffsetMs(offset, cancellation: cancellation, measurement: measurement,
                                                               pipeline: pipeline, session: session)
                        },
                        onProgress: { [weak self] msg in
                            self?.onLog?(msg)
                        }
                    )

                    let finalBase = result.newBaseDelayMs
                    guard finalBase.isFinite, abs(finalBase) <= 3000,
                          Self.isDelayRealizable(mode: mode, sampleRate: self.telemetrySnapshot().sampleRate,
                                                 signedDelayMs: finalBase + startTrim) else {
                        throw AcousticCalibrationError.delayOutOfRange
                    }

                    self.controlQueue.sync { [weak self] in
                        guard let self else {
                            completion(.failure(AcousticCalibrationError.cancelled))
                            return
                        }
                        guard self.sessionEpoch.matches(session), self.pipelineEpoch.matches(pipeline),
                              self.calibrationEpoch.matches(measurement), self.calibrationCancellation.matches(cancellation),
                              self.sessionCanContinue else {
                            self.finishCancelledCalibrationIfCurrent(measurement: measurement, pipeline: pipeline, session: session)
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

                        guard let activeCfg else {
                            self.finishCancelledCalibrationIfCurrent(measurement: measurement, pipeline: pipeline, session: session)
                            completion(.failure(AcousticCalibrationError.cancelled))
                            return
                        }
                        let end = CalibrationReadiness.Sample(calibrationContext)
                        guard end.produced > settled.produced, end.outputs > settled.outputs,
                              end.underruns == settled.underruns, end.overruns == settled.overruns else {
                            self.finishCancelledCalibrationIfCurrent(measurement: measurement, pipeline: pipeline, session: session)
                            completion(.failure(AcousticCalibrationError.audioInterrupted))
                            return
                        }
                        let snapshot = HALProber.snapshot(outputsOnly: true)
                        guard let hp = snapshot.devices.first(where: { $0.uid == activeCfg.homepodUID && $0.isAlive }),
                              let local = snapshot.devices.first(where: { $0.uid == activeCfg.localUID && $0.isAlive }),
                              snapshot.defaultOutputDeviceID == hp.objectID,
                              HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice) == hp.objectID,
                              OutputFormatSignature.read(hp.objectID) == initialHomePodFormat,
                              OutputFormatSignature.read(local.objectID) == initialLocalFormat,
                              Self.calibrationLatencySignature(homepod: hp.objectID, local: local.objectID) == initialLatency else {
                            self.finishCancelledCalibrationIfCurrent(measurement: measurement, pipeline: pipeline, session: session)
                            completion(.failure(AcousticCalibrationError.routeChanged))
                            return
                        }
                        let (_, halBase) = Self.computeAutoAlignment(mode: activeCfg.mode, homepod: hp,
                                                                     local: local, manualTrimMs: activeCfg.manualTrimMs)
                        self.stateLock.lock()
                        self.calibratedHALOffsetMs = finalBase - halBase
                        self.cachedHomePodStreamLat = hp.primaryOutputStreamLatency ?? 0
                        self.stateLock.unlock()

                        self.pendingLatencyReconcile = false
                        let finActions = self.mutateStateMachine { $0.handle(.calibrationFinished(offsetMs: finalBase)) }
                        self.executeActions(finActions)
                        guard self.currentState == .active, self.currentCalibratedHALOffsetMs != nil else {
                            completion(.failure(AcousticCalibrationError.delayOutOfRange))
                            return
                        }
                        completion(.success(result))
                    }
                } catch {
                    self.controlQueue.async { [weak self] in
                        guard let self else {
                            completion(.failure(error))
                            return
                        }
                        guard self.sessionEpoch.matches(session), self.pipelineEpoch.matches(pipeline),
                              self.calibrationEpoch.matches(measurement) else {
                            completion(.failure(AcousticCalibrationError.cancelled))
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

    private func finishCancelledCalibrationIfCurrent(measurement: UInt64, pipeline: UInt64, session: UInt64) {
        guard sessionEpoch.matches(session), pipelineEpoch.matches(pipeline), calibrationEpoch.matches(measurement) else { return }
        stateLock.lock()
        calibrationProbeOffsetMs = 0
        let cfg = config
        let ctx = rtContext
        let sr = sampleRate
        stateLock.unlock()
        if let cfg, let ctx { applyDelayTargets(cfg: cfg, ctx: ctx, sampleRate: sr) }
        emitState(.calibrationFailed("cancelled"))
        reconcileAdaptiveHomePodStreamLatencyIfActive()
    }

    private func setCalibrationProbeOffsetMs(_ offsetMs: Double, cancellation: UInt64, measurement: UInt64, pipeline: UInt64, session: UInt64) {
        serialized {
            guard sessionEpoch.matches(session), pipelineEpoch.matches(pipeline), calibrationEpoch.matches(measurement),
                  currentState == .calibrating, offsetMs.isFinite,
                  offsetMs == 0 || calibrationCancellation.matches(cancellation) else { return }
            stateLock.lock()
            if let cfg = config, !Self.isDelayRealizable(mode: cfg.mode, sampleRate: sampleRate,
                                                        signedDelayMs: cfg.initialDelayMs + cfg.manualTrimMs + offsetMs) {
                stateLock.unlock()
                calibrationCancellation.advance()
                onLog?("Calibration probe would exceed the realizable delay range; canceled without applying it")
                return
            }
            calibrationProbeOffsetMs = offsetMs
            let cfg = config
            let ctx = rtContext
            let sr = sampleRate
            stateLock.unlock()
            if let cfg, let ctx { applyDelayTargets(cfg: cfg, ctx: ctx, sampleRate: sr) }
        }
    }

    /// Non-blocking telemetry snapshot safe to call on `@MainActor` even while `controlQueue` awaits TCC.
    public func telemetrySnapshot() -> DualOutputTelemetry {
        let telemetryPipeline = pipelineEpoch.current
        stateLock.lock()
        var curState = stateMachine.state
        let cfg = config
        let sr = sampleRate
        let ctx = rtContext
        let vf = volumeFollower
        let hpSR = cachedHomePodSR
        let hpLat = cachedHomePodStreamLat
        stateLock.unlock()
        if let reason = reportCallbackFaultIfNeeded(ctx, pipeline: telemetryPipeline) { curState = .error(reason) }

        let mode = cfg?.mode ?? .p1SingleAggregate
        let tapCbs = ctx?.tapCallbacks.load(ordering: .relaxed) ?? 0
        let outCbs = ctx?.outputCallbacks.load(ordering: .relaxed) ?? 0
        let nonSilent = ctx?.nonSilentCallbacks.load(ordering: .relaxed) ?? 0
        let consecSilent = ctx?.consecutiveSilent.load(ordering: .relaxed) ?? 0
        let peak = Float(bitPattern: ctx?.peakBits.load(ordering: .relaxed) ?? 0)
        let peakDB = peak > 1e-6 ? 20.0 * log10(Double(peak)) : -120.0
        let threshold = UInt64(max(1, cfg?.silenceTCCThresholdCallbacks ?? 250))
        let suspectedTCC = (nonSilent == 0 && consecSilent >= threshold)

        // Feed audio/silence TCC telemetry signals asynchronously into SyncStateMachine if needed
        if nonSilent > 0 && (curState == .awaitingTCC || curState == .tccDenied) {
            controlQueue.async { [weak self] in
                guard let self, self.pipelineEpoch.matches(telemetryPipeline) else { return }
                self.emitState(.audioSignalDetected)
            }
        } else if suspectedTCC && (curState == .active || curState == .awaitingTCC) {
            controlQueue.async { [weak self] in
                guard let self, self.pipelineEpoch.matches(telemetryPipeline) else { return }
                self.emitState(.silentCallbacksThresholdReached)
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
            homepodUID: cfg?.homepodUID ?? "",
            localUID: cfg?.localUID ?? "",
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
            zeroDelayLocalPassthrough: ctx == nil ? nil : cfg?.zeroDelayLocalPassthrough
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
        } else {
            // Preserve the required signed value even in P1. Its validation must reject an
            // impossible advance instead of silently replacing it with a zero-delay claim.
            baseDelayMs = -basePlan.uncompensatedLocalLagMs
        }
        return (displayPlan, baseDelayMs)
    }

    static func supportsOutputLayout(_ layout: [Int]) -> Bool {
        layout == [1] || layout == [2] || layout == [1, 1]
    }

    /// Independent callback phases need one producer block plus one consumer block in
    /// the fixed 25 ms ring, with 8 frames reserved for cubic lookahead and rate correction.
    static func supportsRingCallbackBudget(sampleRate: Double, producerFrames: Int, consumerFrames: Int) -> Bool {
        guard sampleRate.isFinite, sampleRate > 0, sampleRate <= 768_000,
              (1...8192).contains(producerFrames), (1...8192).contains(consumerFrames) else { return false }
        let target = max(512, Int((sampleRate * 0.025).rounded()))
        return producerFrames + consumerFrames + 8 <= target
    }

    public static func minimumLocalDelayMs(mode: RoutingMode, sampleRate: Double) -> Double {
        guard mode == .p1DecoupledRing, sampleRate.isFinite, sampleRate > 0 else { return 0 }
        return max(512.0, (sampleRate * 0.025).rounded()) / sampleRate * 1000
    }

    static func isDelayRealizable(mode: RoutingMode, sampleRate: Double, signedDelayMs: Double) -> Bool {
        guard sampleRate.isFinite, sampleRate > 0, signedDelayMs.isFinite, abs(signedDelayMs) <= 3000 else { return false }
        return mode == .p2MutedFanOut || signedDelayMs >= minimumLocalDelayMs(mode: mode, sampleRate: sampleRate)
    }

    static func updatingAlignment(_ config: DualOutputConfig, sampleRate: Double,
                                  baseDelayMs: Double?, manualTrimMs: Double?) -> DualOutputConfig? {
        var next = config
        if let baseDelayMs { next.initialDelayMs = baseDelayMs }
        if let manualTrimMs { next.manualTrimMs = manualTrimMs }
        guard next.initialDelayMs.isFinite, abs(next.initialDelayMs) <= 3000,
              next.manualTrimMs.isFinite, abs(next.manualTrimMs) <= 500,
              isDelayRealizable(mode: next.mode, sampleRate: sampleRate,
                                 signedDelayMs: next.initialDelayMs + next.manualTrimMs) else { return nil }
        return next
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

    /// Total delay includes the P1-B ring. Bypassing the alignment line leaves its fill target intact.
    static func playbackDelayTargets(config: DualOutputConfig, sampleRate: Double,
                                     probeOffsetMs: Double = 0) -> (localMs: Double, homepodMs: Double) {
        if config.zeroDelayLocalPassthrough == true {
            return (minimumLocalDelayMs(mode: config.mode, sampleRate: sampleRate), 0)
        }
        return splitSignedDelay(mode: config.mode,
                                signedDelayMs: config.initialDelayMs + config.manualTrimMs + probeOffsetMs)
    }

    static func probeDelayIsApplied(_ offset: Double, config: DualOutputConfig, ctx: RTContext) -> Bool {
        let target = playbackDelayTargets(config: config, sampleRate: ctx.sampleRate, probeOffsetMs: offset)
        let ringMs = minimumLocalDelayMs(mode: config.mode, sampleRate: ctx.sampleRate)
        let samplesPerMs = ctx.sampleRate / 1000
        func reached(_ line: FractionalDelayLine?, expectedMs: Double) -> Bool {
            guard let line else { return expectedMs == 0 }
            let expected = expectedMs * samplesPerMs
            return abs(line.targetDelaySamples - expected) <= 1 && abs(line.activeDelaySamples - expected) <= 1
        }
        return reached(ctx.delayLineLocal, expectedMs: max(0, target.localMs - ringMs))
            && reached(ctx.delayLineHomePod, expectedMs: target.homepodMs)
    }

    private func applyDelayTargets(cfg: DualOutputConfig, ctx: RTContext, sampleRate: Double) {
        let probeOffset = stateLock.withLock { calibrationProbeOffsetMs }
        let (localMs, hpMs) = Self.playbackDelayTargets(config: cfg, sampleRate: sampleRate, probeOffsetMs: probeOffset)
        let ringMs = Self.minimumLocalDelayMs(mode: cfg.mode, sampleRate: sampleRate)
        ctx.delayLineLocal.setTargetDelaySamples(max(0, localMs - ringMs) * sampleRate / 1000.0)
        ctx.delayLineHomePod?.setTargetDelaySamples(hpMs * sampleRate / 1000.0)
    }

    private func cancelReconnectRetry() {
        reconnectRetryWorkItem?.cancel()
        reconnectRetryWorkItem = nil
    }

    private func scheduleReconnectRetryIfNeeded() {
        cancelReconnectRetry()
        guard sessionCanContinue, currentState != .idle, currentState != .sleeping else { return }
        let session = activeSessionEpoch
        let retryGeneration = pipelineEpoch.current
        reconnectRetryAttempt += 1
        let delaySec = min(10.0, pow(2.0, Double(min(reconnectRetryAttempt, 4))))
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.sessionEpoch.matches(session), self.pipelineEpoch.matches(retryGeneration), self.sessionCanContinue else { return }
            self.reconnectRetryWorkItem = nil
            self.checkForRecovery()
            if !self.routeRevalidationNotified && self.currentState.isWaitingForOutput {
                self.scheduleReconnectRetryIfNeeded()
            }
        }
        reconnectRetryWorkItem = item
        controlQueue.asyncAfter(deadline: .now() + delaySec, execute: item)
    }

    private func checkForRecovery() {
        guard sessionCanContinue, !routeRevalidationNotified else { return }
        if currentState == .waitingForLocalOutput, !routeEpoch.matches(activeRouteEpoch) {
            stopRequested.store(true, ordering: .releasing)
            sessionEpoch.advance()
            stopInternalOnControlQueue()
            onRouteRevalidationRequired?(.defaultOutputChanged)
            return
        }
        stateLock.lock()
        let cfg = config
        stateLock.unlock()
        guard let cfg, HALProber.findLiveOutputDevice(uid: cfg.localUID) != nil else { return }
        // HAL identities may be recycled. Reconfirm the saved physical receiver in the
        // native route picker; do not substitute the first AirPlay device or a name match.
        guard HALProber.allDeviceIDs().contains(where: {
            HALProber.getUInt32($0, selector: kAudioDevicePropertyTransportType).0 == kAudioDeviceTransportTypeAirPlay
                && HALProber.isLiveOutputDevice($0)
        }) else { return }
        routeRevalidationNotified = true
        cancelReconnectRetry()
        onRouteRevalidationRequired?(.receiverReappeared)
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
            if case .log(let msg) = act { onLog?(msg) }
        }
        teardownResources(fadeOut: true, stopMonitor: true, restoreLocalHardware: true)
        stateLock.lock()
        self.config = nil
        self.calibrationProbeOffsetMs = 0.0
        self.calibratedHALOffsetMs = nil
        stateLock.unlock()
        routeRevalidationNotified = false
    }

    private func startPipelineInternal(config requestedConfig: DualOutputConfig, isInitialUserStart: Bool) throws {
        guard sessionCanContinue else { throw DualOutputError.cancelled }
        guard !driverCleanupFailed else { throw DualOutputError.cleanupFailed }
        var config = requestedConfig
        guard !config.homepodUID.isEmpty, !config.localUID.isEmpty, config.homepodUID != config.localUID,
              config.initialDelayMs.isFinite, abs(config.initialDelayMs) <= 3000,
              config.manualTrimMs.isFinite, abs(config.manualTrimMs) <= 500,
              abs(config.initialDelayMs + config.manualTrimMs) <= 3000,
              config.localGain.isFinite, config.localGain >= 0, config.localGain <= 2,
              config.initialLocalVolumeOffset.isFinite else {
            throw DualOutputError.invalidConfiguration("Non-finite parameters, identical outputs or unsupported delay/gain")
        }
        cancelReconnectRetry()
        teardownResources(fadeOut: false, stopMonitor: false, restoreLocalHardware: isInitialUserStart)
        guard !driverCleanupFailed else { throw DualOutputError.cleanupFailed }
        if isInitialUserStart, currentState != .idle {
            _ = mutateStateMachine { $0.handle(.userStop) }
        }
        guard let hpID = HALProber.findLiveOutputDevice(uid: config.homepodUID) else {
            throw DualOutputError.deviceNotFound(config.homepodUID)
        }
        guard let locID = HALProber.findLiveOutputDevice(uid: config.localUID) else {
            throw DualOutputError.deviceNotFound(config.localUID)
        }
        guard HALProber.getUInt32(hpID, selector: kAudioDevicePropertyTransportType).0 == kAudioDeviceTransportTypeAirPlay,
              HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice) == hpID else {
            throw DualOutputError.routeChanged
        }
        stateLock.lock()
        self.config = config
        self.calibrationProbeOffsetMs = 0
        if isInitialUserStart { self.calibratedHALOffsetMs = config.initialCalibratedHALOffsetMs }
        stateLock.unlock()
        self.homepodDeviceID = hpID
        self.localDeviceID = locID
        routeRevalidationNotified = false
        let pipeline = pipelineEpoch.current

        // Capture true pre-session local hardware volume/mute ONCE per user session so
        // disconnect fallback keeps the user's current listening volume (no loud blast!) while
        // final stop restores the original pre-session local hardware volume cleanly.
        if isInitialUserStart {
            self.preSessionLocalUID = config.localUID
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

        let hpSR = HALProber.getFloat64(hpID, selector: kAudioDevicePropertyNominalSampleRate).0 ?? 0
        guard hpSR.isFinite, hpSR > 0, hpSR <= 768_000 else {
            throw DualOutputError.unsupportedFormat("Invalid HomePod nominal sample rate")
        }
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

        // Install listeners before any blocking TCC IPC. Default-route notifications
        // advance routeEpoch on the monitor queue even while the control queue is blocked.
        let monitor = halMonitor ?? HALMonitor { [weak self] event in self?.handleHALEvent(event) }
        self.halMonitor = monitor
        guard monitor.startWatchingRoutes([hpID, locID]) else { throw DualOutputError.monitoringFailed }
        if isInitialUserStart { activeRouteEpoch = routeEpoch.current }
        else if !routeEpoch.matches(activeRouteEpoch) { throw DualOutputError.routeChanged }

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
        let tapSt = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        guard tapSt == noErr, newTapID != kAudioObjectUnknown else {
            if newTapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(newTapID) }
            throw DualOutputError.tapCreationFailed(tapSt)
        }
        self.tapID = newTapID

        let tapFmt = HALProber.getASBD(newTapID, selector: kAudioTapPropertyFormat)
        guard let format = tapFmt, Self.supportsFloatIO(format), format.sampleRate.isFinite,
              format.sampleRate > 0, format.sampleRate <= 768_000 else {
            throw DualOutputError.unsupportedFormat("Process Tap must provide finite native Float32 PCM")
        }
        var locSR = HALProber.getFloat64(locID, selector: kAudioDevicePropertyNominalSampleRate).0 ?? 0
        guard locSR.isFinite, locSR > 0, locSR <= 768_000 else {
            throw DualOutputError.unsupportedFormat("Invalid local nominal sample rate")
        }
        // In decoupled ring mode, consumer runs directly on `locID` while producer runs at `tapFmt.sampleRate`.
        // Align `locID` nominal sample rate to `tapSR` if mismatched (saving original rate to restore on stop).
        var preCoercionAlignment: Double?
        if config.mode == .p1DecoupledRing, let tapSR = tapFmt?.sampleRate, tapSR > 0, abs(locSR - tapSR) > 1.0 {
            let defaults = (out: hpID, sysOut: AudioObjectID(kAudioObjectUnknown), input: AudioObjectID(kAudioObjectUnknown))
            preCoercionAlignment = Self.computeAutoAlignment(mode: config.mode,
                homepod: HALProber.probeDevice(hpID, defaults: defaults),
                local: HALProber.probeDevice(locID, defaults: defaults), manualTrimMs: config.manualTrimMs).baseDelayMs
            let srSt = HALProber.setNominalSampleRate(locID, rate: tapSR)
            if srSt == noErr {
                if self.preSessionLocalSampleRate == nil {
                    self.preSessionLocalDeviceID = locID
                    self.preSessionLocalSampleRate = locSR
                }
                self.modifiedLocalSampleRate = tapSR
                let deadline = ProcessInfo.processInfo.systemUptime + 0.5
                repeat {
                    guard sessionCanContinue else { throw DualOutputError.cancelled }
                    locSR = HALProber.getFloat64(locID, selector: kAudioDevicePropertyNominalSampleRate).0 ?? 0
                    if locSR.isFinite, abs(locSR - tapSR) <= 1 { break }
                    Thread.sleep(forTimeInterval: 0.01)
                } while ProcessInfo.processInfo.systemUptime < deadline
                guard locSR.isFinite, abs(locSR - tapSR) <= 1 else {
                    throw DualOutputError.unsupportedFormat("Local sample-rate change did not settle before its deadline")
                }
                onLog?("Aligned local output sample rate \(Int(preSessionLocalSampleRate ?? 0))Hz -> \(Int(locSR))Hz to match tap stream")
            } else {
                onLog?("WARNING: Local sample rate (\(Int(locSR))Hz) differs from tap (\(Int(tapSR))Hz) and could not be aligned (\(HALProber.statusString(srSt)))")
            }
        }

        if config.mode == .p1DecoupledRing {
            guard locSR.isFinite, abs(locSR - format.sampleRate) <= 1 else {
                throw DualOutputError.unsupportedFormat("The decoupled clocks require matching nominal sample rates")
            }
            let formats = HALProber.probeStreams(locID, scope: kAudioDevicePropertyScopeOutput).compactMap(\.virtualFormat)
            guard !formats.isEmpty, formats.allSatisfy(Self.supportsFloatIO) else {
                throw DualOutputError.unsupportedFormat("Local HAL callback must provide native Float32 PCM")
            }
        }
        // The ring may have changed the local sample rate. Validate stored acoustic/trim
        // context against that actual format before constructing any realtime DSP state.
        var calibrationInvalidated = false
        if config.initialCalibrationContext != nil || config.initialCalibratedHALOffsetMs != nil {
            let matches: Bool
            if let stored = config.initialCalibrationContext {
                let current = CalibrationProfileContext(
                    receiverIdentity: stored.receiverIdentity, homePodUID: config.homepodUID,
                    localUID: config.localUID, mode: config.mode,
                    homePodSampleRate: HALProber.getFloat64(hpID, selector: kAudioDevicePropertyNominalSampleRate).0 ?? 0,
                    localSampleRate: HALProber.getFloat64(locID, selector: kAudioDevicePropertyNominalSampleRate).0 ?? 0,
                    homePodChannels: HALProber.channelCounts(hpID, scope: kAudioDevicePropertyScopeOutput).total,
                    localChannels: HALProber.channelCounts(locID, scope: kAudioDevicePropertyScopeOutput).total,
                    homePodBufferFrames: HALProber.getUInt32(hpID, selector: kAudioDevicePropertyBufferFrameSize).0 ?? 0,
                    localBufferFrames: HALProber.getUInt32(locID, selector: kAudioDevicePropertyBufferFrameSize).0 ?? 0)
                matches = stored.isValid && stored == current
            } else { matches = false }
            if !matches || config.initialCalibratedHALOffsetMs?.isFinite == false {
                config.initialCalibratedHALOffsetMs = nil
                config.initialCalibrationContext = nil
                config.manualTrimMs = 0
                calibrationInvalidated = true
                let defaults = (out: hpID, sysOut: AudioObjectID(kAudioObjectUnknown), input: AudioObjectID(kAudioObjectUnknown))
                config.initialDelayMs = Self.computeAutoAlignment(mode: config.mode,
                    homepod: HALProber.probeDevice(hpID, defaults: defaults),
                    local: HALProber.probeDevice(locID, defaults: defaults), manualTrimMs: config.manualTrimMs).baseDelayMs
                onCalibrationInvalidated?("startupFormatOrIdentityChanged")
            }
        }
        if let previous = preCoercionAlignment, !calibrationInvalidated {
            let defaults = (out: hpID, sysOut: AudioObjectID(kAudioObjectUnknown), input: AudioObjectID(kAudioObjectUnknown))
            let fresh = Self.computeAutoAlignment(mode: config.mode,
                homepod: HALProber.probeDevice(hpID, defaults: defaults),
                local: HALProber.probeDevice(locID, defaults: defaults), manualTrimMs: config.manualTrimMs).baseDelayMs
            config.initialDelayMs += fresh - previous
        }
        guard config.initialDelayMs.isFinite, abs(config.initialDelayMs + config.manualTrimMs) <= 3000 else {
            throw DualOutputError.invalidConfiguration("The live format requires an unsupported delay")
        }
        stateLock.lock()
        self.config = config
        if isInitialUserStart || calibrationInvalidated { self.calibratedHALOffsetMs = config.initialCalibratedHALOffsetMs }
        stateLock.unlock()
        guard sessionCanContinue else { throw DualOutputError.cancelled }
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
            if newAggID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(newAggID) }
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
        guard activeSR.isFinite, activeSR > 0, activeSR <= 768_000 else {
            throw DualOutputError.unsupportedFormat("Invalid active sample rate")
        }
        if config.mode != .p1DecoupledRing {
            let formats = HALProber.probeStreams(newAggID, scope: kAudioDevicePropertyScopeOutput).compactMap(\.virtualFormat)
            guard !formats.isEmpty, formats.allSatisfy(Self.supportsFloatIO) else {
                throw DualOutputError.unsupportedFormat("Aggregate callback must provide native Float32 PCM")
            }
        }
        stateLock.lock()
        self.sampleRate = activeSR
        stateLock.unlock()

        let localLayout = HALProber.channelCounts(locID, scope: kAudioDevicePropertyScopeOutput).buffers
        let homepodLayout = HALProber.channelCounts(hpID, scope: kAudioDevicePropertyScopeOutput).buffers
        guard Self.supportsOutputLayout(localLayout), Self.supportsOutputLayout(homepodLayout) else {
            throw DualOutputError.unsupportedFormat("Only mono [1], stereo [2], or planar stereo [1,1] outputs are supported")
        }
        // Compute dynamic P2 buffer spans (works for interleaved [2,2] AND non-interleaved [1,1,2] interfaces!)
        var p2LocalStart = 0
        var p2LocalCount = 1
        var p2HPStart = 1
        var p2HPCount = 1
        if config.mode == .p2MutedFanOut {
            let locBufCount = localLayout.count
            let hpBufCount = homepodLayout.count
            let aggregateLayout = HALProber.channelCounts(newAggID, scope: kAudioDevicePropertyScopeOutput).buffers
            let outBufCount = aggregateLayout.count
            let expected = locBufCount + hpBufCount
            guard aggregateLayout == localLayout + homepodLayout else {
                throw DualOutputError.invalidAggregateLayout(expectedBuffers: expected, actualBuffers: outBufCount)
            }
            p2LocalStart = 0
            p2LocalCount = locBufCount
            p2HPStart = locBufCount
            p2HPCount = hpBufCount
        }

        guard let aggregateFrames = HALProber.getUInt32(newAggID, selector: kAudioDevicePropertyBufferFrameSize).0,
              let localFrames = HALProber.getUInt32(locID, selector: kAudioDevicePropertyBufferFrameSize).0,
              (1...8192).contains(aggregateFrames), (1...8192).contains(localFrames) else {
            throw DualOutputError.unsupportedFormat("HAL callback frame counts must be known and within the 8192-frame scratch capacity")
        }
        let producerFrames = Int(aggregateFrames)
        let consumerFrames = config.mode == .p1DecoupledRing ? Int(localFrames) : Int(aggregateFrames)
        if config.mode == .p1DecoupledRing,
           !Self.supportsRingCallbackBudget(sampleRate: activeSR, producerFrames: producerFrames, consumerFrames: consumerFrames) {
            throw DualOutputError.unsupportedFormat("Producer + consumer callback frames + 8-frame interpolation margin exceed the fixed 25 ms ring budget")
        }
        if config.mode == .p1SingleAggregate {
            let aggregateLayout = HALProber.channelCounts(newAggID, scope: kAudioDevicePropertyScopeOutput).buffers
            guard aggregateLayout == localLayout else {
                throw DualOutputError.unsupportedFormat("Aggregate output layout does not match the selected local mono/stereo output")
            }
        }
        guard Self.updatingAlignment(config, sampleRate: activeSR,
                                     baseDelayMs: nil, manualTrimMs: nil) != nil else {
            throw DualOutputError.invalidConfiguration("Effective delay is outside this route's realizable range")
        }
        // 3. Allocate RTContext (pre-allocated delay lines, ring buffer, gain smoothers, separate per-thread scratch)
        let (localDelayMs, hpDelayMs) = Self.playbackDelayTargets(config: config, sampleRate: activeSR)
        let ctx = RTContext(
            sampleRate: activeSR,
            initialLocalDelayFrames: localDelayMs * activeSR / 1000.0,
            initialHomePodDelayFrames: hpDelayMs * activeSR / 1000.0,
            localGain: config.localGain,
            localMuted: config.localMuted,
            useDecoupledRing: config.mode == .p1DecoupledRing,
            useP2: config.mode == .p2MutedFanOut,
            p2LocalBufferStart: p2LocalStart,
            p2LocalBufferCount: p2LocalCount,
            p2HomePodBufferStart: p2HPStart,
            p2HomePodBufferCount: p2HPCount,
            producerFrameLimit: producerFrames,
            consumerFrameLimit: consumerFrames
        )
        stateLock.lock()
        self.rtContext = ctx
        stateLock.unlock()

        // 4. Start VolumeFollower (tracks HomePod & Mac volumes; proven pre-volume/pre-mute tap -> zero vol²
        //    and supports both synchronized master/keyboard volume AND independent HomePod / Mac volume & mute!)
        let volumeRoute = activeRouteEpoch
        let vf = VolumeFollower(
            primaryDeviceID: hpID,
            localDeviceID: locID,
            mirrorHardwareVolumeToLocal: config.followSystemVolume && !role.preserveLocalVolumeOnStart,
            initialBalanceOffset: config.initialLocalVolumeOffset,
            isPrimaryRouteCurrent: { [weak self] in self?.routeEpoch.matches(volumeRoute) == true }
        )
        vf.onExternalVolumeChange = { [weak self] change in
            guard let self, self.role == .menuOutput, self.pipelineEpoch.matches(pipeline),
                  self.routeEpoch.matches(volumeRoute) else { return }
            self.onExternalVolumeChange?(change)
        }
        vf.onLocalOnlyMuteLost = { [weak self] in
            guard let self else { return }
            self.controlQueue.async {
                guard self.pipelineEpoch.matches(pipeline), self.sessionCanContinue,
                      self.routeEpoch.matches(volumeRoute) else { return }
                let currentFollower = self.stateLock.withLock { self.volumeFollower }
                guard currentFollower?.currentSnapshot().primarySilencedForLocalOnly == true else { return }
                let actions = self.mutateStateMachine { $0.handle(.pipelineFailed(DualOutputError.homePodMuteUnavailable.description)) }
                self.executeActions(actions)
            }
        }
        vf.onPrimaryMuteRestoreSkipped = { [weak self] in
            self?.onLog?("HomePod changed or disconnected before its mute could be restored")
        }
        vf.onDetailedVolumeChanged = { [weak self] snap in
            guard let self, self.pipelineEpoch.matches(pipeline) else { return }
            self.stateLock.lock()
            guard self.pipelineEpoch.matches(pipeline) else { self.stateLock.unlock(); return }
            let wasCalibrating = self.stateMachine.state == .calibrating && self.lastVolumeSnapshot != snap
            self.lastVolumeSnapshot = snap
            self.config?.initialLocalVolumeOffset = snap.balanceOffset
            let userMuted = self.config?.localMuted ?? false
            let liveCtx = self.rtContext
            self.stateLock.unlock()
            if wasCalibrating { self.cancelAcousticCalibration() }
            liveCtx?.localGainSmoother.setMuted(self.role.mutesLocal(snap, softwareMuted: userMuted))
            liveCtx?.homepodGainSmoother?.setMuted(snap.primaryMuted || snap.primarySilencedForLocalOnly)
            self.onVolumeChanged?(snap)
        }
        stateLock.lock()
        self.volumeFollower = vf
        stateLock.unlock()

        // 5. Create & Start IOProcs (NOTE: macOS 27.2 may block here awaiting TCC System Audio Recording approval!)
        emitState(.ioProcCreating)
        let clientPtr = Unmanaged.passUnretained(ctx).toOpaque()

        switch config.mode {
        case .p1SingleAggregate:
            var procID: AudioDeviceIOProcID?
            let cSt = AudioDeviceCreateIOProcID(newAggID, p1SingleAggregateIOProc, clientPtr, &procID)
            self.tapIOProcID = procID
            guard cSt == noErr, let validProc = procID else {
                throw DualOutputError.ioProcCreationFailed(cSt)
            }
            self.tapIOProcID = validProc
            try verifySelectedRoute(config: config, homepodID: hpID, localID: locID)
            try startVolumeFollower(vf, config: config)
            let sSt = AudioDeviceStart(newAggID, validProc)
            guard sSt == noErr else { throw DualOutputError.deviceStartFailed(sSt) }

        case .p1DecoupledRing:
            var prodProc: AudioDeviceIOProcID?
            let c1 = AudioDeviceCreateIOProcID(newAggID, p1RingProducerIOProc, clientPtr, &prodProc)
            self.tapIOProcID = prodProc
            guard c1 == noErr, let validProd = prodProc else {
                throw DualOutputError.ioProcCreationFailed(c1)
            }
            self.tapIOProcID = validProd
            if !sessionCanContinue { throw DualOutputError.cancelled }

            var consProc: AudioDeviceIOProcID?
            let c2 = AudioDeviceCreateIOProcID(locID, p1RingConsumerIOProc, clientPtr, &consProc)
            self.localIOProcID = consProc
            guard c2 == noErr, let validCons = consProc else {
                throw DualOutputError.ioProcCreationFailed(c2)
            }
            self.localIOProcID = validCons
            if !sessionCanContinue { throw DualOutputError.cancelled }

            try verifySelectedRoute(config: config, homepodID: hpID, localID: locID)
            try startVolumeFollower(vf, config: config)
            let s1 = AudioDeviceStart(newAggID, validProd)
            guard s1 == noErr else { throw DualOutputError.deviceStartFailed(s1) }
            try verifySelectedRoute(config: config, homepodID: hpID, localID: locID)
            let s2 = AudioDeviceStart(locID, validCons)
            guard s2 == noErr else { throw DualOutputError.deviceStartFailed(s2) }

        case .p2MutedFanOut:
            var procID: AudioDeviceIOProcID?
            let cSt = AudioDeviceCreateIOProcID(newAggID, p2MutedFanOutIOProc, clientPtr, &procID)
            self.tapIOProcID = procID
            guard cSt == noErr, let validProc = procID else {
                throw DualOutputError.ioProcCreationFailed(cSt)
            }
            self.tapIOProcID = validProc
            try verifySelectedRoute(config: config, homepodID: hpID, localID: locID)
            try startVolumeFollower(vf, config: config)
            let sSt = AudioDeviceStart(newAggID, validProc)
            guard sSt == noErr else { throw DualOutputError.deviceStartFailed(sSt) }
        }

        try verifySelectedRoute(config: config, homepodID: hpID, localID: locID)
        // Refresh format baselines after startup; queued unchanged notifications do not restart it.
        cachedHomePodFormat = OutputFormatSignature.read(hpID)
        cachedLocalFormat = OutputFormatSignature.read(locID)
        self.reconnectRetryAttempt = 0

        onBaseDelayChanged?(config.initialDelayMs, "Dual-output pipeline started")
        let startedActions = mutateStateMachine { $0.handle(.pipelineStarted) }
        executeActions(startedActions)
    }

    private func startVolumeFollower(_ follower: VolumeFollower, config: DualOutputConfig) throws {
        try follower.start(silencingPrimary: config.zeroDelayLocalPassthrough == true).get()
        // Capture the live balance before following subsequent volume keys. Starting a
        // bridge must never copy a speaker's volume or unmute newly selected headphones.
        if role == .additionalSpeakers {
            let snapshot = follower.currentSnapshot()
            if snapshot.primaryAvailable { follower.applyGroupChange(.rebase(primary: snapshot.primaryVolume)) }
        } else if role.preserveLocalVolumeOnStart && config.followSystemVolume {
            follower.setMirrorEnabled(true)
        }
    }

    private func reconcileAdaptiveHomePodStreamLatencyIfActive() {
        if pendingLatencyReconcile {
            pendingLatencyReconcile = false
            refreshAlignmentFromHAL(preserveAcousticOffset: true)
            return
        }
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
            guard let validated = Self.updatingAlignment(nextCfg, sampleRate: curSR,
                baseDelayMs: rawNext, manualTrimMs: nil) else {
                failAlignment("HomePod latency adaptation requires an unrealizable delay")
                return
            }
            nextCfg = validated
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
        if event.selectors.contains(kAudioHardwarePropertyDefaultOutputDevice)
            || event.source == "System:DefaultOutputChanged" { routeEpoch.advance() }
        let session = sessionEpoch.current
        controlQueue.async { [weak self] in
            guard let self, self.sessionEpoch.matches(session), self.sessionCanContinue else { return }
            self.stateLock.lock()
            let curState = self.stateMachine.state
            let cfg = self.config
            let curSR = self.sampleRate
            let ctx = self.rtContext
            self.stateLock.unlock()
            if self.reportCallbackFaultIfNeeded(ctx, pipeline: self.pipelineEpoch.current) != nil { return }
            guard curState != .idle, curState != .sleeping, let cfg else { return }
            self.onLog?("HAL event: \(event.source) \(event.selector) -> \(event.detail)")

            if case .error = curState { return }
            if curState.isWaitingForOutput {
                self.checkForRecovery()
                return
            }
            let hpID = HALProber.findLiveOutputDevice(uid: cfg.homepodUID)
            let localID = HALProber.findLiveOutputDevice(uid: cfg.localUID)
            let defaultID = HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice)
            let defaultChanged = event.selectors.contains(kAudioHardwarePropertyDefaultOutputDevice)
                || event.source == "System:DefaultOutputChanged"

            // Respect an external route selection, including generic AirPlay UID reuse.
            // Do not restore the old route or keep a stale device-scoped bridge running.
            if hpID != nil && defaultChanged {
                self.invalidateCalibration("defaultOutputChanged")
                self.stopRequested.store(true, ordering: .releasing)
                self.sessionEpoch.advance()
                self.stopInternalOnControlQueue()
                self.onRouteRevalidationRequired?(.defaultOutputChanged)
                return
            }
            if hpID == nil {
                self.invalidateCalibration("receiverDisconnected")
                self.routeRevalidationNotified = false
                self.cancelReconnectRetry()
                let actions = self.mutateStateMachine { $0.handle(.homepodDisconnected) }
                self.executeActions(actions)
                self.scheduleReconnectRetryIfNeeded()
                return
            }
            guard defaultID == hpID else {
                self.invalidateCalibration("defaultOutputChanged")
                self.stopRequested.store(true, ordering: .releasing)
                self.sessionEpoch.advance()
                self.stopInternalOnControlQueue()
                self.onRouteRevalidationRequired?(.defaultOutputChanged)
                return
            }
            if localID == nil {
                self.invalidateCalibration("localDeviceDisconnected")
                self.routeRevalidationNotified = false
                let actions = self.mutateStateMachine { $0.handle(.localDeviceDisconnected) }
                self.executeActions(actions)
                self.scheduleReconnectRetryIfNeeded()
                return
            }

            let formatSelectors: Set<AudioObjectPropertySelector> = [
                kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyBufferFrameSize,
                kAudioDevicePropertyStreams, kAudioDevicePropertyStreamConfiguration,
                kAudioStreamPropertyVirtualFormat, kAudioStreamPropertyPhysicalFormat,
                kAudioDevicePropertyClockDomain,
            ]
            if event.source == "Monitor:RegistrationFailed" {
                self.onLog?("HAL registration failed; stopping the unmonitored bridge")
                let actions = self.mutateStateMachine { $0.handle(.pipelineFailed("HAL listener registration failed")) }
                self.executeActions(actions)
                return
            }
            if event.selectors.contains(where: { formatSelectors.contains($0) }), let hpID, let localID {
                let hpFormat = OutputFormatSignature.read(hpID)
                let localFormat = OutputFormatSignature.read(localID)
                guard hpFormat != self.cachedHomePodFormat || localFormat != self.cachedLocalFormat else { return }
                self.invalidateCalibration("outputFormatChanged")
                guard self.refreshAlignmentFromHAL(preserveAcousticOffset: false) else { return }
                let rate = HALProber.getFloat64(hpID, selector: kAudioDevicePropertyNominalSampleRate).0 ?? curSR
                let actions = self.mutateStateMachine { $0.handle(.sampleRateChanged(newRate: rate)) }
                self.executeActions(actions)
                return
            }
            let latencySelectors: Set<AudioObjectPropertySelector> = [
                kAudioDevicePropertyLatency, kAudioDevicePropertySafetyOffset,
                kAudioStreamPropertyLatency, kAudioStreamPropertyIsActive,
            ]
            if event.selectors.contains(where: { latencySelectors.contains($0) }) {
                if curState == .calibrating {
                    self.pendingLatencyReconcile = true
                    if let baseline = self.measurementLatency, let hpID, let localID,
                       Self.calibrationLatencySignature(homepod: hpID, local: localID) != baseline {
                        self.cancelAcousticCalibration()
                    }
                } else {
                    self.refreshAlignmentFromHAL(preserveAcousticOffset: true)
                }
            }
        }
    }

    @discardableResult
    private func refreshAlignmentFromHAL(preserveAcousticOffset: Bool, resetManualTrim: Bool = false) -> Bool {
        stateLock.lock()
        let cfg = config
        let acousticOffset = preserveAcousticOffset ? calibratedHALOffsetMs : nil
        let ctx = rtContext
        let sr = sampleRate
        stateLock.unlock()
        guard let cfg, let hpID = HALProber.findLiveOutputDevice(uid: cfg.homepodUID),
              let localID = HALProber.findLiveOutputDevice(uid: cfg.localUID),
              (try? verifySelectedRoute(config: cfg, homepodID: hpID, localID: localID)) != nil else { return false }
        let defaults = (out: hpID, sysOut: AudioObjectID(kAudioObjectUnknown), input: AudioObjectID(kAudioObjectUnknown))
        let hp = HALProber.probeDevice(hpID, defaults: defaults)
        let local = HALProber.probeDevice(localID, defaults: defaults)
        guard hp.nominalSampleRate.isFinite, hp.nominalSampleRate > 0,
              local.nominalSampleRate.isFinite, local.nominalSampleRate > 0 else { return false }
        let base = Self.computeAutoAlignment(mode: cfg.mode, homepod: hp, local: local, manualTrimMs: cfg.manualTrimMs).baseDelayMs
        guard var updated = Self.updatingAlignment(cfg, sampleRate: sr,
                baseDelayMs: base + (acousticOffset ?? 0), manualTrimMs: resetManualTrim ? 0 : nil) else {
            if !resetManualTrim { failAlignment("The updated HAL timing requires an unrealizable delay") }
            return false
        }
        guard (try? verifySelectedRoute(config: cfg, homepodID: hpID, localID: localID)) != nil else { return false }
        stateLock.lock()
        if resetManualTrim {
            calibratedHALOffsetMs = nil
            calibrationProbeOffsetMs = 0
            updated.initialCalibratedHALOffsetMs = nil
            updated.initialCalibrationContext = nil
            // A volume callback may have updated the balance during the HAL reads.
            updated.initialLocalVolumeOffset = self.config?.initialLocalVolumeOffset ?? updated.initialLocalVolumeOffset
            self.config = updated
        } else {
            self.config?.initialDelayMs = updated.initialDelayMs
        }
        cachedHomePodSR = hp.nominalSampleRate
        cachedHomePodStreamLat = hp.primaryOutputStreamLatency ?? 0
        stateLock.unlock()
        if let ctx { applyDelayTargets(cfg: updated, ctx: ctx, sampleRate: sr) }
        onBaseDelayChanged?(updated.initialDelayMs, resetManualTrim ? "Auto HAL alignment reset" : "HAL output timing changed")
        return true
    }

    /// Stop the bridge while preserving native HomePod output when synchronization cannot be
    /// represented. Keeping the previous delay would falsely advertise synchronized playback.
    private func failAlignment(_ reason: String) {
        cancelReconnectRetry()
        invalidateCalibration("unrealizableAlignment")
        let actions = mutateStateMachine { $0.handle(.pipelineFailed(reason)) }
        executeActions(actions)
    }

    static func mayUseLocalFallback(currentID: AudioDeviceID, currentUID: String?, localID: AudioDeviceID,
                                    selectedHomePodID: AudioDeviceID, selectedHomePodUID: String) -> Bool {
        if currentID == kAudioObjectUnknown || currentID == localID { return true }
        // A dead HomePod can remain the default while its UID property is temporarily unreadable.
        // A readable different UID on the same numeric ID indicates object-ID reuse, not ownership.
        return currentID == selectedHomePodID && (currentUID == nil || currentUID == selectedHomePodUID)
    }

    private func switchToLocalFallbackIfOwned(localUID: String) {
        guard role.allowsLocalFallback, sessionCanContinue else { return }
        stateLock.lock()
        let selectedUID = config?.homepodUID
        stateLock.unlock()
        guard let selectedUID, let localID = HALProber.findLiveOutputDevice(uid: localUID) else { return }
        let observedRoute = routeEpoch.current
        let current = HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice)
        let currentUID = HALProber.getString(current, selector: kAudioDevicePropertyDeviceUID).0
        guard Self.mayUseLocalFallback(currentID: current, currentUID: currentUID, localID: localID,
                                      selectedHomePodID: homepodDeviceID, selectedHomePodUID: selectedUID),
              sessionCanContinue, routeEpoch.matches(observedRoute),
              HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice) == current else {
            onLog?("Preserved externally selected output instead of applying local fallback")
            return
        }
        if current != localID {
            let status = HALProber.setDefaultOutputDevice(localID)
            onLog?("Local fallback route result: \(HALProber.statusString(status))")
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
                switchToLocalFallbackIfOwned(localUID: locUID)
            case .restoreDefaultOutput:
                // HAL UID equality cannot prove a physical receiver after a disconnect.
                // Re-confirm through the caller's native picker instead of forcing an old UID.
                if sessionCanContinue, !routeRevalidationNotified {
                    routeRevalidationNotified = true
                    onRouteRevalidationRequired?(.receiverReappeared)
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
                        guard sessionCanContinue else { return }
                        if case DualOutputError.routeChanged = error {
                            stopRequested.store(true, ordering: .releasing)
                            sessionEpoch.advance()
                            stopInternalOnControlQueue()
                            onRouteRevalidationRequired?(.defaultOutputChanged)
                            return
                        }
                        let failActions = mutateStateMachine { $0.handle(.pipelineFailed("\(error)")) }
                        for fa in failActions {
                            switch fa {
                            case .switchDefaultOutputToLocalFallback(let fbLocUID):
                                switchToLocalFallbackIfOwned(localUID: fbLocUID)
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
                        guard sessionCanContinue else { return }
                        if case DualOutputError.routeChanged = error {
                            stopRequested.store(true, ordering: .releasing)
                            sessionEpoch.advance()
                            stopInternalOnControlQueue()
                            onRouteRevalidationRequired?(.defaultOutputChanged)
                            return
                        }
                        if HALProber.findLiveOutputDevice(uid: cfg.homepodUID) == nil {
                            let discActions = mutateStateMachine { $0.handle(.homepodDisconnected) }
                            executeActions(discActions)
                        } else {
                            emitState(.pipelineFailed("\(error)"))
                        }
                    }
                }
            case .runAcousticCalibration:
                // Recompute HAL alignment after a format restart; this never opens the microphone.
                stateLock.lock()
                let curCfg = self.config
                let calOffset = self.calibratedHALOffsetMs
                let sr = self.sampleRate
                stateLock.unlock()
                guard let cfg = curCfg,
                      let hpID = HALProber.findLiveOutputDevice(uid: cfg.homepodUID),
                      let locID = HALProber.findLiveOutputDevice(uid: cfg.localUID) else {
                    failAlignment("Output identity or timing unavailable during HAL realignment")
                    return
                }
                let defaults = (out: hpID, sysOut: AudioObjectID(kAudioObjectUnknown), input: AudioObjectID(kAudioObjectUnknown))
                let hpInfo = HALProber.probeDevice(hpID, defaults: defaults)
                let locInfo = HALProber.probeDevice(locID, defaults: defaults)
                let halBase = Self.computeAutoAlignment(mode: cfg.mode, homepod: hpInfo,
                                                        local: locInfo, manualTrimMs: cfg.manualTrimMs).baseDelayMs
                guard let next = Self.updatingAlignment(cfg, sampleRate: sr,
                        baseDelayMs: halBase + (calOffset ?? 0), manualTrimMs: nil) else {
                    failAlignment("HAL realignment requires an unrealizable delay")
                    return
                }
                onLog?(String(format: "Post-reconnect HAL alignment refreshed (base=%.2f ms, trim=%+.2f ms)",
                               next.initialDelayMs, next.manualTrimMs))
                let calActions = mutateStateMachine { $0.handle(.calibrationFinished(offsetMs: next.initialDelayMs)) }
                executeActions(calActions)
            case .applyCalibratedDelayMs(let offsetMs):
                stateLock.lock()
                let previous = self.config
                let ctx = self.rtContext
                let sr = self.sampleRate
                stateLock.unlock()
                guard let previous, let cfg = Self.updatingAlignment(previous, sampleRate: sr,
                        baseDelayMs: offsetMs, manualTrimMs: nil) else {
                    failAlignment("Calibrated delay is no longer realizable by this route")
                    return
                }
                stateLock.lock()
                self.config = cfg
                stateLock.unlock()
                if let ctx { applyDelayTargets(cfg: cfg, ctx: ctx, sampleRate: sr) }
                onBaseDelayChanged?(offsetMs, String(format: "Applied calibrated base delay %.2f ms", offsetMs))
            case .notifyTCCRequired:
                onLog?("System Audio Recording permission required (open Privacy & Security > System Audio Recording)")
            case .log(let msg):
                onLog?(msg)
            }
        }
    }

    private func teardownResources(fadeOut: Bool, stopMonitor: Bool = false, restoreLocalHardware: Bool = false) {
        pipelineEpoch.advance()
        calibrationEpoch.advance()
        calibrationCancellation.advance()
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
            if let monitor = halMonitor, !monitor.stop() {
                driverCleanupFailed = true
                onLog?("HAL listener cleanup remains pending; this session did not stop cleanly")
            }
            halMonitor = nil
        }

        liveCtx?.active.store(false, ordering: .releasing)
        var localDestroyed = true
        var tapProcDestroyed = true
        if let proc = localIOProcID, localDeviceID != kAudioObjectUnknown {
            localDestroyed = destroyIOProc(device: localDeviceID, proc: proc)
            localIOProcID = nil
        }
        if let proc = tapIOProcID, tapAggregateID != kAudioObjectUnknown {
            tapProcDestroyed = destroyIOProc(device: tapAggregateID, proc: proc)
            tapIOProcID = nil
        }
        if tapAggregateID != kAudioObjectUnknown {
            let status = AudioHardwareDestroyAggregateDevice(tapAggregateID)
            if status == noErr || status == kAudioHardwareBadObjectError || status == kAudioHardwareBadDeviceError {
                tapProcDestroyed = true
            } else {
                driverCleanupFailed = true
                onLog?("Aggregate cleanup failed: \(HALProber.statusString(status)); restart AirSync before reuse")
            }
            tapAggregateID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            let status = AudioHardwareDestroyProcessTap(tapID)
            if status != noErr && status != kAudioHardwareBadObjectError {
                driverCleanupFailed = true
                onLog?("Process Tap cleanup failed: \(HALProber.statusString(status)); restart AirSync before reuse")
            }
            tapID = kAudioObjectUnknown
        }
        if (!localDestroyed || !tapProcDestroyed), let liveCtx {
            // HAL still owns an unretained clientData pointer. Releasing this context would
            // cause a use-after-free. Quarantine it until process exit, disable callbacks,
            // and fail closed on further starts; ordinary successful teardown never retains it.
            _ = Unmanaged.passRetained(liveCtx)
            driverCleanupFailed = true
            onLog?("Audio IOProc cleanup failed; inactive callback context retained for safety. Restart AirSync.")
        }

        stateLock.lock()
        let vf = volumeFollower
        volumeFollower = nil
        lastVolumeSnapshot = nil
        rtContext = nil
        stateLock.unlock()

        if let vf, !vf.stop(restoreLocalHardware: false) {
            driverCleanupFailed = true
            onLog?("Volume cleanup failed. Check HomePod mute and restart AirSync before starting another session.")
        }

        if restoreLocalHardware {
            let liveLocalID = preSessionLocalUID.flatMap { HALProber.findLiveOutputDevice(uid: $0) }
            if shouldRestorePreSessionLocalVolume, let liveLocalID {
                VolumeFollower.restoreHardwareState(liveLocalID, volume: preSessionLocalVolume, muted: preSessionLocalMuted)
            }
            if let original = preSessionLocalSampleRate, let changed = modifiedLocalSampleRate, let liveLocalID,
               let current = HALProber.getFloat64(liveLocalID, selector: kAudioDevicePropertyNominalSampleRate).0,
               abs(current - changed) <= 1 {
                _ = HALProber.setNominalSampleRate(liveLocalID, rate: original)
            }
            shouldRestorePreSessionLocalVolume = false
            preSessionLocalDeviceID = kAudioObjectUnknown
            preSessionLocalUID = nil
            preSessionLocalVolume = nil
            preSessionLocalMuted = nil
            preSessionLocalSampleRate = nil
            modifiedLocalSampleRate = nil
        }
    }

    private static func calibrationLatencySignature(homepod: AudioDeviceID, local: AudioDeviceID) -> [UInt32?] {
        [homepod, local].flatMap { device in
            let streams = HALProber.probeStreams(device, scope: kAudioDevicePropertyScopeOutput)
            let latency: [UInt32?] = [
                HALProber.getUInt32(device, selector: kAudioDevicePropertyLatency, scope: kAudioDevicePropertyScopeOutput).0,
                HALProber.getUInt32(device, selector: kAudioDevicePropertySafetyOffset, scope: kAudioDevicePropertyScopeOutput).0,
                HALProber.primaryOutputStreamLatency(from: streams),
            ]
            return latency + streams.map { $0.isActive.map { $0 ? 1 : 0 } }
        }
    }

    private func destroyIOProc(device: AudioDeviceID, proc: AudioDeviceIOProcID) -> Bool {
        var lastStatus: OSStatus = noErr
        for attempt in 0..<3 {
            _ = AudioDeviceStop(device, proc)
            lastStatus = AudioDeviceDestroyIOProcID(device, proc)
            if lastStatus == noErr || lastStatus == kAudioHardwareBadObjectError || lastStatus == kAudioHardwareBadDeviceError {
                return true
            }
            if attempt < 2 { Thread.sleep(forTimeInterval: 0.005) }
        }
        onLog?("IOProc cleanup failed: \(HALProber.statusString(lastStatus))")
        return false
    }

    private func verifySelectedRoute(config: DualOutputConfig, homepodID: AudioDeviceID, localID: AudioDeviceID) throws {
        guard sessionCanContinue else { throw DualOutputError.cancelled }
        guard routeEpoch.matches(activeRouteEpoch),
              HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice) == homepodID,
              HALProber.getString(homepodID, selector: kAudioDevicePropertyDeviceUID).0 == config.homepodUID,
              HALProber.getString(localID, selector: kAudioDevicePropertyDeviceUID).0 == config.localUID,
              HALProber.isLiveOutputDevice(homepodID), HALProber.isLiveOutputDevice(localID) else {
            throw DualOutputError.routeChanged
        }
    }

    static func supportsFloatIO(_ format: ASBDInfo) -> Bool {
        format.formatID == "lpcm" && format.isFloat && format.bitsPerChannel == 32
            && format.channelsPerFrame > 0 && (format.formatFlags & kAudioFormatFlagIsBigEndian) == 0
            && format.framesPerPacket == 1
            && format.bytesPerFrame == (format.isNonInterleaved ? 4 : 4 * format.channelsPerFrame)
    }
}
