import AirSyncCore
import AVFoundation
import CoreAudio
import Foundation
import Synchronization

// Mach timebase helper
private let machTimebase: mach_timebase_info_data_t = {
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    return tb
}()

private func hostTicksToMs(_ deltaTicks: Int64) -> Double {
    Double(deltaTicks) * Double(machTimebase.numer) / Double(machTimebase.denom) / 1_000_000.0
}

struct BenchTrial: Codable {
    let trial: Int
    let mode: String
    let coldStart: Bool
    let deviceStartDurationMs: Double?
    let peakCount: Int
    let peaksMsFromSubmit: [Double]
    let peaksMsFromScheduledOutput: [Double]
    let peaksSNR: [Double]
    let peaksMagnitude: [Double]
    let submitToScheduledMs: Double
}

struct BenchReport: Codable {
    let timestampISO8601: String
    let targetDeviceName: String
    let targetDeviceUID: String
    let targetSampleRate: Double
    let targetStreamLatencyFrames: UInt32
    let targetDeviceLatencyFrames: UInt32
    let targetSafetyOffsetFrames: UInt32
    let targetBufferFrames: UInt32
    let inputDeviceName: String
    let inputDeviceUID: String
    let inputSampleRate: Double
    let amplitude: Float
    let chirpDurationMs: Double
    let maxPeaks: Int
    let minSeparationMs: Double
    let probeOffsetMs: Double?
    let trials: [BenchTrial]
    let summaryPrimarySubmitMs: SummaryStats?
    let summaryPrimaryScheduledMs: SummaryStats?
    let summaryDualPeakDeltaMs: SummaryStats?
    let summarySingleOffsetSeparationDeviationMs: SummaryStats?
}

struct SummaryStats: Codable {
    let count: Int
    let min: Double
    let p50: Double
    let p95: Double
    let max: Double
    let mean: Double
}

func computeStats(_ values: [Double]) -> SummaryStats? {
    guard !values.isEmpty else { return nil }
    let s = values.sorted()
    func pct(_ p: Double) -> Double {
        let idx = p * Double(s.count - 1)
        let lo = Int(floor(idx))
        let hi = Int(ceil(idx))
        if lo == hi { return s[lo] }
        return s[lo] + (s[hi] - s[lo]) * (idx - Double(lo))
    }
    let mean = s.reduce(0, +) / Double(s.count)
    return SummaryStats(count: s.count, min: s.first!, p50: pct(0.5), p95: pct(0.95), max: s.last!, mean: mean)
}

/// Shared real-time safe state for a single acoustic probe burst.
final class ProbeState: @unchecked Sendable {
    let lock = NSLock()
    let chirp: [Float]
    let sampleRate: Double
    let maxRecordSamples: Int

    var recording: [Float]
    var recordingActive = false
    var recordedCount = 0
    var recordStartHostTime: UInt64 = 0
    var recordStartNowHostTime: UInt64 = 0

    var playActive = false
    var playOffset = 0
    var submitHostTime: UInt64 = 0
    var scheduledOutputHostTime: UInt64 = 0
    var outputCallbacksSeen = 0
    var timestampsValid = true

    init(chirp: [Float], sampleRate: Double, recordSeconds: Double) {
        self.chirp = chirp
        self.sampleRate = sampleRate
        self.maxRecordSamples = Int(sampleRate * recordSeconds)
        self.recording = [Float](repeating: 0, count: self.maxRecordSamples)
    }

    func armBurst() {
        lock.lock()
        recordedCount = 0
        recordStartHostTime = 0
        recordStartNowHostTime = 0
        submitHostTime = 0
        scheduledOutputHostTime = 0
        playOffset = 0
        timestampsValid = true
        recordingActive = true
        playActive = true
        lock.unlock()
    }

    func disarm() {
        lock.lock()
        recordingActive = false
        playActive = false
        lock.unlock()
    }
}

