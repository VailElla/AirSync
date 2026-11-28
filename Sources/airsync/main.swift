import AirSyncCore
import CoreAudio
import Foundation
import Synchronization

func printUsage() {
    print("""
    airsync — Native Mac + HomePod Dual-Output Synchronizer (macOS 27.2+)

    Usage:
      airsync [options]

    Options:
      --mode <p1-single|p1-ring|p2>   Routing architecture (default: p1-single)
      --homepod-uid <UID>             Require this current default AirPlay UID (default: current route)
      --local-uid <UID>               Override local speaker UID (default: BuiltInSpeakerDevice)
      --delay-ms <auto|NUMBER>        Local delay in ms (default: auto from HAL non-overlapping estimate)
      --trim-ms <NUMBER>              Manual fine trim in ms (default: 0.0)
      --gain <0.0..1.5>               Independent local linear gain (default: 1.0)
      --no-follow-volume              Do not mirror HomePod hardware volume to local device
      --duration <SECONDS>            Auto-stop after N seconds (default: run until Ctrl-C)
      --status-interval <SECONDS>     Telemetry log interval (default: 1.0)
      --telemetry-jsonl <PATH>        Write structured JSONL telemetry ticks to file
      --calibrate                     Run one-shot optional mic acoustic calibration after start
      --simulate-60m [--json-out P]   Run accelerated 60-min independent-clock + jitter + reconnect simulation
      --help                          Show this help
    """)
}

let args = Array(CommandLine.arguments.dropFirst())
if args.contains("--help") || args.contains("-h") {
    printUsage()
    exit(0)
}

func argVal(_ flag: String) -> String? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

let valueOptions: Set<String> = ["--mode", "--homepod-uid", "--local-uid", "--delay-ms", "--trim-ms",
                               "--gain", "--duration", "--status-interval", "--telemetry-jsonl", "--json-out"]
let switches: Set<String> = ["--no-follow-volume", "--calibrate", "--simulate-60m"]
var optionIndex = 0
while optionIndex < args.count {
    let option = args[optionIndex]
    if valueOptions.contains(option) {
        guard optionIndex + 1 < args.count, !args[optionIndex + 1].hasPrefix("--"),
              !args[optionIndex + 1].isEmpty else {
            fputs("ERROR: Missing value for \(option).\n", stderr)
            exit(2)
        }
        optionIndex += 2
    } else if switches.contains(option) {
        optionIndex += 1
    } else {
        fputs("ERROR: Unknown option '\(option)'.\n", stderr)
        exit(2)
    }
}
for (flag, range) in [("--trim-ms", -3000.0...3000.0), ("--delay-ms", -3000.0...3000.0),
                      ("--gain", 0.0...1.5), ("--duration", 0.001...604800.0),
                      ("--status-interval", 0.05...3600.0)] {
    guard let raw = argVal(flag) else { continue }
    if flag == "--delay-ms" && raw.lowercased() == "auto" { continue }
    guard let value = Double(raw), value.isFinite, range.contains(value) else {
        fputs("ERROR: Invalid \(flag) value '\(raw)' (expected \(range)).\n", stderr)
        exit(2)
    }
}

