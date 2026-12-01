import Foundation

/// Evidence for the peak pair selected at one applied probe offset. Counts refer to
/// separate playbacks, so several echoes from one burst cannot impersonate repeats.
public struct AcousticProbeEvidence: Codable, Sendable, Equatable {
    public let offsetMs: Double
    public let gapMs: Double
    public let supportingBursts: Int
    public let attemptedBursts: Int
}

enum AcousticProbeAnalysis {
    struct Gap: Equatable {
        let ms: Double
        let votes: Int
    }

    struct Probe {
        let offsetMs: Double
        let attempts: Int
        let gaps: [Gap]
    }

    struct Fit {
        let residualMs: Double
        let spreadMs: Double
        let evidence: [AcousticProbeEvidence]
    }

    // Repeated bursts at the same offset should agree more closely than bursts
    // across different offsets, where the output timing can also vary.
    static let repeatToleranceMs = 3.0
    static let fitToleranceMs = 8.0
    static let minimumMatchedRMS = 0.00020

    static func candidateGaps(peaks: [CorrelationPeak], templateFrames: Int) throws -> [Double] {
        guard let strongest = peaks.map(\.magnitude).max(), strongest > 0 else { return [] }
        // correlate() returns peaks in arrival order. Discard very weak sidelobes
        // before using the first credible arrival as the reference for this burst.
        let credible = peaks.filter { $0.snr >= 8 && $0.magnitude >= strongest * 0.04 }
        guard let first = credible.first else { return [] }
        // The filter has unit energy, so magnitude / sqrt(N) is the matched
        // chirp's RMS level. Relative SNR alone can accept arbitrarily faint
        // copies in a very quiet recording. Use the same -74 dBFS floor at every rate.
        let minimumMagnitude = minimumMatchedRMS * sqrt(Double(templateFrames))
        // Keep the original arrival reference. Promoting a later, louder
        // reflection when the first arrival is too faint would change the delay.
        guard first.magnitude >= minimumMagnitude else { throw AcousticCalibrationError.weakTestSound }
        let later = credible.dropFirst().filter { $0.magnitude >= minimumMagnitude }
        if later.isEmpty && credible.count > 1 { throw AcousticCalibrationError.weakTestSound }
        return later.map { $0.lagMs - first.lagMs }
    }

    static func consensus(_ bursts: [[Double]], required: Int) -> [Gap] {
        guard required > 0, required <= bursts.count else { return [] }
        var gaps: [Gap] = []
        for seed in bursts.joined() where seed.isFinite && seed > 0 {
            let matches = bursts.compactMap { burst -> Double? in
                burst.filter { $0.isFinite && $0 > 0 && abs($0 - seed) <= repeatToleranceMs }
                    .min { abs($0 - seed) < abs($1 - seed) }
            }.sorted()
            guard matches.count >= required, let first = matches.first, let last = matches.last,
                  last - first <= repeatToleranceMs else { continue }
            let mid = matches.count / 2
            let gap = Gap(ms: (matches[mid] + matches[(matches.count - 1) / 2]) / 2, votes: matches.count)
            if !gaps.contains(gap) { gaps.append(gap) }
        }
        return gaps
    }

    /// A nil capture means the system tap received no test signal. An empty
    /// capture means the tap ran but the microphone could not resolve two peaks.
    static func measure(offsetMs: Double, burstsPerOffset: Int, capture: (Int) throws -> [Double]?) throws -> Probe {
        guard (1...10).contains(burstsPerOffset) else { throw AcousticCalibrationError.invalidConfiguration }
        var bursts: [[Double]] = []
        var receivedSignal = false
        var weakBursts = 0
        for attempt in 1...min(10, burstsPerOffset + 1) {
            let gaps: [Double]?
            do {
                gaps = try capture(attempt)
            } catch AcousticCalibrationError.weakTestSound {
                weakBursts += 1
                gaps = []
            }
            if gaps != nil { receivedSignal = true }
            bursts.append(gaps ?? [])
            guard attempt >= burstsPerOffset else { continue }
            let required = attempt / 2 + 1
            let agreement = consensus(bursts, required: required)
            if !agreement.isEmpty {
                return Probe(offsetMs: offsetMs, attempts: attempt, gaps: agreement)
            }
        }
        guard receivedSignal else { throw AcousticCalibrationError.systemAudioMissing }
        if weakBursts > bursts.count / 2 { throw AcousticCalibrationError.weakTestSound }
        let usable = bursts.filter { !$0.isEmpty }.count
        if usable <= bursts.count / 2 {
            throw AcousticCalibrationError.insufficientProbePeaks(offsetMs: offsetMs, usable: usable, attempts: bursts.count)
        }
        throw AcousticCalibrationError.inconsistentMeasurements("Repeated bursts at \(offsetMs) ms disagree")
    }