private nonisolated func inputIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inClientData else { return noErr }
    let state = Unmanaged<ProbeState>.fromOpaque(inClientData).takeUnretainedValue()
    let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
    guard let buf = abl.first, let mData = buf.mData, buf.mDataByteSize > 0 else { return noErr }
    let channels = max(1, Int(buf.mNumberChannels))
    let totalFloats = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
    let frameCount = totalFloats / channels
    let src = mData.assumingMemoryBound(to: Float.self)

    state.lock.lock()
    if state.recordingActive && state.recordedCount < state.maxRecordSamples {
        if state.recordedCount == 0 {
            let validInHT = inInputTime.pointee.mFlags.contains(.hostTimeValid) && inInputTime.pointee.mHostTime > 0
            state.timestampsValid = state.timestampsValid && validInHT
            state.recordStartHostTime = validInHT ? inInputTime.pointee.mHostTime : inNow.pointee.mHostTime
            state.recordStartNowHostTime = inNow.pointee.mHostTime
        }
        let toCopy = min(frameCount, state.maxRecordSamples - state.recordedCount)
        let base = state.recordedCount
        if channels == 1 {
            for i in 0..<toCopy {
                state.recording[base + i] = src[i]
            }
        } else {
            for i in 0..<toCopy {
                state.recording[base + i] = src[i * channels]
            }
        }
        state.recordedCount += toCopy
    }
    state.lock.unlock()
    return noErr
}

private nonisolated func outputIOProc(
    _ inDevice: AudioObjectID,
    _ inNow: UnsafePointer<AudioTimeStamp>,
    _ inInputData: UnsafePointer<AudioBufferList>,
    _ inInputTime: UnsafePointer<AudioTimeStamp>,
    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
    _ inClientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inClientData else { return noErr }
    let state = Unmanaged<ProbeState>.fromOpaque(inClientData).takeUnretainedValue()
    let abl = UnsafeMutableAudioBufferListPointer(outOutputData)
    guard !abl.isEmpty else { return noErr }

    let firstBuf = abl[0]
    let channelsPerFirstBuf = max(1, Int(firstBuf.mNumberChannels))
    let frameCount = (Int(firstBuf.mDataByteSize) / MemoryLayout<Float>.size) / channelsPerFirstBuf

    // Zero all buffers first
    for b in abl {
        if let ptr = b.mData {
            memset(ptr, 0, Int(b.mDataByteSize))
        }
    }

    guard firstBuf.mData != nil, frameCount > 0 else { return noErr }
    state.lock.lock()
    state.outputCallbacksSeen += 1
    if state.playActive {
        if state.playOffset == 0 {
            state.submitHostTime = inNow.pointee.mHostTime
            let validOutHT = inOutputTime.pointee.mFlags.contains(.hostTimeValid) && inOutputTime.pointee.mHostTime > 0
            state.timestampsValid = state.timestampsValid && validOutHT
                && inNow.pointee.mFlags.contains(.hostTimeValid) && inNow.pointee.mHostTime > 0
            state.scheduledOutputHostTime = validOutHT ? inOutputTime.pointee.mHostTime : inNow.pointee.mHostTime
        }
        let remaining = state.chirp.count - state.playOffset
        let toWrite = min(frameCount, remaining)
        if toWrite > 0 {
            if abl.count == 1 && channelsPerFirstBuf >= 2 {
                // Interleaved stereo/multi-ch
                let dst = firstBuf.mData!.assumingMemoryBound(to: Float.self)
                for f in 0..<toWrite {
                    let s = state.chirp[state.playOffset + f]
                    for ch in 0..<channelsPerFirstBuf {
                        dst[f * channelsPerFirstBuf + ch] = s
                    }
                }
            } else {
                // Non-interleaved buffers — clamp to each buffer's own byte capacity!
                for b in abl {
                    guard let mData = b.mData, b.mDataByteSize > 0 else { continue }
                    let dst = mData.assumingMemoryBound(to: Float.self)
                    let ch = max(1, Int(b.mNumberChannels))
                    let bufFrames = (Int(b.mDataByteSize) / MemoryLayout<Float>.size) / ch
                    let n = min(toWrite, bufFrames)
                    for f in 0..<n {
                        let s = state.chirp[state.playOffset + f]
                        for c in 0..<ch {
                            dst[f * ch + c] = s
                        }
                    }
                }
            }
            state.playOffset += toWrite
        }
        if state.playOffset >= state.chirp.count {
            state.playActive = false
        }
    }
    state.lock.unlock()
    return noErr
}