// MARK: - Accelerated 60-minute DSP & State-Machine Simulation Mode
if args.contains("--simulate-60m") {
    struct Sim60MinReport: Codable {
        let evidenceTag: String
        let simulatedDurationSeconds: Double
        let sampleRate: Double
        let clockDriftPPM: Double
        let jitterPeakMs: Double
        let targetDelayMs: Double
        let fillErrorP50Ms: Double
        let fillErrorP95Ms: Double
        let fillErrorMaxMs: Double
        let maxAppliedPitchShiftPPM: Double
        let steadyStatePitchShiftPPM: Double
        let underruns: UInt64
        let overruns: UInt64
        let halDriftBypassVerified: Bool
        let disconnectReconnectCyclesPassed: Int
    }

    let sr = 48_000.0
    let targetRingFrames = 1200.0 // 25 ms ring buffer
    let ring = SPSCRingBuffer(minimumCapacityFrames: 65_536)
    ring.writeSilence(frameCount: Int(targetRingFrames))
    let reader = ring.makeReader(initialPreFillFrames: Int(targetRingFrames))

    let driftPPM = 50.0 // Stress test: >5x the real +9.18 ppm measured on HomePod 2!
    let ctrl = ClockDriftController(config: DriftControllerConfig(
        sampleRate: sr,
        targetFillFrames: targetRingFrames,
        halDriftCorrectionActive: false
    ))

    let simSeconds = 3600.0
    let consumerBlock = 512
    let dtNominal = Double(consumerBlock) / sr
    let totalSteps = Int(ceil(simSeconds / dtNominal))
    let prodBlock = 128
    let prodBlockPeriod = Double(prodBlock) / (sr * (1.0 + driftPPM * 1e-6))

    var nextProdTime = prodBlockPeriod
    let inBuf = [Float](repeating: 0.0, count: prodBlock * 2)
    var outBuf = [Float](repeating: 0.0, count: consumerBlock * 2)

    var errorsMs: [Double] = []
    errorsMs.reserveCapacity(totalSteps / 10 + 1)
    var maxPPM = 0.0
    var lastPPM = 0.0

    // Deterministic LCG for reproducible callback jitter simulation (±0.15 ms > measured ±0.083 ms)
    var rng: UInt64 = 0x5EED_2026_1128
    func nextUnit() -> Double {
        rng = rng &* 6364136223846793005 &+ 1442695040888963407
        return Double((rng >> 33)) / Double(UInt32.max)
    }

    for step in 1...totalSteps {
        let nowNominal = Double(step) * dtNominal
        let consJitterSec = (nextUnit() - 0.5) * 2.0 * 0.00015 // ±0.15 ms
        let nowActual = max(0.0001, nowNominal + consJitterSec)

        while nextProdTime <= nowActual {
            let prodJitterSec = (nextUnit() - 0.5) * 2.0 * 0.00005 // ±0.05 ms (real AirPlay measured ±0.045 ms)
            let writeTime = max(0.00001, nextProdTime + prodJitterSec)
            inBuf.withUnsafeBufferPointer { ptr in
                ring.writeInterleaved(from: ptr.baseAddress!, frameCount: prodBlock, channels: 2, hostTimeSeconds: writeTime)
            }
            nextProdTime += prodBlockPeriod
        }

        if step == 1 {
            reader.reset(targetFillFrames: Int(targetRingFrames))
        }

        let fill = reader.continuousFillFrames(atHostTimeSeconds: nowActual, nominalSampleRate: sr)
        let ratio = ctrl.update(currentFillFrames: fill, dtSeconds: dtNominal)
        let ppm = abs((ratio - 1.0) * 1e6)
        if ppm > maxPPM { maxPPM = ppm }
        lastPPM = (ratio - 1.0) * 1e6

        outBuf.withUnsafeMutableBufferPointer { dst in
            _ = reader.readResampledInterleaved(into: dst.baseAddress!, frameCount: consumerBlock, rateRatio: ratio)
        }

        // Sample steady-state after initial 30s convergence
        if step >= 3000 && step % 10 == 0 {
            let errMs = abs(fill - targetRingFrames) / sr * 1000.0
            errorsMs.append(errMs)
        }
    }

    errorsMs.sort()
    func pct(_ p: Double) -> Double {
        guard !errorsMs.isEmpty else { return 0 }
        let idx = p * Double(errorsMs.count - 1)
        let lo = Int(floor(idx)), hi = Int(ceil(idx))
        return lo == hi ? errorsMs[lo] : errorsMs[lo] + (errorsMs[hi] - errorsMs[lo]) * (idx - Double(lo))
    }

    // Verify HAL-drift-correction bypass invariant
    let bypassCtrl = ClockDriftController(config: DriftControllerConfig(
        sampleRate: sr, targetFillFrames: targetRingFrames, halDriftCorrectionActive: true
    ))
    let bypassRatio = bypassCtrl.update(currentFillFrames: targetRingFrames + 500, dtSeconds: dtNominal)
    let bypassOK = (bypassRatio == 1.0)

    // Verify 12 consecutive disconnect -> fallback -> reconnect (including ioProcCreating!) -> recalibrate cycles
    var fsm = SyncStateMachine()
    _ = fsm.handle(.userStart(homepodUID: "hp-1", localUID: "BuiltInSpeakerDevice", initialDefaultUID: "hp-1"))
    _ = fsm.handle(.ioProcCreating)
    _ = fsm.handle(.pipelineStarted)
    var passedCycles = 0
    for c in 1...12 {
        let a1 = fsm.handle(.homepodDisconnected)
        let fellBack = fsm.state == .fallbackLocalOnly && a1.contains(.switchDefaultOutputToLocalFallback(localUID: "BuiltInSpeakerDevice"))
        let a2 = fsm.handle(.homepodReappeared(newUID: "hp-\(c + 1)"))
        let restarted = fsm.state == .reconnecting && a2.contains(.startDualPipeline(homepodUID: "hp-\(c + 1)", localUID: "BuiltInSpeakerDevice"))
        _ = fsm.handle(.ioProcCreating)
        let a3 = fsm.handle(.pipelineStarted)
        let calTriggered = fsm.state == .calibrating && a3.contains(.runAcousticCalibration)
        let a4 = fsm.handle(.calibrationFinished(offsetMs: 290.0 + Double(c % 3) * 0.2))
        let backActive = fsm.state == .active && a4.contains(.applyCalibratedDelayMs(290.0 + Double(c % 3) * 0.2))
        if fellBack && restarted && calTriggered && backActive {
            passedCycles += 1
        }
    }

    let report = Sim60MinReport(
        evidenceTag: "SIMULATED",
        simulatedDurationSeconds: simSeconds,
        sampleRate: sr,
        clockDriftPPM: driftPPM,
        jitterPeakMs: 0.15,
        targetDelayMs: targetRingFrames / sr * 1000.0,
        fillErrorP50Ms: pct(0.50),
        fillErrorP95Ms: pct(0.95),
        fillErrorMaxMs: errorsMs.last ?? 0,
        maxAppliedPitchShiftPPM: maxPPM,
        steadyStatePitchShiftPPM: lastPPM,
        underruns: reader.underrunCount,
        overruns: reader.overrunCount,
        halDriftBypassVerified: bypassOK,
        disconnectReconnectCyclesPassed: passedCycles
    )

    print("=== Accelerated 60-Minute Simulation Report [SIMULATED] ===")
    print(String(format: "Duration: %.0fs @ %.0fHz  Drift: %+.1f ppm  Jitter: ±%.2fms", simSeconds, sr, driftPPM, 0.15))
    print(String(format: "Steady-state fill error: P50=%.4fms  P95=%.4fms  Max=%.4fms", report.fillErrorP50Ms, report.fillErrorP95Ms, report.fillErrorMaxMs))
    print(String(format: "ASRC rate shift: steady=%+.2f ppm  max=%.2f ppm  HAL-bypass=%@", report.steadyStatePitchShiftPPM, report.maxAppliedPitchShiftPPM, bypassOK ? "PASS" : "FAIL"))
    print("Underruns: \(report.underruns)  Overruns: \(report.overruns)  Disconnect/Reconnect cycles passed: \(passedCycles)/12")

    if let outPath = argVal("--json-out") {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try enc.encode(report)
            try data.write(to: URL(fileURLWithPath: outPath), options: .atomic)
            print("Saved simulation JSON to \(outPath)")
        } catch {
            fputs("ERROR: Cannot save simulation evidence: \(error)\n", stderr)
            exit(1)
        }
    }
    exit(report.underruns == 0 && report.overruns == 0 && bypassOK && passedCycles == 12
         && report.fillErrorP95Ms.isFinite && report.fillErrorP95Ms <= 5 ? 0 : 1)
}

