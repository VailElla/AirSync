import Accelerate
import Foundation

public struct CorrelationPeak: Codable, Sendable, Equatable {
    /// Sample lag from start of recording buffer to the onset of the matched template.
    public let lagSamples: Double
    /// Lag converted to milliseconds (`lagSamples / sampleRate * 1000`).
    public let lagMs: Double
    /// Peak magnitude of correlation envelope (normalized or raw).
    public let magnitude: Double
    /// Peak-to-noise-floor ratio (linear SNR).
    public let snr: Double

    public init(lagSamples: Double, lagMs: Double, magnitude: Double, snr: Double) {
        self.lagSamples = lagSamples
        self.lagMs = lagMs
        self.magnitude = magnitude
        self.snr = snr
    }
}

/// Generates low-volume calibration chirps and performs matched-filter cross-correlation
/// using Accelerate vDSP for sub-millisecond acoustic arrival time estimation.
public enum AcousticCorrelator {
    /// Generates a Hann-windowed logarithmic swept-sine chirp.
    /// - Parameters:
    ///   - sampleRate: Sample rate in Hz (e.g. 48000).
    ///   - durationSeconds: Chirp length (e.g. 0.12 s = 5760 samples).
    ///   - fStart: Start frequency in Hz (e.g. 700 Hz).
    ///   - fEnd: End frequency in Hz (e.g. 4200 Hz; set fStart > fEnd for down-chirp).
    ///   - amplitude: Linear amplitude (0...1).
    public static func generateLogChirp(
        sampleRate: Double,
        durationSeconds: Double = 0.12,
        fStart: Double = 700.0,
        fEnd: Double = 4200.0,
        amplitude: Float = 0.25
    ) -> [Float] {
        let requestedSamples = sampleRate * durationSeconds
        guard sampleRate.isFinite, sampleRate > 0, durationSeconds.isFinite, durationSeconds > 0,
              requestedSamples.isFinite, requestedSamples < Double(Int.max),
              fStart.isFinite, fEnd.isFinite, fStart > 0, fEnd > 0,
              fStart < sampleRate / 2, fEnd < sampleRate / 2, amplitude.isFinite else { return [] }
        let count = max(16, Int(requestedSamples.rounded()))
        let T = Double(count) / sampleRate
        var out = [Float](repeating: 0, count: count)
        let ratio = fEnd / fStart
        let lnRatio = log(ratio)
        let k = 2.0 * Double.pi * fStart * T / lnRatio
        for i in 0..<count {
            let t = Double(i) / sampleRate
            let phase: Double
            if abs(lnRatio) < 1e-6 {
                phase = 2.0 * Double.pi * fStart * t
            } else {
                phase = k * (exp(lnRatio * (t / T)) - 1.0)
            }
            // Tukey / raised-cosine edge taper (10% each side) preserves bandwidth while preventing clicks.
            let frac = Double(i) / Double(max(1, count - 1))
            let win: Double
            if frac < 0.1 {
                win = 0.5 * (1.0 - cos(Double.pi * frac / 0.1))
            } else if frac > 0.9 {
                win = 0.5 * (1.0 - cos(Double.pi * (1.0 - frac) / 0.1))
            } else {
                win = 1.0
            }
            out[i] = Float(sin(phase) * win) * amplitude
        }
        return out
    }

