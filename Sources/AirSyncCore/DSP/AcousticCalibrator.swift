import AVFoundation
import CoreAudio
import Foundation
import Synchronization

public struct TwoOffsetSolveResult: Codable, Sendable, Equatable {
    /// True signed residual arrival error (`t_local - t_homepod`) at the pre-calibration delay, in ms.
    /// Positive means local arrived AFTER HomePod (decrease local delay); negative means local arrived BEFORE HomePod.
    public let residualErrorMs: Double
    /// Delay delta to add to current local delay (`-residualErrorMs`) to align both speakers.
    public let suggestedTrimDeltaMs: Double
    /// Cross-check consistency error `|(b*delta2 - a*delta1) - (offset2 - offset1)|` in ms.
    public let consistencyErrorMs: Double
    public let deltaAtOffset1Ms: Double
    public let deltaAtOffset2Ms: Double
    public let offset1Ms: Double
    public let offset2Ms: Double
    /// `true` when the `(-1, +1)` sign-crossing hypothesis won (caller should confirm with a 3rd offset to rule out stationary room echoes).
    public let isCrossingRegime: Bool
}

public struct AcousticCalibrationResult: Codable, Sendable, Equatable {
    public let previousBaseDelayMs: Double
    public let newBaseDelayMs: Double
    public let residualErrorMs: Double
    public let suggestedDeltaMs: Double
    public let consistencyErrorMs: Double
    public let validBurstsOffset1: Int
    public let validBurstsOffset2: Int
    public let medianDeltaOffset1Ms: Double
    public let medianDeltaOffset2Ms: Double
}

public enum AcousticCalibrationError: Error, CustomStringConvertible, Sendable {
    case engineNotActive
    case localMutedOrZeroGain
    case microphonePermissionDenied
    case microphoneNotFound
    case microphoneStartFailed(OSStatus)
    case microphoneStopFailed(OSStatus)
    case chirpPlaybackFailed(String)
    case insufficientDualPeaks(offset1Count: Int, offset2Count: Int)
    case inconsistentMeasurements(String)
    case invalidConfiguration
    case unsupportedMicrophoneFormat
    case cancelled

    public var description: String {
        switch self {
        case .engineNotActive:
            return "Start dual output before running live acoustic calibration."
        case .localMutedOrZeroGain:
            return "Unmute local speakers and keep Local Gain above 5% before calibrating."
        case .microphonePermissionDenied:
            return "Microphone permission denied. Allow Microphone access in Privacy & Security > Microphone to calibrate."
        case .microphoneNotFound:
            return "No built-in or default microphone found."
        case .microphoneStartFailed(let st):
            return "Failed to start microphone capture: \(HALProber.statusString(st))"
        case .microphoneStopFailed(let st):
            return "Failed to close microphone capture: \(HALProber.statusString(st)). Calibration was not applied."
        case .chirpPlaybackFailed(let detail):
            return "Failed to play external calibration chirp: \(detail)"
        case .insufficientDualPeaks(let c1, let c2):
            return "Could not detect both HomePod and Mac speakers cleanly (detected \(c1) + \(c2) valid dual-peak bursts). Pause loud music or raise volume slightly and retry."
        case .inconsistentMeasurements(let detail):
            return "Calibration measurements were inconsistent (\(detail)). Ensure quiet room and both speakers audible."
        case .cancelled:
            return "Acoustic calibration cancelled."
        case .invalidConfiguration:
            return "Calibration requires finite delay values, positive ordered probe offsets, and 1–10 bursts."
        case .unsupportedMicrophoneFormat:
            return "Calibration requires a live microphone with native-endian Float32 PCM input."
        }
    }
}

/// Lock-free real-time microphone capture buffer (zero locks/allocations on CoreAudio RT input thread).
private final class MicCaptureBox: @unchecked Sendable {
    let maxSamples: Int
    let buffer: UnsafeMutablePointer<Float>
    let active = Atomic<Bool>(false)
    let inCallback = Atomic<Bool>(false)
    let count = Atomic<Int>(0)

    init(maxSamples: Int) {
        self.maxSamples = max(1, maxSamples)
        self.buffer = UnsafeMutablePointer<Float>.allocate(capacity: self.maxSamples)
        self.buffer.initialize(repeating: 0, count: self.maxSamples)
    }

    deinit {
        buffer.deinitialize(count: maxSamples)
        buffer.deallocate()
    }