// MARK: - Live Real-Device Dual-Output Mode
let modeStr = (argVal("--mode") ?? "p1-single").lowercased()
let mode: RoutingMode
switch modeStr {
case "p1-single", "p1a", "p1": mode = .p1SingleAggregate
case "p1-ring", "p1b": mode = .p1DecoupledRing
case "p2": mode = .p2MutedFanOut
default:
    fputs("ERROR: Unknown --mode '\(modeStr)'. Use p1-single | p1-ring | p2.\n", stderr)
    exit(1)
}

let snap = HALProber.snapshot(outputsOnly: true)
let homepodDev: HALDeviceInfo?
if let explicitHP = argVal("--homepod-uid") {
    homepodDev = snap.devices.first(where: {
        $0.uid == explicitHP && $0.transportRaw == kAudioDeviceTransportTypeAirPlay && $0.isDefaultOutput && $0.isAlive
    })
} else {
    homepodDev = snap.devices.first(where: { $0.transportRaw == kAudioDeviceTransportTypeAirPlay && $0.isDefaultOutput && $0.isAlive })
}

let localDev: HALDeviceInfo?
if let explicitLoc = argVal("--local-uid") {
    localDev = snap.devices.first(where: { $0.uid == explicitLoc })
} else {
    localDev = snap.devices.first(where: { $0.uid == "BuiltInSpeakerDevice" })
        ?? snap.devices.first(where: { $0.transportRaw == kAudioDeviceTransportTypeBuiltIn })
}