    /// Computes valid cross-correlation `c[lag] = sum_k signal[lag + k] * template[k]`
    /// using `vDSP_conv` (SIMD accelerated). Returns envelope magnitude via sliding RMS/abs
    /// and finds up to `maxPeaks` separated by at least `minSeparationMs`.
    public static func correlate(
        recording: [Float],
        template: [Float],
        sampleRate: Double,
        maxPeaks: Int = 2,
        minSeparationMs: Double = 15.0,
        minSNR: Double = 5.0,
        searchStartMs: Double = 0.0,
        searchEndMs: Double? = nil
    ) -> [CorrelationPeak] {
        let m = template.count
        let n = recording.count
        guard m > 0, n >= m, sampleRate.isFinite, sampleRate > 0, maxPeaks > 0,
              minSeparationMs.isFinite, minSeparationMs >= 0,
              minSNR.isFinite, minSNR > 0, searchStartMs.isFinite,
              searchEndMs?.isFinite ?? true,
              recording.allSatisfy({ $0.isFinite }), template.allSatisfy({ $0.isFinite }) else { return [] }

        let corrLen = n - m + 1
        let startIdx = Int(max(0, min(Double(corrLen - 1), (searchStartMs / 1000.0 * sampleRate).rounded(.down))))
        let endIdx: Int
        if let se = searchEndMs {
            guard se > searchStartMs else { return [] }
            endIdx = Int(max(Double(startIdx + 1), min(Double(corrLen), (se / 1000.0 * sampleRate).rounded(.up))))
        } else {
            endIdx = corrLen
        }
        let searchLen = endIdx - startIdx
        guard searchLen > 0 else { return [] }

        // Normalize template to unit energy
        var energy: Float = 0
        vDSP_svesq(template, 1, &energy, vDSP_Length(m))
        let normScale = energy > 1e-12 ? (1.0 / sqrt(energy)) : 1.0
        var normTemplate = [Float](repeating: 0, count: m)
        var s = normScale
        vDSP_vsmul(template, 1, &s, &normTemplate, 1, vDSP_Length(m))

        // Cross-correlation via vDSP_conv (filter stride +1 = correlation)
        var corr = [Float](repeating: 0, count: searchLen)
        recording.withUnsafeBufferPointer { recPtr in
            normTemplate.withUnsafeBufferPointer { tplPtr in
                vDSP_conv(
                    recPtr.baseAddress! + startIdx,
                    1,
                    tplPtr.baseAddress!,
                    1,
                    &corr,
                    1,
                    vDSP_Length(searchLen),
                    vDSP_Length(m)
                )
            }
        }

        // Compute analytic envelope using absolute value (Hilbert-approximated via local max over ±2 samples
        // or direct |corr|; using |corr| with parabolic peak refinement gives sub-sample accuracy on chirp).
        var absCorr = [Float](repeating: 0, count: searchLen)
        vDSP_vabs(corr, 1, &absCorr, 1, vDSP_Length(searchLen))

        // Estimate robust noise floor using median of absCorr (via downsampled sort to stay fast).
        let strideStep = max(1, searchLen / 4096)
        var samplesForMedian: [Float] = []
        samplesForMedian.reserveCapacity(min(searchLen, 4096))
        var idx = 0
        while idx < searchLen {
            samplesForMedian.append(absCorr[idx])
            idx += strideStep
        }
        samplesForMedian.sort()
        let medianFloor = Double(samplesForMedian[samplesForMedian.count / 2])
        // For Rayleigh/folded-normal noise, MAD/median ~ 0.6745 * sigma; use max(median, 1e-7).
        let noiseFloor = max(medianFloor, 1e-7)

        // Greedy non-maximum suppression to find top `maxPeaks`
        let sepSamples = Int(max(1, min(Double(searchLen), (minSeparationMs / 1000.0 * sampleRate).rounded())))
        var masked = absCorr
        var peaks: [CorrelationPeak] = []

        for _ in 0..<maxPeaks {
            var maxVal: Float = 0
            var maxPos: vDSP_Length = 0
            vDSP_maxvi(masked, 1, &maxVal, &maxPos, vDSP_Length(searchLen))
            let snr = Double(maxVal) / noiseFloor
            if maxVal <= 0 || snr < minSNR {
                break
            }
            let p = Int(maxPos)
            // Parabolic sub-sample refinement on |corr| (or signed corr around peak)
            var fracOffset = 0.0
            if p > 0 && p + 1 < searchLen {
                let y0 = Double(absCorr[p - 1])
                let y1 = Double(absCorr[p])
                let y2 = Double(absCorr[p + 1])
                let denom = (y0 - 2.0 * y1 + y2)
                if abs(denom) > 1e-12 {
                    fracOffset = max(-0.5, min(0.5, 0.5 * (y0 - y2) / denom))
                }
            }
            let globalLag = Double(startIdx + p) + fracOffset
            peaks.append(CorrelationPeak(
                lagSamples: globalLag,
                lagMs: globalLag / sampleRate * 1000.0,
                magnitude: Double(maxVal),
                snr: snr
            ))

            // Mask out ±sepSamples around found peak
            let lo = max(0, p - sepSamples)
            let hi = min(searchLen - 1, p + sepSamples)
            for k in lo...hi {
                masked[k] = 0
            }
        }

        // Return peaks sorted chronologically (earliest arrival first)
        return peaks.sorted { $0.lagSamples < $1.lagSamples }
    }
}