final class BenchCancellation: @unchecked Sendable {
    private let cancelled = Atomic<Bool>(false)
    var isCancelled: Bool { cancelled.load(ordering: .acquiring) }
    func cancel() { cancelled.store(true, ordering: .releasing) }
}

nonisolated func installProbeSignals(_ cancellation: BenchCancellation) -> [DispatchSourceSignal] {
    let queue = DispatchQueue(label: "com.airsync.acoustic-bench.signals")
    return [SIGINT, SIGTERM].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
        source.setEventHandler { cancellation.cancel() }
        source.resume()
        return source
    }
}

/// DispatchQueue.sync can execute inline on the caller thread. An explicit asynchronous job
/// guarantees the native TCC-blocking APIs run on a worker; the command-line caller only waits.
private final class ProbeDriverCall: @unchecked Sendable {
    private let operation: () -> (OSStatus, AudioDeviceIOProcID?)
    private let completion = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var result: (OSStatus, AudioDeviceIOProcID?)?

    init(_ operation: @escaping () -> (OSStatus, AudioDeviceIOProcID?)) { self.operation = operation }
    func run() {
        let value = operation()
        lock.lock(); result = value; lock.unlock()
        completion.signal()
    }
    func wait() -> (OSStatus, AudioDeviceIOProcID?) {
        completion.wait()
        lock.lock(); defer { lock.unlock() }
        return result!
    }
}

private nonisolated func performProbeDriverCall(
    _ operation: @escaping () -> (OSStatus, AudioDeviceIOProcID?)
) -> (OSStatus, AudioDeviceIOProcID?) {
    let request = ProbeDriverCall(operation)
    DispatchQueue.global(qos: .userInitiated).async { request.run() }
    return request.wait()
}

nonisolated func createProbeIOProc(device: AudioDeviceID, callback: AudioDeviceIOProc,
                                  state: ProbeState) -> (OSStatus, AudioDeviceIOProcID?) {
    performProbeDriverCall {
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcID(device, callback, Unmanaged.passUnretained(state).toOpaque(), &proc)
        return (status, proc)
    }
}

nonisolated func startProbeDevice(_ device: AudioDeviceID, _ proc: AudioDeviceIOProcID) -> OSStatus {
    performProbeDriverCall { (AudioDeviceStart(device, proc), nil) }.0
}

func probePause(_ seconds: Double, cancellation: BenchCancellation) -> Bool {
    let deadline = ProcessInfo.processInfo.systemUptime + seconds
    while ProcessInfo.processInfo.systemUptime < deadline {
        if cancellation.isCancelled { return false }
        Thread.sleep(forTimeInterval: min(0.02, max(0, deadline - ProcessInfo.processInfo.systemUptime)))
    }
    return !cancellation.isCancelled
}

// Parse CLI args
let args = Array(CommandLine.arguments.dropFirst())
func argValue(_ flag: String) -> String? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

if args.contains("--help") || args.contains("-h") {
    print("acoustic-bench --target default|builtin|airplay|UID --reps N --gap SECONDS --record-sec SECONDS --amplitude (0,0.30] --chirp-ms MS --max-peaks N --min-snr N --probe-offset-ms MS --min-sep-ms MS --fstart HZ --fend HZ --cold --json-out PATH")
    exit(0)
}
let valueOptions: Set<String> = ["--target", "--reps", "--gap", "--record-sec", "--amplitude", "--chirp-ms",
    "--max-peaks", "--min-snr", "--probe-offset-ms", "--min-sep-ms", "--json-out", "--fstart", "--fend"]
