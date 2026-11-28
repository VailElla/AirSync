import Foundation
import Synchronization

/// Click-free real-time gain & mute smoother using atomic target transfer and per-sample linear ramp.
public final class GainSmoother: @unchecked Sendable {
    private let targetGainBits: Atomic<UInt32>
    private let mutedAtomic: Atomic<Bool>
    private let activeGainBits: Atomic<UInt32>
    private var currentGain: Float
    private let rampStepPerSample: Float

    /// - Parameters:
    ///   - initialGain: Starting gain (default 0.0 for click-free fade-in on start).
    ///   - targetGain: Target linear gain (0.0 ... 2.0).
    ///   - rampMs: Full-scale 0->1 ramp duration in milliseconds (default 15 ms).
    ///   - sampleRate: Audio sample rate in Hz.
    public init(
        initialGain: Float = 0.0,
        targetGain: Float = 1.0,
        rampMs: Double = 15.0,
        sampleRate: Double = 48_000.0
    ) {
        let clampedInit = max(0.0, min(2.0, initialGain.isFinite ? initialGain : 0))
        let clampedTarget = max(0.0, min(2.0, targetGain.isFinite ? targetGain : 0))
        self.currentGain = clampedInit
        self.activeGainBits = Atomic<UInt32>(clampedInit.bitPattern)
        self.targetGainBits = Atomic<UInt32>(clampedTarget.bitPattern)
        self.mutedAtomic = Atomic<Bool>(false)
        let validRate = sampleRate.isFinite && sampleRate > 0 ? sampleRate : 48_000
        let validRamp = rampMs.isFinite && rampMs > 0 ? rampMs : 15
        let rampSamples = max(1.0, validRate * validRamp / 1000.0)
        self.rampStepPerSample = Float(1.0 / rampSamples)
    }

    public func setTargetGain(_ gain: Float) {
        let clamped = max(0.0, min(2.0, gain.isFinite ? gain : 0.0))
        targetGainBits.store(clamped.bitPattern, ordering: .releasing)
    }

    public func setMuted(_ muted: Bool) {
        mutedAtomic.store(muted, ordering: .releasing)
    }

    public var targetGain: Float {
        let muted = mutedAtomic.load(ordering: .acquiring)
        if muted { return 0.0 }
        return Float(bitPattern: targetGainBits.load(ordering: .acquiring))
    }

    public var activeGain: Float {
        Float(bitPattern: activeGainBits.load(ordering: .relaxed))
    }

    /// Applies smoothed gain in-place to interleaved audio (`channels >= 1`). RT-safe.
    public func applyInterleaved(
        buffer: UnsafeMutablePointer<Float>,
        frameCount: Int,
        channels: Int = 2
    ) {
        guard frameCount > 0, channels >= 1 else { return }
        let target = targetGain
        let step = rampStepPerSample
        var g = currentGain

        if abs(target - g) < 1e-6 {
            g = target
            if g == 1.0 {
                currentGain = 1.0
                activeGainBits.store(Float(1.0).bitPattern, ordering: .relaxed)
                return
            }
            if g == 0.0 {
                memset(buffer, 0, frameCount * channels * MemoryLayout<Float>.size)
                currentGain = 0.0
                activeGainBits.store(Float(0.0).bitPattern, ordering: .relaxed)
                return
            }
            let total = frameCount * channels
            for i in 0..<total {
                buffer[i] *= g
            }
            currentGain = g
            activeGainBits.store(g.bitPattern, ordering: .relaxed)
            return
        }

        for f in 0..<frameCount {
            let diff = target - g
            if abs(diff) <= step {
                g = target
            } else {
                g += diff > 0 ? step : -step
            }
            let base = f * channels
            for c in 0..<channels {
                buffer[base + c] *= g
            }
        }
        currentGain = g
        activeGainBits.store(g.bitPattern, ordering: .relaxed)
    }
}
