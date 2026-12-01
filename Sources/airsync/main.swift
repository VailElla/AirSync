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
      --homepod-device-id <ID>        Required Bonjour HomePod device ID (use --list-homepods)
      --homepod-uid <UID>             Optional additional HAL UID constraint after native confirmation
      --list-homepods                 Discover HomePods for 4 seconds and print IDs; no route/audio changes
      --confirm-current-homepod       I have selected the specified physical HomePod in Control Center
      --verify-homepod                Confirm the currently selected receiver without switching it, then exit
      --local-uid <UID>               Override local speaker UID (default: BuiltInSpeakerDevice)
      --delay-ms <auto|NUMBER>        Local delay in ms (default: auto from HAL non-overlapping estimate)
      --trim-ms <NUMBER>              Manual fine trim in ms (default: 0.0)
      --gain <0.0..1.5>               Independent local linear gain (default: 1.0)
      --no-follow-volume              Do not mirror HomePod hardware volume to local device
      --duration <SECONDS>            Auto-stop after N seconds (default: run until Ctrl-C)
      --status-interval <SECONDS>     Telemetry log interval (default: 1.0)
      --telemetry-jsonl <PATH>        Write structured JSONL telemetry ticks to file
      --calibrate                     Run one-shot mic calibration. Pause other audio first.
                                      Both speakers must be audible. Failure returns nonzero.
      --probe-offsets-ms <80,120,160>  SIGUSR1 cycles probe trims; SIGUSR2 restores base (default: 80)
      --probe-witness-ms <-MS>        Maximum reverse step (limited by available delay); SIGUSR2 restarts the sequence
      --simulation-jitter <MODE>      bipolar (default) or legacy for historical benchmark replay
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

let valueOptions: Set<String> = ["--mode", "--homepod-device-id", "--homepod-uid", "--local-uid", "--delay-ms", "--trim-ms",
                               "--gain", "--duration", "--status-interval", "--telemetry-jsonl", "--json-out",
                               "--probe-offsets-ms", "--probe-witness-ms", "--simulation-jitter"]
