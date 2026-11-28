import Foundation

public struct OutputLatencyBreakdown: Codable, Sendable, Equatable {
    public let deviceName: String
    public let sampleRate: Double
    public let bufferFrames: Int
    public let safetyOffsetFrames: Int
    public let deviceLatencyFrames: Int
    public let streamLatencyFrames: Int
    /// Optional empirical `inOutputTime.mHostTime - inNow.mHostTime` (ms).
    /// Proven on macOS 27.2 hardware to ALREADY include `bufferFrames + safetyOffsetFrames`
    /// and EXCLUDE `deviceLatencyFrames + streamLatencyFrames`.
    public let measuredSchedAheadMs: Double?
    /// Optional true acoustic latency (submit-to-mic) measured by `acoustic-bench`.
    /// When present, supersedes HAL estimate for alignment calculation!
    public let measuredAcousticMs: Double?

    public init(
        deviceName: String,
        sampleRate: Double,
        bufferFrames: Int,
        safetyOffsetFrames: Int,
        deviceLatencyFrames: Int,
        streamLatencyFrames: Int,
        measuredSchedAheadMs: Double? = nil,
        measuredAcousticMs: Double? = nil
    ) {
        self.deviceName = deviceName
        self.sampleRate = sampleRate
        self.bufferFrames = bufferFrames
        self.safetyOffsetFrames = safetyOffsetFrames
        self.deviceLatencyFrames = deviceLatencyFrames
        self.streamLatencyFrames = streamLatencyFrames
        self.measuredSchedAheadMs = measuredSchedAheadMs
        self.measuredAcousticMs = measuredAcousticMs
    }

    /// Non-overlapping HAL-estimated presentation latency from software submit (`inNow`) in ms.
    public var halEstimatedTotalMs: Double {
        guard sampleRate > 0 else { return 0 }
        let schedPartMs = measuredSchedAheadMs ?? (Double(bufferFrames + safetyOffsetFrames) / sampleRate * 1000.0)
        let hardwareAndStreamMs = Double(deviceLatencyFrames + streamLatencyFrames) / sampleRate * 1000.0
        return schedPartMs + hardwareAndStreamMs
    }

    /// Best available latency estimate (prefers real acoustic measurement when present).
    public var effectiveLatencyMs: Double {
        measuredAcousticMs ?? halEstimatedTotalMs
    }
}

public enum RouteRecommendation: String, Codable, Sendable, Equatable {
    case p1LocalDelayAligned
    case p2UnifiedSchedulingRequired
}

public struct AlignmentPlan: Codable, Sendable, Equatable {
    public let homepodLatencyMs: Double
    public let localBaselineLatencyMs: Double
    public let localPipelineOverheadMs: Double
    public let manualTrimMs: Double
    /// Additional delay to apply to Mac local output path in milliseconds (`>= 0`).
    public let localAdditionalDelayMs: Double
    /// `true` iff P1 can physically align the two paths (`L_homepod >= L_local + overhead`).
    public let canAlignInP1: Bool
    /// Non-zero when local is slower than HomePod (P1 cannot negatively delay local!).
    public let uncompensatedLocalLagMs: Double
    public let recommendation: RouteRecommendation
    public let explanation: String
}

/// Computes non-overlapping initial acoustic delay compensation for P1 / P2.
///
/// Enforces M2 discipline:
/// - Never double-counts `bufferFrames`/`safetyOffset` when `mOutputTime - mNow` is used.
/// - Never pretends to be synced in P1 when `L_local > L_homepod`; explicitly flags deficit
///   and recommends P2 unified scheduling (where HomePod stream can be delayed).
public enum LatencyEstimator {
    public static func computeAlignment(
        homepod: OutputLatencyBreakdown,
        local: OutputLatencyBreakdown,
        localPipelineOverheadMs: Double = 10.67,
        manualTrimMs: Double = 0.0
    ) -> AlignmentPlan {
        let lHomePod = homepod.effectiveLatencyMs
        let lLocalBase = local.effectiveLatencyMs
        let lLocalTotal = lLocalBase + max(0.0, localPipelineOverheadMs)
        let rawDelta = lHomePod - lLocalTotal + manualTrimMs

        if rawDelta >= 0.0 {
            return AlignmentPlan(
                homepodLatencyMs: lHomePod,
                localBaselineLatencyMs: lLocalBase,
                localPipelineOverheadMs: max(0.0, localPipelineOverheadMs),
                manualTrimMs: manualTrimMs,
                localAdditionalDelayMs: rawDelta,
                canAlignInP1: true,
                uncompensatedLocalLagMs: 0.0,
                recommendation: .p1LocalDelayAligned,
                explanation: String(
                    format: "P1 alignable: HomePod %.2fms - (Local %.2fms + pipeline %.2fms) + trim %+.2fms = %.2fms local delay",
                    lHomePod, lLocalBase, max(0.0, localPipelineOverheadMs), manualTrimMs, rawDelta
                )
            )
        } else {
            let deficit = -rawDelta
            return AlignmentPlan(
                homepodLatencyMs: lHomePod,
                localBaselineLatencyMs: lLocalBase,
                localPipelineOverheadMs: max(0.0, localPipelineOverheadMs),
                manualTrimMs: manualTrimMs,
                localAdditionalDelayMs: 0.0,
                canAlignInP1: false,
                uncompensatedLocalLagMs: deficit,
                recommendation: .p2UnifiedSchedulingRequired,
                explanation: String(
                    format: "CANNOT ALIGN IN P1: Local path (%.2fms + %.2fms) is %.2fms slower than HomePod (%.2fms). Use P2 unified scheduling to delay HomePod instead of faking sync.",
                    lLocalBase, max(0.0, localPipelineOverheadMs), deficit, lHomePod
                )
            )
        }
    }
}