guard let hp = homepodDev else {
    fputs("ERROR: Selected AirPlay UID is not the live default output. Select the intended HomePod in System Settings / Control Center first.\n", stderr)
    exit(1)
}
guard let loc = localDev else {
    fputs("ERROR: No built-in local speaker device found.\n", stderr)
    exit(1)
}

let trimMs = Double(argVal("--trim-ms") ?? "0") ?? 0.0
let (plan, autoBaseDelayMs) = DualOutputEngine.computeAutoAlignment(
    mode: mode,
    homepod: hp,
    local: loc,
    manualTrimMs: trimMs
)

let delayArg = argVal("--delay-ms") ?? "auto"
let initialDelayMs: Double
if delayArg.lowercased() == "auto" {
    // baseDelayMs does NOT include trimMs; DualOutputEngine adds manualTrimMs exactly once!
    initialDelayMs = autoBaseDelayMs
} else {
    initialDelayMs = Double(delayArg) ?? autoBaseDelayMs
}

let effectiveSignedDelayMs = initialDelayMs + trimMs
let gain = Float(argVal("--gain") ?? "1.0") ?? 1.0
let followVol = !args.contains("--no-follow-volume")
let durationSec = argVal("--duration").flatMap(Double.init)
let statusInterval = Double(argVal("--status-interval") ?? "1.0") ?? 1.0
let telemetryJSONLPath = argVal("--telemetry-jsonl")
let runCalibrateOnStart = args.contains("--calibrate")

print("airsync starting:")
print("  mode      : \(mode.rawValue)")
print("  homepod   : \(hp.name) (uid=\(hp.uid), sr=\(Int(hp.nominalSampleRate)), streamLat=\(hp.primaryOutputStreamLatency ?? 0)f = \(String(format: "%.2f", hp.streamLatencyMs))ms)")
print("  local     : \(loc.name) (uid=\(loc.uid), sr=\(Int(loc.nominalSampleRate)), streamLat=\(loc.primaryOutputStreamLatency ?? 0)f = \(String(format: "%.2f", loc.streamLatencyMs))ms)")
print("  alignment : \(plan.explanation)")
print("  config    : baseDelay=\(String(format: "%.2f", initialDelayMs))ms  trim=\(String(format: "%+.2f", trimMs))ms  effective=\(String(format: "%.2f", effectiveSignedDelayMs))ms  gain=\(gain)  followVol=\(followVol)")
if !plan.canAlignInP1 && mode != .p2MutedFanOut {
    print("  WARNING   : Local path is slower than HomePod by \(String(format: "%.2f", plan.uncompensatedLocalLagMs))ms — P1 cannot negatively delay local; consider --mode p2!")
}
fflush(stdout)