let switches: Set<String> = ["--no-follow-volume", "--calibrate", "--simulate-60m", "--list-homepods", "--verify-homepod", "--confirm-current-homepod"]
var seenOptions: Set<String> = []
var optionIndex = 0
while optionIndex < args.count {
    let option = args[optionIndex]
    guard seenOptions.insert(option).inserted else {
        fputs("ERROR: Repeated option '\(option)'.\n", stderr)
        exit(2)
    }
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
for (flag, range) in [("--trim-ms", -500.0...500.0), ("--delay-ms", -3000.0...3000.0),
                      ("--gain", 0.0...1.5), ("--duration", 0.001...604800.0),
                      ("--status-interval", 0.05...3600.0)] {
    guard let raw = argVal(flag) else { continue }
    if flag == "--delay-ms" && raw.lowercased() == "auto" { continue }
    guard let value = Double(raw), value.isFinite, range.contains(value) else {
        fputs("ERROR: Invalid \(flag) value '\(raw)' (expected \(range)).\n", stderr)
        exit(2)
    }
}

let jitterMode = (argVal("--simulation-jitter") ?? "bipolar").lowercased()
guard ["legacy", "bipolar"].contains(jitterMode) else {
    fputs("ERROR: --simulation-jitter must be legacy or bipolar.\n", stderr)
    exit(2)
}
let rawProbeOffsets = (argVal("--probe-offsets-ms") ?? "80").split(separator: ",", omittingEmptySubsequences: false)
let probeOffsets = rawProbeOffsets.compactMap { Double($0) }
guard probeOffsets.count == rawProbeOffsets.count, (1...8).contains(probeOffsets.count),
      probeOffsets.allSatisfy({ $0.isFinite && $0 > 0 && $0 <= 500 }) else {
    fputs("ERROR: --probe-offsets-ms requires 1 to 8 positive finite offsets no greater than 500 ms.\n", stderr)
    exit(2)
}

let witnessOffset = argVal("--probe-witness-ms").flatMap(Double.init)
if argVal("--probe-witness-ms") != nil && !(witnessOffset.map { $0.isFinite && $0 < 0 && $0 >= -500 } ?? false) {
    fputs("ERROR: --probe-witness-ms requires a negative offset of at most 500 ms in magnitude.\n", stderr)
    exit(2)
}

// MARK: - Accelerated 60-minute DSP & State-Machine Simulation Mode
if args.contains("--simulate-60m") {
    struct Sim60MinReport: Codable {
        let evidenceTag: String
        let simulatedDurationSeconds: Double
        let sampleRate: Double
        let clockDriftPPM: Double
        let jitterPeakMs: Double
        let jitterMode: String
        let consumerJitterMinMs: Double
        let consumerJitterMaxMs: Double
        let producerJitterMinMs: Double
        let producerJitterMaxMs: Double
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
    var consumerJitterMin = Double.infinity
    var consumerJitterMax = -Double.infinity
    var producerJitterMin = Double.infinity
    var producerJitterMax = -Double.infinity

    // Deterministic LCG for reproducible callback jitter simulation (±0.15 ms > measured ±0.083 ms)
    var rng: UInt64 = 0x5EED_2026_1128
    let jitterShift = jitterMode == "legacy" ? 33 : 32
    func nextUnit() -> Double {
        rng = rng &* 6364136223846793005 &+ 1442695040888963407
        return Double(rng >> jitterShift) / Double(UInt32.max)
    }

    for step in 1...totalSteps {
        let nowNominal = Double(step) * dtNominal
        let consJitterSec = (nextUnit() - 0.5) * 2.0 * 0.00015 // ±0.15 ms
        consumerJitterMin = min(consumerJitterMin, consJitterSec * 1000)
        consumerJitterMax = max(consumerJitterMax, consJitterSec * 1000)
        let nowActual = max(0.0001, nowNominal + consJitterSec)

        while nextProdTime <= nowActual {
            let prodJitterSec = (nextUnit() - 0.5) * 2.0 * 0.00005 // ±0.05 ms (real AirPlay measured ±0.045 ms)
            producerJitterMin = min(producerJitterMin, prodJitterSec * 1000)
            producerJitterMax = max(producerJitterMax, prodJitterSec * 1000)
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
        jitterMode: jitterMode,
        consumerJitterMinMs: consumerJitterMin,
        consumerJitterMaxMs: consumerJitterMax,
        producerJitterMinMs: producerJitterMin,
        producerJitterMaxMs: producerJitterMax,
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

    print("=== Accelerated 60-Minute Simulation Report [SIMULATED, jitter=\(jitterMode)] ===")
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

let trimMs = Double(argVal("--trim-ms") ?? "0") ?? 0.0
let engine = DualOutputEngine()
engine.onLog = makeLogCallback()
let stopFlag = AtomicStopFlag()
let stopSema = DispatchSemaphore(value: 0)
let routeCancellation = RouteSwitchCancellation()
let sigQueue = DispatchQueue(label: "com.airsync.signals")
let activeSignalSources = installSignalSources(
    engine: engine, baseTrimMs: trimMs, probeOffsets: probeOffsets, witness: witnessOffset,
    stopFlag: stopFlag, stopSema: stopSema, queue: sigQueue, routeCancellation: routeCancellation
)
let receiverBrowser = AirPlayBonjourBrowser()
let listingReceivers = args.contains("--list-homepods")
let requestedReceiverID = argVal("--homepod-device-id").map(normalizeReceiverID)
if !listingReceivers && (requestedReceiverID?.isEmpty ?? true) {
    fputs("ERROR: Live operation requires --homepod-device-id. Use --list-homepods to discover stable receiver IDs. A generic HAL AirPlay UID cannot identify a HomePod.\n", stderr)
    activeSignalSources.forEach { $0.cancel() }
    exit(2)
}
let routeProofMonitor = makeRouteProofMonitor(engine: engine,
    cancellation: routeCancellation, stopFlag: stopFlag, stopSema: stopSema)
if !listingReceivers && !routeProofMonitor.startWatchingSystem() {
    fputs("ERROR: Cannot monitor native route identity changes; receiver verification aborted.\n", stderr)
    receiverBrowser.stop()
    activeSignalSources.forEach { $0.cancel() }
    exit(1)
}
print("[airsync] Discovering Bonjour HomePod identities (4-second bounded read)...")
let discoveredReceivers = await discoverReceivers(browser: receiverBrowser, cancellation: routeCancellation)
if routeCancellation.isCancelled || stopFlag.isStopped {
    receiverBrowser.stop()
    activeSignalSources.forEach { $0.cancel() }
    exit(130)
}
if listingReceivers {
    let homepods = discoveredReceivers.filter(\.isHomePod)
    for device in homepods {
        print("\(device.deviceID ?? "unavailable")\t\(device.name)\t\(device.model ?? "unknown")")
    }
    if homepods.isEmpty { print("No HomePod Bonjour identities were discovered in 4 seconds.") }
    receiverBrowser.stop()
    activeSignalSources.forEach { $0.cancel() }
    exit(0)
}
let matchingReceivers = discoveredReceivers.filter { $0.deviceID == requestedReceiverID && $0.isHomePod }
guard matchingReceivers.count == 1, let receiver = matchingReceivers.first else {
    fputs("ERROR: The requested HomePod device ID is not uniquely present in current Bonjour discovery. Refresh with --list-homepods.\n", stderr)
    receiverBrowser.stop()
    activeSignalSources.forEach { $0.cancel() }
    exit(1)
}
let target = AirPlayRouteTarget(device: receiver, preferredHALUID: argVal("--homepod-uid"),
                               discoveredDevices: discoveredReceivers,
                               liveDevices: { receiverBrowser.currentDevices })
print("[airsync] Checking the current system output for \(receiver.name)…")
let verifyOnly = args.contains("--verify-homepod")
let routeResult = await AirPlayRouteSwitcher.confirmHomePod(target: target, cancellation: routeCancellation,
    userConfirmed: args.contains("--confirm-current-homepod"))
let routeConfirmation: String
switch routeResult {
case .identifiedSystemReceiver: routeConfirmation = "bonjourAndSystemReceiverID"
case .manuallyConfirmed: routeConfirmation = "bonjourAndUserConfirmation"
default: routeConfirmation = "bonjourAndNamedHALOutput"
}
guard let confirmedUID = routeResult.activeDeviceUID,
      argVal("--homepod-uid").map({ $0 == confirmedUID }) ?? true,
      !stopFlag.isStopped, !routeCancellation.isCancelled,
      receiverProofIsValid(receiver, devices: receiverBrowser.currentDevices) else {
    fputs("ERROR: Select the named HomePod in Control Center → Sound, then pass --confirm-current-homepod if the output is generically labeled AirPlay. Route check: \(routeResult).\n", stderr)
    routeCancellation.cancel()
    receiverBrowser.stop()
    activeSignalSources.forEach { $0.cancel() }
    exit(stopFlag.isStopped ? 130 : 1)
}
print("[airsync] Verified receiver: deviceID=\(receiver.deviceID ?? "") name=\(receiver.name) HALUID=\(confirmedUID) proof=\(routeConfirmation)")
if verifyOnly {
    routeProofMonitor.stop()
    receiverBrowser.stop()
    activeSignalSources.forEach { $0.cancel() }
    exit(0)
}
receiverBrowser.onDevicesChanged = makeReceiverProofCallback(receiver: receiver, engine: engine,
    cancellation: routeCancellation, stopFlag: stopFlag, stopSema: stopSema)
// Re-read after attaching the observer so a discovery update cannot fall into a registration gap.
receiverBrowser.onDevicesChanged?(receiverBrowser.currentDevices)
let snap = HALProber.snapshot(outputsOnly: true)
let homepodCandidates = snap.devices.filter {
    $0.uid == confirmedUID && $0.transportRaw == kAudioDeviceTransportTypeAirPlay
        && $0.isDefaultOutput && $0.isAlive && $0.outputChannels > 0
}
let homepodDev = homepodCandidates.count == 1 ? homepodCandidates.first : nil

let localDev: HALDeviceInfo?
if let explicitLoc = argVal("--local-uid") {
    localDev = snap.devices.first(where: { $0.uid == explicitLoc })
} else {
    localDev = snap.devices.first(where: { $0.uid == "BuiltInSpeakerDevice" })
        ?? snap.devices.first(where: { $0.transportRaw == kAudioDeviceTransportTypeBuiltIn })
}

guard let hp = homepodDev else {
    fputs("ERROR: Selected AirPlay UID is not the live default output. Select the intended HomePod in Control Center first.\n", stderr)
    exit(1)
}
guard let loc = localDev else {
    fputs("ERROR: No built-in local speaker device found.\n", stderr)
    exit(1)
}

guard hp.nominalSampleRate.isFinite, loc.nominalSampleRate.isFinite,
      hp.nominalSampleRate > 0, loc.nominalSampleRate > 0,
      hp.nominalSampleRate <= 768_000, loc.nominalSampleRate <= 768_000,
      loc.isAlive, loc.outputChannels > 0 else {
    fputs("ERROR: Output devices do not have valid live formats.\n", stderr)
    exit(1)
}
if argVal("--probe-offsets-ms") != nil && !probeOffsets.allSatisfy({ (-500.0...500.0).contains(trimMs + $0) }) {
    fputs("ERROR: Base trim plus every probe offset must fit in [-500, 500] ms.\n", stderr)
    exit(2)
}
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
    private let failed = Atomic<Bool>(false)
    var hasFailed: Bool { failed.load(ordering: .acquiring) }
    func markFailed() { failed.store(true, ordering: .releasing) }
    var isStopped: Bool { stopped.load(ordering: .acquiring) }
    func trigger() -> Bool { !stopped.exchange(true, ordering: .acquiringAndReleasing) }
}

final class ProbeOffsetSequence: @unchecked Sendable {
    private let lock = NSLock()
    private let offsets: [Double]
    private var index = 0
    init(_ offsets: [Double]) { self.offsets = offsets }
    func reset() { lock.withLock { index = 0 } }
    func next() -> Double {
        lock.lock(); defer { lock.unlock() }
        let value = offsets[index]
        index = (index + 1) % offsets.count
        return value
    }
}

nonisolated func makeRouteProofMonitor(engine: DualOutputEngine,
                                       cancellation: RouteSwitchCancellation, stopFlag: AtomicStopFlag,
                                       stopSema: DispatchSemaphore) -> HALMonitor {
    HALMonitor { [weak engine] event in
        guard !stopFlag.isStopped,
              event.source == "Monitor:RegistrationFailed"
                || event.selectors.contains(kAudioHardwarePropertyDefaultOutputDevice) else { return }
        cancellation.cancel()
        stopFlag.markFailed()
        fputs("ERROR: Native output changed after receiver confirmation; fresh verification is required.\n", stderr)
        if stopFlag.trigger() { engine?.stopAsync(); stopSema.signal() }
    }
}

nonisolated func normalizeReceiverID(_ raw: String) -> String {
    var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if value.hasPrefix("device:") { value.removeFirst("device:".count) }
    return value.replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "-", with: "")
}

nonisolated func discoverReceivers(browser: AirPlayBonjourBrowser,
                                  cancellation: RouteSwitchCancellation) async -> [BonjourAirPlayDevice] {
    browser.start()
    let deadline = ProcessInfo.processInfo.systemUptime + 4
    while !cancellation.isCancelled, ProcessInfo.processInfo.systemUptime < deadline {
        do { try await Task.sleep(for: .milliseconds(100)) }
        catch { cancellation.cancel(); break }
    }
    return browser.currentDevices
}

@Sendable nonisolated func receiverProofIsValid(_ receiver: BonjourAirPlayDevice, devices: [BonjourAirPlayDevice]) -> Bool {
    guard receiver.deviceID != nil,
          devices.contains(where: { $0.id == receiver.id && $0.name == receiver.name && $0.isHomePod }) else { return false }
    return devices.filter {
        AirPlayRouteSwitcher.matchesTargetName($0.name, targetName: receiver.name)
            || AirPlayRouteSwitcher.matchesTargetName(receiver.name, targetName: $0.name)
    }.count == 1
}

nonisolated func makeReceiverProofCallback(receiver: BonjourAirPlayDevice, engine: DualOutputEngine,
                                           cancellation: RouteSwitchCancellation, stopFlag: AtomicStopFlag,
                                           stopSema: DispatchSemaphore) -> @Sendable ([BonjourAirPlayDevice]) -> Void {
    { [weak engine] devices in
        guard !stopFlag.isStopped, !receiverProofIsValid(receiver, devices: devices) else { return }
        cancellation.cancel()
        stopFlag.markFailed()
        fputs("ERROR: Confirmed receiver identity disappeared or became ambiguous; stopped the bridge.\n", stderr)
        if stopFlag.trigger() { engine?.stopAsync(); stopSema.signal() }
    }
}

private enum CLIAsyncWait {
    /// A .now() probe never blocks a thread; asynchronous waits below yield between probes.
    private nonisolated static func takeSignal(_ semaphore: DispatchSemaphore) -> Bool {
        semaphore.wait(timeout: .now()) == .success
    }

    nonisolated static func signal(_ semaphore: DispatchSemaphore, timeout: Double,
                                  cancellation: AtomicStopFlag) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
        while !cancellation.isStopped {
            if takeSignal(semaphore) { return true }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { return false }
            do { try await Task.sleep(for: .seconds(min(0.05, remaining))) }
            catch { return false }
        }
        return false
    }
}

nonisolated func startEngine(_ engine: DualOutputEngine, config: DualOutputConfig,
                             stopFlag: AtomicStopFlag) async throws {
    guard !stopFlag.isStopped else { throw DualOutputError.cancelled }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        engine.startAsync(config: config) { result in continuation.resume(with: result) }
        // A signal arriving immediately before startAsync must also cancel its new generation.
        if stopFlag.isStopped { engine.stopAsync() }
    }
    guard !stopFlag.isStopped else { throw DualOutputError.cancelled }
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
    probeOffsets: [Double],
    witness: Double?,
    stopFlag: AtomicStopFlag,
    stopSema: DispatchSemaphore,
    queue: DispatchQueue,
    routeCancellation: RouteSwitchCancellation
) -> [DispatchSourceSignal] {
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    signal(SIGUSR1, SIG_IGN)
    signal(SIGUSR2, SIG_IGN)

    let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
    let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
    let sigUsr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: queue)
    let sigUsr2 = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: queue)

    let probeSequence = ProbeOffsetSequence(probeOffsets + (witness.map { [$0] } ?? []))
    let shutdown: @Sendable () -> Void = {
        routeCancellation.cancel()
        if stopFlag.trigger() {
            engine.cancelAcousticCalibration()
            engine.stopAsync()
            stopSema.signal()
        }
    }
    sigInt.setEventHandler(handler: shutdown)
    sigTerm.setEventHandler(handler: shutdown)
    sigUsr1.setEventHandler {
        guard !stopFlag.isStopped else { return }
        var offset = probeSequence.next()
        if offset < 0 {
            let t = engine.telemetrySnapshot()
            let minimum = t.mode == .p2MutedFanOut ? -3000 :
                DualOutputEngine.minimumLocalDelayMs(mode: t.mode, sampleRate: t.sampleRate)
            offset = max(offset, ceil(minimum - t.baseDelayMs - baseTrimMs), -500 - baseTrimMs)
            guard offset < 0 else {
                stopFlag.markFailed()
                fputs("ERROR: This route has no delay available for a reverse probe.\n", stderr)
                return
            }
        }
        let trim = baseTrimMs + offset
        guard (-500.0...500.0).contains(trim) else {
            stopFlag.markFailed()
            fputs("ERROR: Probe trim exceeds the supported [-500, 500] ms range; no trim applied.\n", stderr)
            return
        }
        engine.setManualTrimMs(trim) { actual in
            guard let actual, abs(actual - trim) < 0.001 else {
                stopFlag.markFailed()
                fputs("ERROR: Requested probe trim was not applied; this measurement is invalid.\n", stderr)
                return
            }
        }
        print("[airsync] SIGUSR1: requested probe offset=\(String(format: "%+.2f", offset))ms trim=\(String(format: "%+.2f", trim))ms; confirm using telemetry")
        fflush(stdout)
    }
    sigUsr2.setEventHandler {
        guard !stopFlag.isStopped else { return }
        if witness != nil { probeSequence.reset() }
        engine.setManualTrimMs(baseTrimMs) { actual in
            guard let actual, abs(actual - baseTrimMs) < 0.001 else {
                stopFlag.markFailed()
                fputs("ERROR: Normal trim was not restored; this measurement is invalid.\n", stderr)
                return
            }
        }
        print("[airsync] SIGUSR2: requested normal trim (\(String(format: "%+.2f", baseTrimMs))ms)")
        fflush(stdout)
    }
    sigInt.resume()
    sigTerm.resume()
    sigUsr1.resume()
    sigUsr2.resume()
    return [sigInt, sigTerm, sigUsr1, sigUsr2]
}

