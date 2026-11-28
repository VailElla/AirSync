import Foundation
import Synchronization

/// Pre-allocated, real-time safe stereo fractional delay line with click-free delay updates.
///
/// - Uses 4-point Catmull-Rom cubic Hermite interpolation for sub-sample accuracy (< 0.02 ms).
/// - Small delay changes (<= `slewThresholdSamples`, default 96 frames = 2 ms @ 48 kHz) slew
///   smoothly at <= `maxSlewPerSample` (imperceptible pitch shift).
/// - Larger delay changes (e.g., recalibration or manual jump) use a click-free crossfade
///   (`crossfadeFrames`, default 960 frames = 20 ms @ 48 kHz) between the old and new tap!
/// - Thread safety: control thread updates `setTargetDelaySamples(_:)` via lock-free atomic bit pattern;
///   only the single RT audio thread calls `processInterleaved` / `processPlanar`.
public final class FractionalDelayLine: @unchecked Sendable {
    public let maxDelayFrames: Int
    private let capacity: Int
    private let mask: Int
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private var writeIndex: Int = 0

    // Target delay stored as bit-cast UInt64 for lock-free atomic transfer from control thread to RT thread.
    private let targetDelayBits: Atomic<UInt64>
    // Atomic mirror of currentDelay for data-race-free telemetry reads from control/UI threads.
    private let activeDelayBits: Atomic<UInt64>

    // RT-thread-only state
    private var currentDelay: Double
    private var crossfadeRemaining: Int = 0
    private var crossfadeTotal: Int = 960
    private var crossfadeFromDelay: Double = 0
    private var crossfadeToDelay: Double = 0

    public let slewThresholdSamples: Double
    public let maxSlewPerSample: Double
    public let crossfadeFrames: Int

    public init(
        maxDelayFrames: Int = 144_000, // 3.0 s @ 48 kHz
        initialDelaySamples: Double = 0.0,
        slewThresholdSamples: Double = 96.0,
        maxSlewPerSample: Double = 0.002,
        crossfadeFrames: Int = 960
    ) {
        let clampedMax = max(256, maxDelayFrames)
        // Reserve extra margin (+16) for cubic kernel wrap-around
        var cap = 512
        while cap < clampedMax + 16 {
            cap <<= 1
        }
        self.maxDelayFrames = clampedMax
        self.capacity = cap
        self.mask = cap - 1
        self.left = UnsafeMutablePointer<Float>.allocate(capacity: cap)
        self.right = UnsafeMutablePointer<Float>.allocate(capacity: cap)
        self.left.initialize(repeating: 0, count: cap)
        self.right.initialize(repeating: 0, count: cap)

        let initClamped = max(0.0, min(Double(clampedMax), initialDelaySamples.isFinite ? initialDelaySamples : 0))
        self.currentDelay = initClamped
        self.targetDelayBits = Atomic<UInt64>(initClamped.bitPattern)
        self.activeDelayBits = Atomic<UInt64>(initClamped.bitPattern)
        self.slewThresholdSamples = max(1.0, slewThresholdSamples.isFinite ? slewThresholdSamples : 96)
        self.maxSlewPerSample = max(1e-5, maxSlewPerSample.isFinite ? maxSlewPerSample : 0.002)
        self.crossfadeFrames = max(32, crossfadeFrames)
    }

    deinit {
        left.deinitialize(count: capacity)
        right.deinitialize(count: capacity)
        left.deallocate()
        right.deallocate()
    }

    /// Thread-safe, lock-free setter callable from main/control threads.
    public func setTargetDelaySamples(_ samples: Double) {
        let clamped = max(0.0, min(Double(maxDelayFrames), samples.isFinite ? samples : 0.0))
        targetDelayBits.store(clamped.bitPattern, ordering: .releasing)
    }

    public var targetDelaySamples: Double {
        Double(bitPattern: targetDelayBits.load(ordering: .acquiring))
    }

    /// Current active delay in samples (thread-safe atomic diagnostic read).
    public var activeDelaySamples: Double {
        Double(bitPattern: activeDelayBits.load(ordering: .relaxed))
    }

    /// Clears internal delay memory to silence (only call when audio thread is stopped).
    public func reset(toDelaySamples newDelay: Double? = nil) {
        left.initialize(repeating: 0, count: capacity)
        right.initialize(repeating: 0, count: capacity)
        writeIndex = 0
        crossfadeRemaining = 0
        if let d = newDelay {
            let clamped = max(0.0, min(Double(maxDelayFrames), d.isFinite ? d : 0))
            currentDelay = clamped
            targetDelayBits.store(clamped.bitPattern, ordering: .releasing)
            activeDelayBits.store(clamped.bitPattern, ordering: .releasing)
        }
    }