final class AtomicStopFlag: @unchecked Sendable {
    private let stopped = Atomic<Bool>(false)
    var isStopped: Bool { stopped.load(ordering: .acquiring) }
    func trigger() -> Bool { !stopped.exchange(true, ordering: .acquiringAndReleasing) }
}

nonisolated func makeLogCallback() -> @Sendable (String) -> Void {
    { msg in
        print("[airsync] \(msg)")
        fflush(stdout)
    }
}

nonisolated func installSignalSources(
    engine: DualOutputEngine,
    baseTrimMs: Double,
    stopFlag: AtomicStopFlag,
    stopSema: DispatchSemaphore,
    queue: DispatchQueue
) -> [DispatchSourceSignal] {
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    signal(SIGUSR1, SIG_IGN)
    signal(SIGUSR2, SIG_IGN)

    let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
    let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
    let sigUsr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: queue)
    let sigUsr2 = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: queue)

    let shutdown: @Sendable () -> Void = {
        if stopFlag.trigger() {
            engine.cancelAcousticCalibration()
            engine.stopAsync()
            stopSema.signal()
        }
    }
    sigInt.setEventHandler(handler: shutdown)
    sigTerm.setEventHandler(handler: shutdown)
    sigUsr1.setEventHandler {
        engine.setManualTrimMs(baseTrimMs + 80.0)
        print("[airsync] SIGUSR1: applied temporary +80.0ms probe trim (effective trim=\(String(format: "%+.2f", baseTrimMs + 80.0))ms)")
        fflush(stdout)
    }
    sigUsr2.setEventHandler {
        engine.setManualTrimMs(baseTrimMs)
        print("[airsync] SIGUSR2: restored normal trim (\(String(format: "%+.2f", baseTrimMs))ms)")
        fflush(stdout)
    }
    sigInt.resume()
    sigTerm.resume()
    sigUsr1.resume()
    sigUsr2.resume()
    return [sigInt, sigTerm, sigUsr1, sigUsr2]
}

nonisolated func makeCalibrationCallback(sema: DispatchSemaphore) -> @Sendable (Result<AcousticCalibrationResult, Error>) -> Void {
    { res in
        switch res {
        case .success(let r):
            print(String(
                format: "[airsync] Acoustic calibration applied: residual=%+.2fms -> baseDelay=%.2fms (prev=%.2fms, stepErr=%.2fms, bursts=%d+%d)",
                r.residualErrorMs, r.newBaseDelayMs, r.previousBaseDelayMs, r.consistencyErrorMs, r.validBurstsOffset1, r.validBurstsOffset2
            ))
        case .failure(let err):
            fputs("[airsync] WARNING: Acoustic calibration failed: \(err)\n", stderr)
        }
        fflush(stdout)
        sema.signal()
    }
}

let engine = DualOutputEngine()
engine.onLog = makeLogCallback()

let cfg = DualOutputConfig(
    mode: mode,
    homepodUID: hp.uid,
    localUID: loc.uid,
    initialDelayMs: initialDelayMs,
    manualTrimMs: trimMs,
    localGain: gain,
    localMuted: false,
    followSystemVolume: followVol
)

// Install clean SIGINT / SIGTERM / SIGUSR1 / SIGUSR2 handlers off-@MainActor (prevents Swift 6 queue isolation trap!)
let stopFlag = AtomicStopFlag()
let stopSema = DispatchSemaphore(value: 0)
let sigQueue = DispatchQueue(label: "com.airsync.signals")
let activeSignalSources = installSignalSources(
    engine: engine,
    baseTrimMs: trimMs,
    stopFlag: stopFlag,
    stopSema: stopSema,
    queue: sigQueue
)
_ = activeSignalSources