nonisolated func makeCalibrationCallback(sema: DispatchSemaphore, stopFlag: AtomicStopFlag) -> @Sendable (Result<AcousticCalibrationResult, Error>) -> Void {
    { res in
        switch res {
        case .success(let r):
            print(String(format: "[airsync] Acoustic calibration applied: residual=%+.2fms -> baseDelay=%.2fms (prev=%.2fms, spread=%.2fms)",
                         r.residualErrorMs, r.newBaseDelayMs, r.previousBaseDelayMs, r.consistencyErrorMs))
            for probe in r.probes ?? [] {
                print(String(format: "[airsync] Probe %+.0fms: gap=%.2fms, agreeing bursts=%d/%d",
                             probe.offsetMs, probe.gapMs, probe.supportingBursts, probe.attemptedBursts))
            }
        case .failure(let err):
            if !(stopFlag.isStopped && (err as? AcousticCalibrationError).map({
                if case .cancelled = $0 { return true }; return false
            }) == true) { stopFlag.markFailed() }
            fputs("[airsync] ERROR: Acoustic calibration failed: \(err)\n", stderr)
        }
        fflush(stdout)
        sema.signal()
    }
}

var jsonlHandle: FileHandle?
if let path = telemetryJSONLPath {
    guard FileManager.default.createFile(atPath: path, contents: nil) else {
        fputs("ERROR: Cannot create telemetry evidence at \(path).\n", stderr)
        exit(1)
    }
    do { jsonlHandle = try FileHandle(forWritingTo: URL(fileURLWithPath: path)) }
    catch {
        fputs("ERROR: Cannot open telemetry evidence: \(error)\n", stderr)
        exit(1)
    }
}