    func arm() {
        active.store(false, ordering: .sequentiallyConsistent)
        while inCallback.load(ordering: .sequentiallyConsistent) {
            usleep(200)
        }
        count.store(0, ordering: .relaxed)
        active.store(true, ordering: .sequentiallyConsistent)
    }

    func finishAndCopy() -> [Float] {
        active.store(false, ordering: .sequentiallyConsistent)
        while inCallback.load(ordering: .sequentiallyConsistent) {
            usleep(200)
        }
        let n = min(maxSamples, max(0, count.load(ordering: .acquiring)))
        return Array(UnsafeBufferPointer(start: buffer, count: n))
    }
}

/// Pure C-convention lock-free microphone IOProc (never `@MainActor`-isolated, zero locks/allocations).
private func calMicIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inClientData else { return noErr }
    let box = Unmanaged<MicCaptureBox>.fromOpaque(inClientData).takeUnretainedValue()
    box.inCallback.store(true, ordering: .sequentiallyConsistent)
    defer { box.inCallback.store(false, ordering: .sequentiallyConsistent) }

    guard box.active.load(ordering: .sequentiallyConsistent) else { return noErr }
    let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
    guard let buf = abl.first, let mData = buf.mData, buf.mDataByteSize > 0 else { return noErr }
    let ch = max(1, Int(buf.mNumberChannels))
    let totalFloats = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
    let frames = totalFloats / ch
    let src = mData.assumingMemoryBound(to: Float.self)

    let base = box.count.load(ordering: .relaxed)
    if base < box.maxSamples {
        let toCopy = min(frames, box.maxSamples - base)
        let dst = box.buffer
        if ch == 1 {
            for i in 0..<toCopy {
                dst[base + i] = src[i]
            }
        } else {
            for i in 0..<toCopy {
                dst[base + i] = src[i * ch]
            }
        }
        box.count.store(base + toCopy, ordering: .releasing)
    }
    return noErr
}

/// Optional on-demand acoustic calibrator using an external playback PID (`/usr/bin/afplay`) so
/// `DualOutputEngine`'s self-excluding Process Tap captures the calibration chirp identically to user audio,
/// combined with a two-offset (`+75 ms`, `+125 ms`) dual-peak solver that eliminates comb-filtering and sign ambiguity.
///
/// Microphone is opened ONLY during an explicit user calibration request and closed immediately upon return.
public enum AcousticCalibrator {

    /// Solves the exact signed arrival residual (`t_local - t_homepod`) from unsigned dual-peak gaps
    /// measured at two distinct positive local delay probe offsets (`offset1Ms < offset2Ms`).
    ///
    /// Handles all three physical sign regimes:
    /// - `(+1, +1)`: local arrived after HomePod at both offsets
    /// - `(-1, -1)`: local arrived before HomePod at both offsets
    /// - `(-1, +1)`: local crossed HomePod between offset1 and offset2
    /// Rejects inconsistent/noisy room measurements where step error exceeds `maxConsistencyMs`.
    public static func solveTwoOffsetResidual(
        offset1Ms: Double,
        deltas1Ms: [Double],
        offset2Ms: Double,
        deltas2Ms: [Double],
        maxConsistencyMs: Double = 8.0
    ) -> TwoOffsetSolveResult? {
        guard !deltas1Ms.isEmpty, !deltas2Ms.isEmpty,
              offset1Ms.isFinite, offset2Ms.isFinite,
              maxConsistencyMs.isFinite, maxConsistencyMs >= 0 else { return nil }
        let expectedStep = offset2Ms - offset1Ms
        guard expectedStep > 10.0 else { return nil }

        // Reject offsets whose repeated bursts wildly disagree (e.g. [10, 140] accidentally averaging to 75!).
        guard let d1 = consistentMedian(deltas1Ms, maxSpreadMs: maxConsistencyMs),
              let d2 = consistentMedian(deltas2Ms, maxSpreadMs: maxConsistencyMs) else {
            return nil
        }
        guard d1.isFinite, d2.isFinite, d1 > 0, d2 > 0 else { return nil }

        let hypotheses: [(Double, Double)] = [
            (1.0, 1.0),
            (-1.0, -1.0),
            (-1.0, 1.0),
        ]

        var bestSign: (Double, Double) = (1.0, 1.0)
        var bestErr = Double.infinity

        for (a, b) in hypotheses {
            let obsStep = b * d2 - a * d1
            let err = abs(obsStep - expectedStep)
            if err < bestErr {
                bestErr = err
                bestSign = (a, b)
            }
        }

        guard bestErr <= maxConsistencyMs else {
            return nil
        }

        let isCrossing = (bestSign.0 < 0 && bestSign.1 > 0)
        // Stationary single-speaker room echo aliasing guard: if d1 == d2 == expectedStep / 2,
        // (-1, +1) falsely produces err == 0 even though the gap did not move with the delay offset!
        if isCrossing && abs(d2 - d1) < 2.0 {
            return nil
        }

        let e1 = bestSign.0 * d1 - offset1Ms
        let e2 = bestSign.1 * d2 - offset2Ms
        let residual = 0.5 * (e1 + e2)

        return TwoOffsetSolveResult(
            residualErrorMs: residual,
            suggestedTrimDeltaMs: -residual,
            consistencyErrorMs: bestErr,
            deltaAtOffset1Ms: d1,
            deltaAtOffset2Ms: d2,
            offset1Ms: offset1Ms,
            offset2Ms: offset2Ms,
            isCrossingRegime: isCrossing
        )
    }