let integerOptions: Set<String> = ["--reps", "--max-peaks"]
let numericOptions = valueOptions.subtracting(["--target", "--json-out"])
var seen: Set<String> = []
var argumentIndex = 0
while argumentIndex < args.count {
    let flag = args[argumentIndex]
    guard seen.insert(flag).inserted else {
        fputs("ERROR: Repeated option '\(flag)'.\n", stderr); exit(2)
    }
    if flag == "--cold" { argumentIndex += 1; continue }
    guard valueOptions.contains(flag), argumentIndex + 1 < args.count,
          !args[argumentIndex + 1].hasPrefix("--"), !args[argumentIndex + 1].isEmpty else {
        fputs("ERROR: Unknown option or missing value: \(flag).\n", stderr); exit(2)
    }
    let raw = args[argumentIndex + 1]
    if numericOptions.contains(flag) {
        guard let value = Double(raw), value.isFinite,
              !integerOptions.contains(flag) || Int(raw) != nil else {
            fputs("ERROR: Invalid numeric value for \(flag): \(raw).\n", stderr); exit(2)
        }
    }
    argumentIndex += 2
}

let targetArg = argValue("--target") ?? "default" // default | builtin | airplay | <UID>
let reps = Int(argValue("--reps") ?? "5") ?? 5
let gapSec = Double(argValue("--gap") ?? "1.2") ?? 1.2
let recordSec = Double(argValue("--record-sec") ?? "1.2") ?? 1.2
let amplitude = Float(argValue("--amplitude") ?? "0.25") ?? 0.25
let chirpMs = Double(argValue("--chirp-ms") ?? "120") ?? 120.0
let maxPeaks = Int(argValue("--max-peaks") ?? "2") ?? 2
let minSNR = Double(argValue("--min-snr") ?? "6.0") ?? 6.0
let probeOffsetMs = argValue("--probe-offset-ms").flatMap(Double.init)
let minSepMs: Double
if let explicitSep = argValue("--min-sep-ms").flatMap(Double.init) {
    minSepMs = explicitSep
} else if let po = probeOffsetMs {
    // Mask early room reflections (~15-25 ms from loud local speaker) while resolving probe-offset peak cleanly
    minSepMs = max(25.0, min(abs(po) * 0.45, 40.0))
} else {
    minSepMs = 12.0
}
let stopBetween = args.contains("--cold")
let jsonOut = argValue("--json-out")
let fStart = Double(argValue("--fstart") ?? "700") ?? 700.0
let fEnd = Double(argValue("--fend") ?? "4200") ?? 4200.0

guard reps > 0, reps <= 100, gapSec.isFinite, gapSec >= 0, gapSec <= 60,
      recordSec.isFinite, recordSec >= 0.1, recordSec <= 10,
      amplitude.isFinite, amplitude > 0, amplitude <= 0.30,
      chirpMs.isFinite, chirpMs > 0, chirpMs <= recordSec * 1000,
      maxPeaks > 0, maxPeaks <= 8, minSNR.isFinite, minSNR >= 0, minSNR <= 1_000_000,
      minSepMs.isFinite, minSepMs > 0, minSepMs <= recordSec * 1000, fStart.isFinite, fEnd.isFinite,
      fStart > 0, fEnd > fStart, probeOffsetMs?.isFinite != false,
      probeOffsetMs.map({ abs($0) <= 3000 }) != false else {
    fputs("ERROR: Invalid probe parameters; amplitude must be in (0, 0.30] and durations must be bounded and finite.\n", stderr)
    exit(2)
}

let cancellation = BenchCancellation()
let signalSources = installProbeSignals(cancellation)
defer { signalSources.forEach { $0.cancel() } }

// Request microphone permission
let micSema = DispatchSemaphore(value: 0)
let micGranted = Atomic<Bool>(false)
AVCaptureDevice.requestAccess(for: .audio) { ok in
    micGranted.store(ok, ordering: .releasing)
    micSema.signal()
}
let permissionDeadline = ProcessInfo.processInfo.systemUptime + 15
var permissionReturned = false
while ProcessInfo.processInfo.systemUptime < permissionDeadline && !cancellation.isCancelled {
    if micSema.wait(timeout: .now() + 0.1) == .success { permissionReturned = true; break }
}
if cancellation.isCancelled { exit(130) }
guard permissionReturned else {
    fputs("ERROR: Microphone permission request timed out; no probe was started.\n", stderr)
    exit(2)
}
if !micGranted.load(ordering: .acquiring) {
    fputs("ERROR: Microphone permission denied (AVCaptureDevice.requestAccess == false).\n", stderr)
    exit(2)
}

