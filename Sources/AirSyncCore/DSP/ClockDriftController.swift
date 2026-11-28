import Foundation

public struct DriftControllerConfig: Codable, Sendable, Equatable {
    /// Sample rate in Hz.
    public let sampleRate: Double
    /// Desired steady-state ring fill in frames (e.g. target delay + safety margin).
    public let targetFillFrames: Double
    /// Low-pass filter time constant (seconds) on fill-level error to reject callback jitter.
    public let errorFilterTauSeconds: Double
    /// Proportional gain (ratio change per frame of filtered error).
    public let kp: Double
    /// Integral gain (ratio change per frame*second of error) — tracks constant clock ppm mismatch.
    public let ki: Double
    /// Maximum allowed resampling ratio offset in ppm (e.g. 500 ppm = 0.0005, inaudible pitch shift).
    public let maxCorrectionPPM: Double
    /// If true, CoreAudio HAL drift correction is already active on this path -> controller forces ratio = 1.0!
    public let halDriftCorrectionActive: Bool

    public init(
        sampleRate: Double = 48_000.0,
        targetFillFrames: Double = 2400.0,
        errorFilterTauSeconds: Double = 1.5,
        kp: Double = 1.8e-6,
        ki: Double = 3.0e-8,
        maxCorrectionPPM: Double = 500.0,
        halDriftCorrectionActive: Bool = false
    ) {
        self.sampleRate = sampleRate.isFinite && sampleRate > 0 ? sampleRate : 48_000
        self.targetFillFrames = targetFillFrames.isFinite ? max(0, targetFillFrames) : 2400
        self.errorFilterTauSeconds = max(0.05, errorFilterTauSeconds.isFinite ? errorFilterTauSeconds : 1.5)
        self.kp = kp.isFinite && kp >= 0 ? kp : 1.8e-6
        self.ki = ki.isFinite && ki >= 0 ? ki : 3.0e-8
        self.maxCorrectionPPM = max(10.0, min(5000.0, maxCorrectionPPM.isFinite ? maxCorrectionPPM : 500))
        self.halDriftCorrectionActive = halDriftCorrectionActive
    }
}

public struct DriftTelemetry: Codable, Sendable, Equatable {
    public let currentRatio: Double
    public let correctionPPM: Double
    public let filteredErrorFrames: Double
    public let filteredErrorMs: Double
    public let integralTermPPM: Double
    public let bypassedForHALDrift: Bool
}

/// Slow PI clock-drift controller driving ASRC rate ratio to hold target ring buffer fill
/// across independent CoreAudio clock domains (e.g. Mac BuiltIn vs AirPlay HomePod).
///
/// Explicitly enforces the M2 anti-double-compensation invariant:
/// when `config.halDriftCorrectionActive == true`, output is locked to exact `1.0`.
public final class ClockDriftController: @unchecked Sendable {
    public let config: DriftControllerConfig
    private var filteredError: Double = 0.0
    private var integral: Double = 0.0
    private var currentRatio: Double = 1.0
    private var initialized: Bool = false

    public init(config: DriftControllerConfig) {
        self.config = config
    }

    public func reset() {
        filteredError = 0.0
        integral = 0.0
        currentRatio = 1.0
        initialized = false
    }

    /// Updates PI loop given current ring fill (frames) and elapsed step duration `dtSeconds`.
    /// Returns the ASRC `rateRatio` (input frames consumed per output frame):
    /// - `> 1.0` consumes input faster (reduces ring fill when producer is faster than consumer)
    /// - `< 1.0` consumes input slower (increases ring fill when consumer is faster than producer)
    ///
    /// Real-time safe: pure scalar floating point math, zero allocations, zero locks.
    @discardableResult
    public func update(currentFillFrames: Double, dtSeconds: Double) -> Double {
        guard !config.halDriftCorrectionActive else {
            currentRatio = 1.0
            filteredError = 0.0
            integral = 0.0
            return 1.0
        }
        guard dtSeconds > 0, dtSeconds < 2.0, currentFillFrames.isFinite else {
            return currentRatio
        }

        let rawError = currentFillFrames - config.targetFillFrames
        if !initialized {
            filteredError = rawError
            initialized = true
        } else {
            let alpha = 1.0 - exp(-dtSeconds / config.errorFilterTauSeconds)
            filteredError += alpha * (rawError - filteredError)
        }

        let maxDelta = config.maxCorrectionPPM * 1e-6
        let pTerm = config.kp * filteredError
        let nextIntegral = integral + config.ki * filteredError * dtSeconds
        // Anti-windup clamp on integral
        let clampedIntegral = max(-maxDelta, min(maxDelta, nextIntegral))
        let totalDelta = max(-maxDelta, min(maxDelta, pTerm + clampedIntegral))

        // Conditional integration anti-windup: only commit integral if not pushing further into saturation
        let saturatedHigh = (pTerm + nextIntegral) > maxDelta && filteredError > 0
        let saturatedLow = (pTerm + nextIntegral) < -maxDelta && filteredError < 0
        if !saturatedHigh && !saturatedLow {
            integral = clampedIntegral
        }

        currentRatio = 1.0 + totalDelta
        return currentRatio
    }

    public var telemetry: DriftTelemetry {
        DriftTelemetry(
            currentRatio: currentRatio,
            correctionPPM: (currentRatio - 1.0) * 1_000_000.0,
            filteredErrorFrames: filteredError,
            filteredErrorMs: config.sampleRate > 0 ? (filteredError / config.sampleRate * 1000.0) : 0.0,
            integralTermPPM: integral * 1_000_000.0,
            bypassedForHALDrift: config.halDriftCorrectionActive
        )
    }
}