    /// Confirms a `(-1, +1)` crossing-regime solve against a 3rd probe offset (`offset3Ms > offset2Ms`),
    /// mathematically eliminating stationary room-reflection false positives.
    public static func confirmCrossingWithThirdOffset(
        solved: TwoOffsetSolveResult,
        offset3Ms: Double,
        deltas3Ms: [Double],
        maxConsistencyMs: Double = 8.0
    ) -> Bool {
        guard offset3Ms.isFinite, solved.residualErrorMs.isFinite,
              maxConsistencyMs.isFinite, maxConsistencyMs >= 0,
              offset3Ms > solved.offset2Ms + 10.0,
              let d3 = consistentMedian(deltas3Ms, maxSpreadMs: maxConsistencyMs),
              d3.isFinite, d3 > 0 else {
            return false
        }
        let expectedD3 = abs(solved.residualErrorMs + offset3Ms)
        return abs(d3 - expectedD3) <= maxConsistencyMs
    }

    /// Encodes a mono float buffer as a standard 16-bit stereo PCM WAV file (44-byte RIFF header).
    public static func encodeStereoPCM16WAV(monoSamples: [Float], sampleRate: UInt32) -> Data {
        let numChannels: UInt16 = 2
        let bitsPerSample: UInt16 = 16
        let blockAlign: UInt16 = numChannels * (bitsPerSample / 8)
        let byteRate: UInt32 = sampleRate * UInt32(blockAlign)
        let dataBytes: UInt32 = UInt32(monoSamples.count) * UInt32(blockAlign)
        let chunkSize: UInt32 = 36 + dataBytes

        var data = Data(capacity: 44 + Int(dataBytes))
        func appendLE<T: FixedWidthInteger>(_ val: T) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLE(chunkSize)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLE(UInt32(16)) // PCM subchunk size
        appendLE(UInt16(1))  // AudioFormat = PCM
        appendLE(numChannels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLE(dataBytes)

        for s in monoSamples {
            let clamped = max(-1.0 as Float, min(1.0 as Float, s.isFinite ? s : 0))
            let int16Val = Int16((clamped * 32767.0).rounded())
            appendLE(int16Val) // L
            appendLE(int16Val) // R
        }
        return data
    }

    /// Runs live two-offset dual-output acoustic calibration using `/usr/bin/afplay` (separate PID so
    /// Process Tap captures it) and a short-lived built-in microphone IOProc.
    ///
    /// - Parameters:
    ///   - currentBaseDelayMs: Current `initialDelayMs` before calibration.
    ///   - setProbeOffsetMs: Closure invoked to temporarily add a probe offset (ms) to the live local delay.
    ///   - isCancelled: Atomic flag checked throughout execution for prompt cancellation.
    ///   - onProgress: Optional status log callback.
    public static func runLiveTwoOffsetCalibration(
        currentBaseDelayMs: Double,
        amplitude: Float = 0.30,
        offset1Ms: Double = 75.0,
        offset2Ms: Double = 125.0,
        burstsPerOffset: Int = 2,
        isCancelled: @Sendable () -> Bool,
        setProbeOffsetMs: @Sendable (Double) -> Void,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) throws -> AcousticCalibrationResult {
        if isCancelled() { throw AcousticCalibrationError.cancelled }
        guard currentBaseDelayMs.isFinite, abs(currentBaseDelayMs) <= 3000,
              amplitude.isFinite, amplitude > 0,
              offset1Ms.isFinite, offset2Ms.isFinite, offset1Ms > 0,
              offset2Ms - offset1Ms > 10, offset2Ms <= 1000,
              (1...10).contains(burstsPerOffset) else {
            throw AcousticCalibrationError.invalidConfiguration
        }
        let amplitude = min(0.30, amplitude)
        // The caller's generation guard determines whether this request still owns the live offset.
        defer { setProbeOffsetMs(0) }

        func pause(_ seconds: Double) throws {
            let deadline = ProcessInfo.processInfo.systemUptime + seconds
            while ProcessInfo.processInfo.systemUptime < deadline {
                if isCancelled() { throw AcousticCalibrationError.cancelled }
                Thread.sleep(forTimeInterval: min(0.01, max(0, deadline - ProcessInfo.processInfo.systemUptime)))
            }
            if isCancelled() { throw AcousticCalibrationError.cancelled }
        }

        // 1. Request microphone permission ONLY when user explicitly initiates calibration (cancellable!)
        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        switch authStatus {
        case .authorized:
            break
        case .denied, .restricted:
            throw AcousticCalibrationError.microphonePermissionDenied
        case .notDetermined:
            let micDone = Atomic<Bool>(false)
            let micGranted = Atomic<Bool>(false)
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                micGranted.store(ok, ordering: .releasing)
                micDone.store(true, ordering: .releasing)
            }
            let authDeadline = ProcessInfo.processInfo.systemUptime + 20.0
            while !micDone.load(ordering: .acquiring) {
                if isCancelled() { throw AcousticCalibrationError.cancelled }
                if ProcessInfo.processInfo.systemUptime >= authDeadline { break }
                usleep(50_000)
            }
            guard micDone.load(ordering: .acquiring) && micGranted.load(ordering: .acquiring) else {
                throw AcousticCalibrationError.microphonePermissionDenied
            }
        @unknown default:
            throw AcousticCalibrationError.microphonePermissionDenied
        }
        if isCancelled() { throw AcousticCalibrationError.cancelled }

        // 2. Locate built-in microphone (or default input)
        let snap = HALProber.snapshot()
        guard let micDev = snap.devices.first(where: { $0.uid == "BuiltInMicrophoneDevice" && $0.isAlive && $0.inputChannels > 0 })
            ?? snap.devices.first(where: { $0.isDefaultInput && $0.isAlive && $0.inputChannels > 0 }) else {
            throw AcousticCalibrationError.microphoneNotFound
        }
        guard let micStream = micDev.streamsInput.first,
              let micFormat = micStream.virtualFormat,
              micFormat.formatID == "lpcm", micFormat.isFloat,
              micFormat.bitsPerChannel == 32, micFormat.channelsPerFrame > 0,
              (micFormat.formatFlags & kAudioFormatFlagIsBigEndian) == 0,
              micFormat.bytesPerFrame == 4 * (micFormat.isNonInterleaved ? 1 : micFormat.channelsPerFrame),
              micFormat.sampleRate.isFinite, (8_000...384_000).contains(micFormat.sampleRate) else {
            throw AcousticCalibrationError.unsupportedMicrophoneFormat
        }
        let micSR = micFormat.sampleRate

        // 3. Build temporary WAV file for external `/usr/bin/afplay` playback (separate PID -> tapped!)
        let chirpSR = 48_000.0
        let chirpTemplateOut = AcousticCorrelator.generateLogChirp(
            sampleRate: chirpSR,
            durationSeconds: 0.12,
            fStart: 700.0,
            fEnd: 4200.0,
            amplitude: amplitude
        )
        let chirpTemplateMic = AcousticCorrelator.generateLogChirp(
            sampleRate: micSR,
            durationSeconds: 0.12,
            fStart: 700.0,
            fEnd: 4200.0,
            amplitude: amplitude
        )
        let padSamples = Int(chirpSR * 0.04)
        let padded = [Float](repeating: 0, count: padSamples) + chirpTemplateOut + [Float](repeating: 0, count: padSamples)
        let wavData = encodeStereoPCM16WAV(monoSamples: padded, sampleRate: UInt32(chirpSR))
        let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("airsync-cal-\(UUID().uuidString).wav")
        do {
            try wavData.write(to: tmpURL, options: .atomic)
        } catch {
            throw AcousticCalibrationError.chirpPlaybackFailed("Could not write temporary WAV: \(error)")
        }
        defer {
            try? FileManager.default.removeItem(at: tmpURL)
        }

        // 4. Open temporary microphone IOProc (closed unconditionally in `defer`!)
        let recordSeconds = 1.45
        let box = MicCaptureBox(maxSamples: Int(micSR * recordSeconds))
        let clientPtr = Unmanaged.passRetained(box).toOpaque()
        var micProcID: AudioDeviceIOProcID?
        let cSt = AudioDeviceCreateIOProcID(micDev.objectID, calMicIOProc, clientPtr, &micProcID)
        guard cSt == noErr, let validMicProc = micProcID else {
            Unmanaged<MicCaptureBox>.fromOpaque(clientPtr).release()
            throw AcousticCalibrationError.microphoneStartFailed(cSt)
        }
        var micCleanupCompleted = false
        func cleanupMicrophone() -> OSStatus {
            guard !micCleanupCompleted else { return noErr }
            box.active.store(false, ordering: .sequentiallyConsistent)
            AudioDeviceStop(micDev.objectID, validMicProc)
            let destroyStatus = AudioDeviceDestroyIOProcID(micDev.objectID, validMicProc)
            if destroyStatus == noErr {
                micCleanupCompleted = true
                Unmanaged<MicCaptureBox>.fromOpaque(clientPtr).release()
            }
            return destroyStatus
        }
        defer {
            let destroyStatus = cleanupMicrophone()
            if destroyStatus != noErr {
                // Never free clientData while HAL may still call it. The inactive context is
                // intentionally retained on an OS teardown failure, and the failure is visible.
                onProgress?("Microphone IOProc teardown failed: \(HALProber.statusString(destroyStatus)); inactive callback context retained for safety.")
            }
        }
        if isCancelled() { throw AcousticCalibrationError.cancelled }
        let sSt = AudioDeviceStart(micDev.objectID, validMicProc)
        guard sSt == noErr else {
            throw AcousticCalibrationError.microphoneStartFailed(sSt)
        }

        func captureBursts(probeOffsetMs: Double) throws -> [Double] {
            if isCancelled() { throw AcousticCalibrationError.cancelled }
            setProbeOffsetMs(probeOffsetMs)
            // Wait 120 ms for raised-cosine delay crossfade to finish settling
            try pause(0.12)

            var deltas: [Double] = []
            let minSep = max(25.0, min(abs(probeOffsetMs) * 0.40, 38.0))

            for b in 1...max(1, burstsPerOffset) {
                if isCancelled() { throw AcousticCalibrationError.cancelled }
                guard HALProber.getASBD(micStream.streamID, selector: kAudioStreamPropertyVirtualFormat) == micFormat else {
                    throw AcousticCalibrationError.unsupportedMicrophoneFormat
                }
                box.arm()

                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
                proc.arguments = [tmpURL.path]
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                do {
                    try proc.run()
                } catch {
                    _ = box.finishAndCopy()
                    throw AcousticCalibrationError.chirpPlaybackFailed("\(error)")
                }

                func terminateAndReap(_ p: Process) {
                    if p.isRunning {
                        p.terminate()
                        let killDeadline = ProcessInfo.processInfo.systemUptime + 0.3
                        while p.isRunning && ProcessInfo.processInfo.systemUptime < killDeadline {
                            usleep(10_000)
                        }
                        if p.isRunning {
                            kill(p.processIdentifier, SIGKILL)
                        }
                    }
                    // Foundation reaps Process asynchronously. Never block this cancellation path
                    // in waitUntilExit() if the OS is delayed in delivering process termination.
                }

                let deadline = ProcessInfo.processInfo.systemUptime + recordSeconds
                while ProcessInfo.processInfo.systemUptime < deadline {
                    if isCancelled() {
                        terminateAndReap(proc)
                        _ = box.finishAndCopy()
                        throw AcousticCalibrationError.cancelled
                    }
                    usleep(10_000)
                }
                let playbackFinished = !proc.isRunning
                terminateAndReap(proc)

                let recording = box.finishAndCopy()
                if isCancelled() { throw AcousticCalibrationError.cancelled }
                guard playbackFinished, proc.terminationStatus == 0 else {
                    throw AcousticCalibrationError.chirpPlaybackFailed("afplay failed or exceeded its capture window")
                }
                guard HALProber.getASBD(micStream.streamID, selector: kAudioStreamPropertyVirtualFormat) == micFormat else {
                    throw AcousticCalibrationError.unsupportedMicrophoneFormat
                }
                let peaks = AcousticCorrelator.correlate(
                    recording: recording,
                    template: chirpTemplateMic,
                    sampleRate: micSR,
                    maxPeaks: 2,
                    minSeparationMs: minSep,
                    minSNR: 5.5
                )
                if peaks.count >= 2 {
                    let delta = peaks[1].lagMs - peaks[0].lagMs
                    deltas.append(delta)
                    onProgress?(String(
                        format: "Calibration probe %+.0fms burst %d/%d: dual-peak Δ=%.2fms (SNR=%.1f, %.1f)",
                        probeOffsetMs, b, burstsPerOffset, delta, peaks[0].snr, peaks[1].snr
                    ))
                } else {
                    onProgress?(String(
                        format: "Calibration probe %+.0fms burst %d/%d: only %d peak(s) detected",
                        probeOffsetMs, b, burstsPerOffset, peaks.count
                    ))
                }

                if b < burstsPerOffset {
                    try pause(0.25)
                }
            }
            return deltas
        }

        onProgress?("Acoustic calibration started (low-volume chirp via external player + temporary mic)...")
        let deltas1 = try captureBursts(probeOffsetMs: offset1Ms)
        let deltas2 = try captureBursts(probeOffsetMs: offset2Ms)

        let requiredBursts = max(1, min(burstsPerOffset, max(2, (burstsPerOffset + 1) / 2)))
        guard deltas1.count >= requiredBursts && deltas2.count >= requiredBursts else {
            throw AcousticCalibrationError.insufficientDualPeaks(offset1Count: deltas1.count, offset2Count: deltas2.count)
        }

        guard let solved = solveTwoOffsetResidual(
            offset1Ms: offset1Ms,
            deltas1Ms: deltas1,
            offset2Ms: offset2Ms,
            deltas2Ms: deltas2,
            maxConsistencyMs: 8.0
        ) else {
            throw AcousticCalibrationError.inconsistentMeasurements(
                String(format: "Δ(+%.0f)=%.2fms, Δ(+%.0f)=%.2fms", offset1Ms, median(deltas1), offset2Ms, median(deltas2))
            )
        }

        if solved.isCrossingRegime {
            let offset3Ms = offset2Ms + 45.0
            onProgress?(String(format: "Crossing regime detected; confirming with 3rd probe offset (+%.0fms)...", offset3Ms))
            let deltas3 = try captureBursts(probeOffsetMs: offset3Ms)
            guard deltas3.count >= requiredBursts,
                  confirmCrossingWithThirdOffset(solved: solved, offset3Ms: offset3Ms, deltas3Ms: deltas3, maxConsistencyMs: 8.0) else {
                throw AcousticCalibrationError.inconsistentMeasurements(
                    String(format: "3rd-offset crossing check failed at +%.0fms (possible room reflection)", offset3Ms)
                )
            }
        }

        if isCancelled() { throw AcousticCalibrationError.cancelled }
        let newBase = currentBaseDelayMs + solved.suggestedTrimDeltaMs
        let cleanupStatus = cleanupMicrophone()
        guard cleanupStatus == noErr else {
            throw AcousticCalibrationError.microphoneStopFailed(cleanupStatus)
        }
        if isCancelled() { throw AcousticCalibrationError.cancelled }
        return AcousticCalibrationResult(
            previousBaseDelayMs: currentBaseDelayMs,
            newBaseDelayMs: newBase,
            residualErrorMs: solved.residualErrorMs,
            suggestedDeltaMs: solved.suggestedTrimDeltaMs,
            consistencyErrorMs: solved.consistencyErrorMs,
            validBurstsOffset1: deltas1.count,
            validBurstsOffset2: deltas2.count,
            medianDeltaOffset1Ms: solved.deltaAtOffset1Ms,
            medianDeltaOffset2Ms: solved.deltaAtOffset2Ms
        )
    }

    private static func consistentMedian(_ values: [Double], maxSpreadMs: Double) -> Double? {
        let valid = values.filter { $0.isFinite && $0 > 0 }.sorted()
        guard !valid.isEmpty else { return nil }
        if valid.count == 1 {
            return valid[0]
        }
        if valid.count == 2 {
            guard (valid[1] - valid[0]) <= maxSpreadMs else { return nil }
            return 0.5 * (valid[0] + valid[1])
        }
        let m = median(valid)
        let inliers = valid.filter { abs($0 - m) <= maxSpreadMs }
        guard inliers.count >= (valid.count + 1) / 2 else { return nil }
        return median(inliers)
    }

    private static func median(_ values: [Double]) -> Double {
        let s = values.sorted()
        guard !s.isEmpty else { return 0 }
        let mid = s.count / 2
        if s.count % 2 == 1 {
            return s[mid]
        }
        return 0.5 * (s[mid - 1] + s[mid])
    }
}