let snap = HALProber.snapshot()
let outDevInfo: HALDeviceInfo?
switch targetArg.lowercased() {
case "default":
    outDevInfo = snap.devices.first(where: { $0.isDefaultOutput })
case "builtin":
    outDevInfo = snap.devices.first(where: { $0.uid == "BuiltInSpeakerDevice" })
case "airplay":
    outDevInfo = snap.devices.first(where: { $0.transportRaw == kAudioDeviceTransportTypeAirPlay && $0.isDefaultOutput && $0.outputChannels > 0 && $0.isAlive })
default:
    outDevInfo = snap.devices.first(where: { $0.uid == targetArg })
}

guard let targetDev = outDevInfo else {
    fputs("ERROR: Could not resolve target device '\(targetArg)'.\n", stderr)
    exit(1)
}
guard let inDev = snap.devices.first(where: { $0.uid == "BuiltInMicrophoneDevice" }) ?? snap.devices.first(where: { $0.isDefaultInput }) else {
    fputs("ERROR: Could not resolve microphone input device.\n", stderr)
    exit(1)
}

let outSR = targetDev.nominalSampleRate
let inSR = inDev.nominalSampleRate
guard targetDev.isAlive, inDev.isAlive, outSR.isFinite, inSR.isFinite,
      outSR >= 8000, outSR <= 384000, inSR >= 8000, inSR <= 384000,
      fEnd < min(outSR, inSR) / 2,
      !targetDev.streamsOutput.isEmpty, !inDev.streamsInput.isEmpty,
      (targetDev.streamsOutput + inDev.streamsInput).allSatisfy({ stream in
          guard let format = stream.virtualFormat else { return false }
          return format.formatID == "lpcm" && format.isFloat && format.bitsPerChannel == 32
              && format.formatFlags & kAudioFormatFlagIsBigEndian == 0
              && format.channelsPerFrame > 0 && format.framesPerPacket == 1
              && format.bytesPerFrame == (format.isNonInterleaved ? 4 : 4 * format.channelsPerFrame)
      }) else {
    fputs("ERROR: Probe requires live, native-endian Float32 PCM streams and valid sample rates.\n", stderr)
    exit(2)
}
print("acoustic-bench target : \(targetDev.name) (id=\(targetDev.objectID), uid=\(targetDev.uid), sr=\(Int(outSR)), streamLat=\(targetDev.primaryOutputStreamLatency ?? 0)f, devLat=\(targetDev.deviceLatencyOutput ?? 0)f, safety=\(targetDev.safetyOffsetOutput ?? 0)f, buf=\(targetDev.bufferFrameSizeOutput ?? 0)f)")
print("acoustic-bench input  : \(inDev.name) (id=\(inDev.objectID), sr=\(Int(inSR)))")
print("acoustic-bench config : reps=\(reps), cold=\(stopBetween), amp=\(amplitude), chirp=\(chirpMs)ms (\(Int(fStart))-\(Int(fEnd))Hz), record=\(recordSec)s, gap=\(gapSec)s")

let chirpOut = AcousticCorrelator.generateLogChirp(
    sampleRate: outSR,
    durationSeconds: chirpMs / 1000.0,
    fStart: fStart,
    fEnd: fEnd,
    amplitude: amplitude
)
let chirpIn = AcousticCorrelator.generateLogChirp(
    sampleRate: inSR,
    durationSeconds: chirpMs / 1000.0,
    fStart: fStart,
    fEnd: fEnd,
    amplitude: amplitude
)

let state = ProbeState(chirp: chirpOut, sampleRate: inSR, recordSeconds: recordSec)