nonisolated func makeRouteFailureCallback(engine: DualOutputEngine, stopFlag: AtomicStopFlag,
                                          stopSema: DispatchSemaphore) -> @Sendable (RouteRevalidationReason) -> Void {
    { [weak engine] reason in
        fputs("ERROR: Native receiver verification is required (\(reason)); reselect the intended HomePod and restart the CLI.\n", stderr)
        stopFlag.markFailed()
        if stopFlag.trigger() { engine?.stopAsync(); stopSema.signal() }
    }
}

nonisolated func makeStateFailureCallback(engine: DualOutputEngine, stopFlag: AtomicStopFlag,
                                          stopSema: DispatchSemaphore) -> @Sendable (SyncState) -> Void {
    { [weak engine] state in
        let message: String
        switch state {
        case .waitingForLocalOutput: message = "Local output disconnected"
        case .error(let detail): message = detail
        default: return
        }
        fputs("ERROR: Audio pipeline failed: \(message)\n", stderr)
        stopFlag.markFailed()
        if stopFlag.trigger() { engine?.stopAsync(); stopSema.signal() }
    }
}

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

engine.onRouteRevalidationRequired = makeRouteFailureCallback(engine: engine, stopFlag: stopFlag, stopSema: stopSema)
engine.onStateChanged = makeStateFailureCallback(engine: engine, stopFlag: stopFlag, stopSema: stopSema)