do {
    print("[airsync] Starting CoreAudio pipeline (macOS may prompt for System Audio Recording permission)...")
    fflush(stdout)
    try engine.startSync(config: cfg)
} catch {
    fputs("ERROR: Failed to start DualOutputEngine: \(error)\n", stderr)
    engine.stopSync()
    exit(1)
}

if runCalibrateOnStart && !stopFlag.isStopped {
    print("[airsync] Running optional live two-offset acoustic calibration (opens Built-in Mic briefly)...")
    fflush(stdout)
    let calSema = DispatchSemaphore(value: 0)
    engine.runInteractiveAcousticCalibration(amplitude: 0.30, completion: makeCalibrationCallback(sema: calSema))
    if calSema.wait(timeout: .now() + 30.0) == .timedOut {
        engine.cancelAcousticCalibration()
        fputs("WARNING: Calibration exceeded 30 seconds; cancellation requested.\n", stderr)
    }
}

struct TelemetryTick: Codable {
    let timestampISO8601: String
    let elapsedSec: Double
    let telemetry: DualOutputTelemetry
}

var jsonlHandle: FileHandle?
if let path = telemetryJSONLPath {
    FileManager.default.createFile(atPath: path, contents: nil)
    jsonlHandle = FileHandle(forWritingAtPath: path)
}
let tickDateFmt = ISO8601DateFormatter()
tickDateFmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
let tickEncoder = JSONEncoder()
tickEncoder.outputFormatting = [.sortedKeys]

let startTime = ProcessInfo.processInfo.systemUptime
while !stopFlag.isStopped {
    var waitSec = max(0.05, statusInterval)
    if let dur = durationSec {
        let remaining = dur - (ProcessInfo.processInfo.systemUptime - startTime)
        if remaining <= 0 { break }
        waitSec = min(waitSec, remaining)
    }
    if stopSema.wait(timeout: .now() + waitSec) == .success {
        break
    }
    if stopFlag.isStopped { break }
    let t = engine.telemetrySnapshot()
    let elapsed = ProcessInfo.processInfo.systemUptime - startTime
    let tccWarn = t.suspectedTCCDenied ? " [WARNING: SILENCE — CHECK SYSTEM AUDIO RECORDING PERMISSION]" : ""
    let hpDelayStr = t.activeHomePodDelayMs > 0.01 ? String(format: " hpDelay=%.2fms", t.activeHomePodDelayMs) : ""
    print(String(
        format: "[telemetry t=%.1fs] state=%@ mode=%@ base=%.2fms delay=%.2fms%@ tapCbs=%llu nonSilent=%llu peak=%.1fdBFS ring=%.2fms drift=%+.1fppm ur=%llu or=%llu hp=%uf@%.0fHz vol=%.2f%@",
        elapsed, t.state, t.mode.rawValue, t.baseDelayMs, t.activeLocalDelayMs, hpDelayStr, t.tapCallbacks, t.nonSilentCallbacks,
        t.peakDBFS, t.ringFillMs, t.driftCorrectionPPM, t.underruns, t.overruns,
        t.homepodStreamLatencyFrames, t.homepodSampleRate, t.primaryVolume, tccWarn
    ))
    fflush(stdout)
    if let fh = jsonlHandle {
        let tick = TelemetryTick(timestampISO8601: tickDateFmt.string(from: Date()), elapsedSec: elapsed, telemetry: t)
        if var line = try? tickEncoder.encode(tick) {
            line.append(0x0A)
            try? fh.write(contentsOf: line)
        }
    }
}
try? jsonlHandle?.close()

print("[airsync] Shutting down safely (fading out and restoring local device volume)...")
fflush(stdout)
activeSignalSources.forEach { $0.cancel() }
engine.stopSync()
print("[airsync] Clean exit.")