// Start input device
let (stInCreate, inProcID) = createProbeIOProc(device: inDev.objectID, callback: inputIOProc, state: state)
guard stInCreate == noErr, let validInProc = inProcID else {
    if let inProcID { _ = AudioDeviceDestroyIOProcID(inDev.objectID, inProcID) }
    fputs("ERROR: Input IOProc create failed: \(HALProber.statusString(stInCreate))\n", stderr)
    exit(1)
}
if cancellation.isCancelled {
    AudioDeviceDestroyIOProcID(inDev.objectID, validInProc)
    exit(130)
}
let stInStart = startProbeDevice(inDev.objectID, validInProc)
guard stInStart == noErr else {
    AudioDeviceDestroyIOProcID(inDev.objectID, validInProc)
    fputs("ERROR: Input AudioDeviceStart failed: \(HALProber.statusString(stInStart))\n", stderr)
    exit(1)
}

let (stOutCreate, outProcID) = createProbeIOProc(device: targetDev.objectID, callback: outputIOProc, state: state)
guard stOutCreate == noErr, let validOutProc = outProcID else {
    if let outProcID { _ = AudioDeviceDestroyIOProcID(targetDev.objectID, outProcID) }
    AudioDeviceStop(inDev.objectID, validInProc)
    AudioDeviceDestroyIOProcID(inDev.objectID, validInProc)
    fputs("ERROR: Output IOProc create failed: \(HALProber.statusString(stOutCreate))\n", stderr)
    exit(1)
}
var audioCleaned = false
var audioCleanupFailed = false
let cleanupAudio: () -> Void = {
    guard !audioCleaned else { return }
    audioCleaned = true
    state.disarm()
    _ = AudioDeviceStop(targetDev.objectID, validOutProc)
    let outStatus = AudioDeviceDestroyIOProcID(targetDev.objectID, validOutProc)
    _ = AudioDeviceStop(inDev.objectID, validInProc)
    let inStatus = AudioDeviceDestroyIOProcID(inDev.objectID, validInProc)
    audioCleanupFailed = [outStatus, inStatus].contains { $0 != noErr && $0 != kAudioHardwareBadObjectError && $0 != kAudioHardwareBadDeviceError }
    if audioCleanupFailed { fputs("ERROR: HAL did not release every probe IOProc.\n", stderr) }
}
defer { cleanupAudio() }
if cancellation.isCancelled { cleanupAudio(); exit(130) }

func probeDevicesUnchanged() -> Bool {
    guard HALProber.getString(targetDev.objectID, selector: kAudioDevicePropertyDeviceUID).0 == targetDev.uid,
          HALProber.getString(inDev.objectID, selector: kAudioDevicePropertyDeviceUID).0 == inDev.uid,
          HALProber.getUInt32(targetDev.objectID, selector: kAudioDevicePropertyDeviceIsAlive).0 == 1,
          HALProber.getUInt32(inDev.objectID, selector: kAudioDevicePropertyDeviceIsAlive).0 == 1,
          HALProber.getFloat64(targetDev.objectID, selector: kAudioDevicePropertyNominalSampleRate).0 == outSR,
          HALProber.getFloat64(inDev.objectID, selector: kAudioDevicePropertyNominalSampleRate).0 == inSR,
          HALProber.probeStreams(targetDev.objectID, scope: kAudioDevicePropertyScopeOutput).map(\.virtualFormat)
            == targetDev.streamsOutput.map(\.virtualFormat),
          HALProber.probeStreams(inDev.objectID, scope: kAudioDevicePropertyScopeInput).map(\.virtualFormat)
            == inDev.streamsInput.map(\.virtualFormat) else { return false }
    if targetArg.lowercased() == "default" || targetArg.lowercased() == "airplay" {
        return HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice) == targetDev.objectID
    }
    return true
}

func startOutput() -> (OSStatus, Double) {
    let t0 = mach_absolute_time()
    let st = startProbeDevice(targetDev.objectID, validOutProc)
    let t1 = mach_absolute_time()
    return (st, hostTicksToMs(Int64(t1 &- t0)))
}

if !stopBetween {
    let (st, startMs) = startOutput()
    guard st == noErr else {
        cleanupAudio()
        fputs("ERROR: Output AudioDeviceStart failed: \(HALProber.statusString(st))\n", stderr)
        exit(1)
    }
    print(String(format: "Warm output started in %.2f ms; settling 0.5s...", startMs))
    if !probePause(0.5, cancellation: cancellation) { cleanupAudio(); exit(130) }
}