    /// Processes `frameCount` stereo interleaved frames (`inPtr` and `outPtr` may alias).
    /// Zero allocations, zero locks.
    public func processInterleaved(
        input inPtr: UnsafePointer<Float>,
        output outPtr: UnsafeMutablePointer<Float>,
        frameCount: Int,
        inputChannels: Int = 2,
        outputChannels: Int = 2
    ) {
        guard frameCount > 0, inputChannels >= 1, outputChannels >= 1 else { return }
        let target = Double(bitPattern: targetDelayBits.load(ordering: .acquiring))

        // Decide whether to initiate a click-free crossfade if target jumped significantly
        if crossfadeRemaining == 0 && abs(target - currentDelay) > slewThresholdSamples {
            crossfadeFromDelay = currentDelay
            crossfadeToDelay = target
            crossfadeTotal = crossfadeFrames
            crossfadeRemaining = crossfadeFrames
        }

        let m = mask
        let lBuf = left
        let rBuf = right

        for i in 0..<frameCount {
            let inL = inPtr[i * inputChannels]
            let inR = inputChannels >= 2 ? inPtr[i * inputChannels + 1] : inL

            // Write incoming sample at writeIndex
            lBuf[writeIndex] = inL
            rBuf[writeIndex] = inR

            let outL: Float
            let outR: Float

            if crossfadeRemaining > 0 {
                // Raised-cosine crossfade from old delay to new delay (zero click!)
                let progress = Double(crossfadeTotal - crossfadeRemaining) / Double(crossfadeTotal)
                let fadeIn = Float(0.5 * (1.0 - cos(Double.pi * progress)))
                let fadeOut = 1.0 - fadeIn

                let (oldL, oldR) = readAtDelay(crossfadeFromDelay, writeIdx: writeIndex, mask: m, lBuf: lBuf, rBuf: rBuf)
                let (newL, newR) = readAtDelay(crossfadeToDelay, writeIdx: writeIndex, mask: m, lBuf: lBuf, rBuf: rBuf)
                outL = oldL * fadeOut + newL * fadeIn
                outR = oldR * fadeOut + newR * fadeIn

                crossfadeRemaining -= 1
                if crossfadeRemaining == 0 {
                    currentDelay = crossfadeToDelay
                    // If target moved again by a large jump during the previous crossfade, chain cleanly.
                    let latestTarget = Double(bitPattern: targetDelayBits.load(ordering: .acquiring))
                    if abs(latestTarget - currentDelay) > slewThresholdSamples {
                        crossfadeFromDelay = currentDelay
                        crossfadeToDelay = latestTarget
                        crossfadeTotal = crossfadeFrames
                        crossfadeRemaining = crossfadeFrames
                    }
                }
            } else {
                // Smooth slewing for small adjustments
                let diff = target - currentDelay
                if abs(diff) > 1e-6 {
                    let step = max(-maxSlewPerSample, min(maxSlewPerSample, diff))
                    currentDelay += step
                }
                (outL, outR) = readAtDelay(currentDelay, writeIdx: writeIndex, mask: m, lBuf: lBuf, rBuf: rBuf)
            }

            outPtr[i * outputChannels] = outL
            if outputChannels >= 2 {
                outPtr[i * outputChannels + 1] = outR
                if outputChannels > 2 {
                    for c in 2..<outputChannels {
                        outPtr[i * outputChannels + c] = 0
                    }
                }
            }

            writeIndex = (writeIndex + 1) & m
        }
        activeDelayBits.store(currentDelay.bitPattern, ordering: .relaxed)
    }

    @inline(__always)
    private func readAtDelay(
        _ delay: Double,
        writeIdx: Int,
        mask: Int,
        lBuf: UnsafeMutablePointer<Float>,
        rBuf: UnsafeMutablePointer<Float>
    ) -> (Float, Float) {
        if delay <= 1e-6 {
            return (lBuf[writeIdx], rBuf[writeIdx])
        }
        let intDelay = Int(floor(delay))
        let frac = Float(delay - Double(intDelay))
        if frac < 1e-6 {
            let idx = (writeIdx - intDelay) & mask
            return (lBuf[idx], rBuf[idx])
        }
        // Causal guard for 0 < delay < 1: (writeIdx + 1) & mask holds the OLDEST sample in the ring,
        // NOT a future sample! Use exact causal linear interpolation between x[n] and x[n-1].
        if intDelay == 0 {
            let p1 = writeIdx
            let p2 = (writeIdx - 1) & mask
            let inv = 1.0 - frac
            return (
                lBuf[p1] * inv + lBuf[p2] * frac,
                rBuf[p1] * inv + rBuf[p2] * frac
            )
        }
        // Sample at (writeIdx - delay) lies between (writeIdx - intDelay) [t=0] and (writeIdx - intDelay - 1) [t=1]
        let p0 = (writeIdx - intDelay + 1) & mask
        let p1 = (writeIdx - intDelay) & mask
        let p2 = (writeIdx - intDelay - 1) & mask
        let p3 = (writeIdx - intDelay - 2) & mask
        let l = catmullRom(lBuf[p0], lBuf[p1], lBuf[p2], lBuf[p3], t: frac)
        let r = catmullRom(rBuf[p0], rBuf[p1], rBuf[p2], rBuf[p3], t: frac)
        return (l, r)
    }

    @inline(__always)
    private func catmullRom(_ y0: Float, _ y1: Float, _ y2: Float, _ y3: Float, t: Float) -> Float {
        let a0 = -0.5 * y0 + 1.5 * y1 - 1.5 * y2 + 0.5 * y3
        let a1 = y0 - 2.5 * y1 + 2.0 * y2 - 0.5 * y3
        let a2 = -0.5 * y0 + 0.5 * y2
        let a3 = y1
        return ((a0 * t + a1) * t + a2) * t + a3
    }
}