do {
    print("[airsync] Starting CoreAudio pipeline (macOS may prompt for System Audio Recording permission)...")
    fflush(stdout)
    try await startEngine(engine, config: cfg, stopFlag: stopFlag)
} catch {
    fputs("ERROR: Failed to start DualOutputEngine: \(error)\n", stderr)
    engine.stopSync()
    exit(1)
}

if runCalibrateOnStart && !stopFlag.isStopped {
    print("[airsync] Running optional live three-offset acoustic calibration (opens Built-in Mic briefly)...")
    fflush(stdout)
    let calSema = DispatchSemaphore(value: 0)
    engine.runInteractiveAcousticCalibration(amplitude: 0.30, completion: makeCalibrationCallback(sema: calSema, stopFlag: stopFlag))
    if !(await CLIAsyncWait.signal(calSema, timeout: Double(AcousticCalibrator.interactiveTimeoutSeconds), cancellation: stopFlag)) && !stopFlag.isStopped {
        engine.cancelAcousticCalibration()
        stopFlag.markFailed()
        fputs("ERROR: Calibration exceeded \(AcousticCalibrator.interactiveTimeoutSeconds) seconds; cancellation requested.\n", stderr)
    }
    if stopFlag.hasFailed {
        activeSignalSources.forEach { $0.cancel() }
        engine.stopSync()
        exit(1)
    }
}