var trials: [BenchTrial] = []
var primarySubmitList: [Double] = []
var primarySchedList: [Double] = []
var dualDeltaList: [Double] = []
var residualAbsErrList: [Double] = []

for r in 1...reps {
    if cancellation.isCancelled { cleanupAudio(); exit(130) }
    guard probeDevicesUnchanged() else {
        cleanupAudio(); fputs("ERROR: Probe route or format changed before trial.\n", stderr); exit(1)
    }
    var coldStartMs: Double? = nil
    if stopBetween {
        let (st, ms) = startOutput()
        guard st == noErr else {
            cleanupAudio()
            fputs("ERROR: Trial \(r) Output AudioDeviceStart failed: \(HALProber.statusString(st))\n", stderr)
            exit(1)
        }
        coldStartMs = ms
    }

    state.armBurst()
    // Wait until recording buffer is full or timeout
    let deadline = ProcessInfo.processInfo.systemUptime + recordSec + 0.6
    while ProcessInfo.processInfo.systemUptime < deadline && !cancellation.isCancelled {
        state.lock.lock()
        let done = state.recordedCount >= state.maxRecordSamples && !state.playActive
        state.lock.unlock()
        if done { break }
        usleep(5000)
    }
    state.disarm()

    state.lock.lock()
    let recCopy = Array(state.recording.prefix(state.recordedCount))
    let recStartHT = state.recordStartHostTime
    let submitHT = state.submitHostTime
    let schedHT = state.scheduledOutputHostTime
    let timestampsValid = state.timestampsValid
    state.lock.unlock()
    if cancellation.isCancelled { cleanupAudio(); exit(130) }
    guard probeDevicesUnchanged() else {
        cleanupAudio(); fputs("ERROR: Probe route or format changed during trial.\n", stderr); exit(1)
    }

    if stopBetween {
        AudioDeviceStop(targetDev.objectID, validOutProc)
    }

    if !timestampsValid || submitHT == 0 || recStartHT == 0 || schedHT == 0 || recCopy.count < state.maxRecordSamples {
        print("trial \(r): MISSING CALLBACK (recCount=\(recCopy.count), submitHT=\(submitHT), recStartHT=\(recStartHT))")
        continue
    }

    // Offset between start of recording and chirp submission
    let recMinusSubmitMs = hostTicksToMs(Int64(bitPattern: recStartHT &- submitHT))
    let recMinusSchedMs = hostTicksToMs(Int64(bitPattern: recStartHT &- schedHT))
    let submitToSchedMs = hostTicksToMs(Int64(bitPattern: schedHT &- submitHT))

    let peaks = AcousticCorrelator.correlate(
        recording: recCopy,
        template: chirpIn,
        sampleRate: inSR,
        maxPeaks: maxPeaks,
        minSeparationMs: minSepMs,
        minSNR: minSNR
    )

    let fromSubmit = peaks.map { $0.lagMs + recMinusSubmitMs }
    let fromSched = peaks.map { $0.lagMs + recMinusSchedMs }
    let snrs = peaks.map { $0.snr }
    let mags = peaks.map { $0.magnitude }

    if let firstSub = fromSubmit.first, let firstSch = fromSched.first {
        primarySubmitList.append(firstSub)
        primarySchedList.append(firstSch)
    }
    if fromSubmit.count >= 2 {
        let delta = fromSubmit[1] - fromSubmit[0]
        dualDeltaList.append(delta)
        if let probeOff = probeOffsetMs {
            residualAbsErrList.append(abs(delta - abs(probeOff)))
        }
    }

    let peakDesc = zip(fromSubmit, zip(fromSched, snrs)).map { (sub, rest) in
        String(format: "submit=%.2fms (vsSched=%+.2fms, SNR=%.1f)", sub, rest.0, rest.1)
    }.joined(separator: " | ")

    let coldStr = coldStartMs.map { String(format: " start=%.1fms", $0) } ?? ""
    print("trial \(r):\(coldStr) schedAhead=\(String(format: "%.2f", submitToSchedMs))ms -> \(peaks.isEmpty ? "NO PEAK" : peakDesc)")

    trials.append(BenchTrial(
        trial: r,
        mode: stopBetween ? "cold" : "warm",
        coldStart: stopBetween,
        deviceStartDurationMs: coldStartMs,
        peakCount: peaks.count,
        peaksMsFromSubmit: fromSubmit,
        peaksMsFromScheduledOutput: fromSched,
        peaksSNR: snrs,
        peaksMagnitude: mags,
        submitToScheduledMs: submitToSchedMs
    ))

    if r < reps {
        if !probePause(gapSec, cancellation: cancellation) { cleanupAudio(); exit(130) }
    }
}

