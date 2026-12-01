import Foundation

/// The device tap sees one short chirp per burst. Outside a burst, the warm-up
/// stream is digital silence. Keep the same baseline across permission dialogs,
/// changes of probe offset and player drain so activity in those gaps is visible.
struct CalibrationTapWindow {
    private(set) var baseline: UInt64
    let maximumBurstActivity: UInt64?

    static func maximumBurstFrames(sampleRate: Double, blockFrames: Int) -> UInt64 {
        // Activity is counted in whole tap blocks. Allow both boundary blocks
        // and 10 ms for resampling at the edges of the 120 ms chirp.
        UInt64(ceil(sampleRate * (CalibrationBurstPlayback.chirpSeconds + 0.010))) + 2 * UInt64(blockFrames)
    }

    func requireQuiet(at count: UInt64) throws {
        guard count == baseline else { throw AcousticCalibrationError.otherAudioPlaying }
    }

    mutating func finishBurst(at count: UInt64) throws -> UInt64 {
        let activity = count &- baseline
        if let maximumBurstActivity, activity > maximumBurstActivity {
            throw AcousticCalibrationError.otherAudioPlaying
        }
        baseline = count
        return activity
    }
}

enum CalibrationBurstPlayback {
    static let chirpSeconds = 0.12
    // Keep recording long enough for queued audio on either output to reach the mic.
    // The player may remain alive after both arrivals while CoreAudio drains its queue.
    static let minimumCaptureSeconds = 1.45
    static let onsetAllowanceSeconds = 2.5

    struct Observation {
        let gaps: [Double]?
        let playerStillDraining: Bool
    }

    static func observe(
        acousticTail: TimeInterval,
        exitStatus: () -> Int32?,
        tapHasSignal: () -> Bool?,
        isCancelled: () -> Bool,
        finishCapture: () throws -> [Double]?,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)
    ) throws -> Observation {
        let start = now()
        let latestCapture = start + onsetAllowanceSeconds + acousticTail
        var endCapture = latestCapture
        var observedOnset = false
        while true {
            if isCancelled() { throw AcousticCalibrationError.cancelled }
            let status = exitStatus()
            if let status, status != 0 { throw AcousticCalibrationError.playerExited(status) }
            let time = now()
            if !observedOnset && (tapHasSignal() == true || status == 0) {
                observedOnset = true
                endCapture = min(latestCapture, max(start + minimumCaptureSeconds, time + acousticTail))
            }
            if time >= endCapture { break }
            sleep(min(0.01, endCapture - time))
        }

        let captureEndedAt = now()
        let gaps = try finishCapture()
        let drainDeadline = max(start + 4.5, captureEndedAt + 1.0)
        while true {
            if isCancelled() { throw AcousticCalibrationError.cancelled }
            if let status = exitStatus() {
                guard status == 0 else { throw AcousticCalibrationError.playerExited(status) }
                return Observation(gaps: gaps, playerStillDraining: false)
            }
            let remaining = drainDeadline - now()
            if remaining <= 0 { break }
            sleep(min(0.01, remaining))
        }
        // A complete acoustic observation still has to pass repeated-burst and
        // three-offset validation. A hung process alone cannot supply evidence.
        guard let gaps, !gaps.isEmpty else { throw AcousticCalibrationError.playerTimedOut }
        return Observation(gaps: gaps, playerStillDraining: true)
    }
}