struct TelemetryTick: Codable {
    let timestampISO8601: String
    let elapsedSec: Double
    let receiverDeviceID: String
    let receiverName: String
    let routeConfirmation: String
    let telemetry: DualOutputTelemetry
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
    if await CLIAsyncWait.signal(stopSema, timeout: waitSec, cancellation: stopFlag) {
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
        let tick = TelemetryTick(timestampISO8601: tickDateFmt.string(from: Date()), elapsedSec: elapsed,
                                 receiverDeviceID: receiver.deviceID ?? "", receiverName: receiver.name,
                                 routeConfirmation: routeConfirmation, telemetry: t)
        do {
            var line = try tickEncoder.encode(tick)
            line.append(0x0A)
            try fh.write(contentsOf: line)
        } catch {
            stopFlag.markFailed()
            fputs("ERROR: Telemetry evidence write failed: \(error)\n", stderr)
            break
        }
    }
}
do { try jsonlHandle?.close() }
catch {
    stopFlag.markFailed()
    fputs("ERROR: Telemetry evidence close failed: \(error)\n", stderr)
}

print("[airsync] Shutting down safely (fading out and restoring local device volume)...")
fflush(stdout)
activeSignalSources.forEach { $0.cancel() }
receiverBrowser.onDevicesChanged = nil
receiverBrowser.stop()
routeProofMonitor.stop()
engine.stopSync()
if engine.didCleanlyStop {
    print("[airsync] Clean exit.")
} else {
    stopFlag.markFailed()
    fputs("ERROR: Audio teardown failed; this run is not a passing validation.\n", stderr)
}
exit(stopFlag.hasFailed ? 1 : 0)