let sSub = computeStats(primarySubmitList)
let sSch = computeStats(primarySchedList)
let sDelta = computeStats(dualDeltaList)
let sResid = computeStats(residualAbsErrList)

if let sSub, let sSch {
    print(String(format: "\nSummary (n=%d): submit->mic p50=%.2fms p95=%.2fms mean=%.2fms [%.2f..%.2f]", sSub.count, sSub.p50, sSub.p95, sSub.mean, sSub.min, sSub.max))
    print(String(format: "Summary (n=%d): scheduled->mic p50=%+.2fms p95=%+.2fms mean=%+.2fms [%+.2f..%+.2f]", sSch.count, sSch.p50, sSch.p95, sSch.mean, sSch.min, sSch.max))
}
if let sDelta {
    print(String(format: "Summary (n=%d): dual-peak delta (p2-p1) p50=%.2fms p95=%.2fms mean=%.2fms [%.2f..%.2f]", sDelta.count, sDelta.p50, sDelta.p95, sDelta.mean, sDelta.min, sDelta.max))
    if let probeOff = probeOffsetMs, let sResid {
        print(String(format: "Summary (n=%d): single-offset (%.1fms) separation deviation p50=%.2fms p95=%.2fms max=%.2fms; this alone cannot determine signed residual or a trim correction",
                     sResid.count, probeOff, sResid.p50, sResid.p95, sResid.max))
    }
}

if let outPath = jsonOut {
    let fmt = ISO8601DateFormatter()
    fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let report = BenchReport(
        timestampISO8601: fmt.string(from: Date()),
        targetDeviceName: targetDev.name,
        targetDeviceUID: targetDev.uid,
        targetSampleRate: outSR,
        targetStreamLatencyFrames: targetDev.primaryOutputStreamLatency ?? 0,
        targetDeviceLatencyFrames: targetDev.deviceLatencyOutput ?? 0,
        targetSafetyOffsetFrames: targetDev.safetyOffsetOutput ?? 0,
        targetBufferFrames: targetDev.bufferFrameSizeOutput ?? 0,
        inputDeviceName: inDev.name,
        inputDeviceUID: inDev.uid,
        inputSampleRate: inSR,
        amplitude: amplitude,
        chirpDurationMs: chirpMs,
        maxPeaks: maxPeaks,
        minSeparationMs: minSepMs,
        probeOffsetMs: probeOffsetMs,
        trials: trials,
        summaryPrimarySubmitMs: sSub,
        summaryPrimaryScheduledMs: sSch,
        summaryDualPeakDeltaMs: sDelta,
        summarySingleOffsetSeparationDeviationMs: sResid
    )
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    do {
        let data = try enc.encode(report)
        try data.write(to: URL(fileURLWithPath: outPath), options: .atomic)
        print("Saved report to \(outPath)")
    } catch {
        cleanupAudio()
        fputs("ERROR: Could not save acoustic evidence: \(error)\n", stderr)
        exit(1)
    }
}

if primarySubmitList.count < reps || (probeOffsetMs != nil && dualDeltaList.count < reps) {
    cleanupAudio()
    fputs("ERROR: Incomplete acoustic trials; report must not be interpreted as a passing validation.\n", stderr)
    exit(1)
}

cleanupAudio()
if audioCleanupFailed { exit(1) }