    static func solve(_ probes: [Probe], canMeasure: (Double) -> Bool = { _ in false },
                      confirm: (Double) throws -> Probe = { _ in throw AcousticCalibrationError.ambiguousArrivals }) throws -> Fit {
        guard probes.count == 3, probes.allSatisfy({ $0.offsetMs.isFinite }),
              probes[1].offsetMs - probes[0].offsetMs > 10,
              probes[2].offsetMs - probes[1].offsetMs > 10 else {
            throw AcousticCalibrationError.invalidConfiguration
        }
        // A fixed reflection can be strong at every offset. Do not manufacture a
        // moving arrival by selecting a different member of a fixed echo pattern.
        let moving = probes.map { probe in
            probe.gaps.filter { gap in
                !probes.allSatisfy { other in other.gaps.contains { abs($0.ms - gap.ms) <= repeatToleranceMs } }
            }
        }
        var candidates: [Fit] = []
        for first in moving[0] {
            for second in moving[1] {
                for third in moving[2] {
                    let gaps = [first, second, third]
                    // As local delay increases, local can pass HomePod at most once.
                    // For each sign pattern, each probe independently estimates the
                    // same unshifted residual: sign * observedGap - appliedOffset.
                    for negativeCount in 0...3 {
                        let residuals = probes.indices.map { i in
                            (i < negativeCount ? -gaps[i].ms : gaps[i].ms) - probes[i].offsetMs
                        }.sorted()
                        let spread = residuals[2] - residuals[0]
                        guard spread <= fitToleranceMs else { continue }
                        let residual = residuals[1]
                        let evidence = zip(probes, gaps).map { probe, gap in
                            AcousticProbeEvidence(offsetMs: probe.offsetMs, gapMs: gap.ms,
                                                  supportingBursts: gap.votes, attemptedBursts: probe.attempts)
                        }
                        candidates.append(Fit(residualMs: residual, spreadMs: spread, evidence: evidence))
                    }
                }
            }
        }
        guard let best = candidates.min(by: { $0.spreadMs < $1.spreadMs }),
              let low = candidates.map(\.residualMs).min(), let high = candidates.map(\.residualMs).max() else {
            throw AcousticCalibrationError.inconsistentMeasurements("No common signed delay across all three probes")
        }
        guard high - low > repeatToleranceMs else { return best }

        // A later reflection from the delayed speaker follows the same slope as its
        // direct arrival at three same-sided offsets. Put that speaker FIRST for
        // every competing fit: a later reflection then cannot precede its direct sound.
        let localWasLast = low + probes[0].offsetMs > fitToleranceMs
        let localWasFirst = high + probes[2].offsetMs < -fitToleranceMs
        guard localWasLast || localWasFirst else { throw AcousticCalibrationError.ambiguousArrivals }
        let alternatives = [75.0, 40, 20].map { margin in
            localWasLast ? floor((-high - margin) / 5) * 5 : ceil((-low + margin) / 5) * 5
        }
        guard let offset = alternatives.first(where: { abs($0) <= 1000 && canMeasure($0) }) else {
            throw AcousticCalibrationError.ambiguousArrivals
        }
        let witness = try confirm(offset)
        guard witness.offsetMs == offset, witness.attempts >= 2 else { throw AcousticCalibrationError.ambiguousArrivals }

        var confirmed: Fit?
        var lowestConfirmed = Double.infinity
        var highestConfirmed = -Double.infinity
        for candidate in candidates {
            for gap in witness.gaps where gap.votes >= 2 && gap.votes > witness.attempts / 2 {
                let independent = (localWasLast ? -gap.ms : gap.ms) - offset
                guard abs(independent - candidate.residualMs) <= repeatToleranceMs else { continue }
                let original = candidate.evidence.map { (localWasLast ? $0.gapMs : -$0.gapMs) - $0.offsetMs }
                let estimates = (original + [independent]).sorted()
                let spread = estimates[3] - estimates[0]
                guard spread <= fitToleranceMs else { continue }
                lowestConfirmed = min(lowestConfirmed, candidate.residualMs)
                highestConfirmed = max(highestConfirmed, candidate.residualMs)
                guard highestConfirmed - lowestConfirmed <= repeatToleranceMs else {
                    throw AcousticCalibrationError.ambiguousArrivals
                }
                if let confirmed, confirmed.spreadMs <= spread { continue }
                let evidence = AcousticProbeEvidence(offsetMs: offset, gapMs: gap.ms, supportingBursts: gap.votes,
                                                      attemptedBursts: witness.attempts)
                confirmed = Fit(residualMs: (estimates[1] + estimates[2]) / 2, spreadMs: spread,
                                evidence: candidate.evidence + [evidence])
            }
        }
        guard let confirmed else { throw AcousticCalibrationError.ambiguousArrivals }
        return confirmed
    }
}
