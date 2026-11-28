import AirSyncCore
import AVFoundation
import CoreAudio
import Foundation

func printDevice(_ d: HALDeviceInfo) {
    var tags: [String] = []
    if d.isDefaultOutput { tags.append("DEFAULT_OUT") }
    if d.isDefaultSystemOutput { tags.append("DEFAULT_SYS_OUT") }
    if d.isDefaultInput { tags.append("DEFAULT_IN") }
    let tagStr = tags.isEmpty ? "" : "  [\(tags.joined(separator: ", "))]"

    print("=== \(d.name) (id=\(d.objectID))\(tagStr) ===")
    print("  uid           : \(d.uid)")
    print("  manufacturer  : \(d.manufacturer)  modelUID=\(d.modelUID ?? "nil")")
    print("  transport     : \(d.transportType) (0x\(String(format: "%08X", d.transportRaw)))  alive=\(d.isAlive)  hidden=\(d.isHidden.map(String.init) ?? "nil")  running=\(d.isRunningSomewhere)")
    print("  channels      : in=\(d.inputChannels)  out=\(d.outputChannels)  outBuffers=\(d.outputBufferLayouts)")
    print("  sampleRate    : \(Int(d.nominalSampleRate)) Hz  available=\(d.availableSampleRates.map { Int($0) })")
    print("  bufferFrames  : \(d.bufferFrameSizeOutput.map(String.init) ?? "nil")  range=\(d.bufferFrameSizeMin.map { Int($0) } ?? -1)...\(d.bufferFrameSizeMax.map { Int($0) } ?? -1)  (\(String(format: "%.2f", d.bufferDurationMs)) ms)")
    print("  latency(out)  : device=\(d.deviceLatencyOutput.map(String.init) ?? "nil")f (\(String(format: "%.2f", d.deviceLatencyMs)) ms), safety=\(d.safetyOffsetOutput.map(String.init) ?? "nil")f (\(String(format: "%.2f", d.safetyOffsetMs)) ms), stream=\(d.primaryOutputStreamLatency.map(String.init) ?? "nil")f (\(String(format: "%.2f", d.streamLatencyMs)) ms)")
    print("  clock         : domain=\(d.clockDomain.map { String(format: "0x%08X", $0) } ?? "nil")  source=\(d.clockSource.map { HALProber.fourCC($0) } ?? "nil")")
    print("  volume(out)   : main=\(d.volumeScalarMain.map { String(format: "%.3f", $0) } ?? "nil")(set=\(d.volumeSettableMain.map(String.init) ?? "nil")), ch1=\(d.volumeScalarCh1.map { String(format: "%.3f", $0) } ?? "nil")(set=\(d.volumeSettableCh1.map(String.init) ?? "nil")), ch2=\(d.volumeScalarCh2.map { String(format: "%.3f", $0) } ?? "nil"), muted=\(d.isMutedMain.map(String.init) ?? "nil")")
    if let engine = d.inferredAirPlayEngine {
        print("  airplayEngine : \(engine)")
    }
    if !d.streamsOutput.isEmpty {
        print("  outputStreams (\(d.streamsOutput.count)):")
        for s in d.streamsOutput {
            let vf = s.virtualFormat.map { "\($0.formatID) \(Int($0.sampleRate))Hz \($0.channelsPerFrame)ch \($0.bitsPerChannel)b float=\($0.isFloat) nonInt=\($0.isNonInterleaved)" } ?? "nil"
            let pf = s.physicalFormat.map { "\($0.formatID) \(Int($0.sampleRate))Hz \($0.channelsPerFrame)ch \($0.bitsPerChannel)b" } ?? "nil"
            print("    stream \(s.streamID): active=\(s.isActive.map(String.init) ?? "nil") startCh=\(s.startingChannel.map(String.init) ?? "nil") term=\(s.terminalType ?? "nil") lat=\(s.streamLatencyFrames.map(String.init) ?? "nil")f")
            print("      virtual : \(vf)")
            print("      physical: \(pf)")
        }
    }
    let accessSummary = d.propertyAccess.map { p in
        if !p.hasProperty { return "\(p.name):missing" }
        let rw = (p.isSettable == true) ? "RW" : "RO"
        return "\(p.name):\(rw)(get=\(HALProber.statusString(p.getStatus)))"
    }.joined(separator: ", ")
    print("  properties    : \(accessSummary)")
    print("")
}

let args = Array(CommandLine.arguments.dropFirst())
let jsonMode = args.contains("--json")
let outputsOnly = args.contains("--outputs-only")
let showProcesses = args.contains("--processes")
let probeP0 = args.contains("--probe-p0")
let probeP1 = args.contains("--probe-p1")
let probeTapLayouts = args.contains("--probe-tap-layouts")
let probeClocks = args.contains("--probe-clocks")
let clockDurIdx = args.firstIndex(of: "--duration")
let clockDuration: Double = clockDurIdx.flatMap { ($0 + 1 < args.count) ? Double(args[$0 + 1]) : nil } ?? 10.0
let checkTCC = args.contains("--tcc")
let jsonOutIdx = args.firstIndex(of: "--json-out")
let jsonOutPath: String? = jsonOutIdx.flatMap { ($0 + 1 < args.count) ? args[$0 + 1] : nil }
let watchIdx = args.firstIndex(of: "--watch")
let watchSeconds: Double? = watchIdx.flatMap { idx in
    if idx + 1 < args.count, let s = Double(args[idx + 1]) { return s }
    return 10.0
}

if checkTCC {
    let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    let statusName: String
    switch micStatus {
    case .notDetermined: statusName = "notDetermined"
    case .restricted: statusName = "restricted"
    case .denied: statusName = "denied"
    case .authorized: statusName = "authorized"
    @unknown default: statusName = "unknown(\(micStatus.rawValue))"
    }
    print("TCC Microphone authorizationStatus = \(statusName)")
}

if probeTapLayouts {
    let snap = HALProber.snapshot(outputsOnly: true)
    guard let airplay = snap.devices.first(where: { $0.transportRaw == kAudioDeviceTransportTypeAirPlay }),
          let builtin = snap.devices.first(where: { $0.uid == "BuiltInSpeakerDevice" }) else {
        fputs("ERROR: Need both AirPlay and BuiltInSpeakerDevice.\n", stderr)
        exit(1)
    }
    print("=== M1 P1/P2 Process Tap + Aggregate Layout Probe (Non-Blocking) ===")
    let results = ClockBenchProber.probeTapLayoutsNonBlocking(airplayUID: airplay.uid, builtinUID: builtin.uid)
    for r in results {
        print("[\(r.mode)]")
        print("  tap=\(r.tapCreateStatusString)  agg=\(r.aggCreateStatusString ?? "n/a")  inCh=\(r.aggInputChannels.map(String.init) ?? "nil")  outCh=\(r.aggOutputChannels.map(String.init) ?? "nil")  outBufs=\(r.aggOutputBuffers.map { "\($0)" } ?? "nil")")
        print("  aggSR=\(r.aggSampleRate.map { "\(Int($0))" } ?? "nil")  bufF=\(r.aggBufferFrames.map(String.init) ?? "nil")  streamLats=\(r.aggStreamLatenciesOutput)  clockDom=\(r.aggClockDomain.map { String(format: "0x%08X", $0) } ?? "nil")")
        print("  airplayDuring: \(r.airplayStreamLatencyDuring)f @ \(Int(r.airplaySRDuring))Hz\n")
    }
    if let outPath = jsonOutPath {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(results) {
            try? data.write(to: URL(fileURLWithPath: outPath))
            print("Saved tap layout JSON to \(outPath)")
        }
    }
    exit(0)
}

if probeClocks {
    let snap = HALProber.snapshot(outputsOnly: true)
    guard let airplay = snap.devices.first(where: { $0.transportRaw == kAudioDeviceTransportTypeAirPlay }),
          let builtin = snap.devices.first(where: { $0.uid == "BuiltInSpeakerDevice" }) else {
        fputs("ERROR: Need both AirPlay and BuiltInSpeakerDevice.\n", stderr)
        exit(1)
    }
    print("=== M0/M2 Dual-Device Real Clock Drift & Timestamp Bench (\(clockDuration)s, silent) ===")
    let report = ClockBenchProber.runDualClockBench(airplay: airplay, builtin: builtin, durationSeconds: clockDuration)
    for dev in [report.airplay, report.builtin] {
        print("[\(dev.deviceName)] start=\(dev.startStatusString) cbs=\(dev.callbackCount) frames=\(dev.totalFrames) elapsed=\(String(format: "%.3fs", dev.elapsedHostSeconds))")
        print("  nominalSR=\(Int(dev.nominalSampleRate))Hz  measuredSR=\(String(format: "%.4f", dev.measuredSampleRateHz))Hz  driftFromNominal=\(String(format: "%+.2f", dev.driftFromNominalPPM)) ppm  rateScalar=\(dev.mRateScalarMean.map { String(format: "%.6f", $0) } ?? "nil")")
        print("  periodMs: p50=\(String(format: "%.3f", dev.callbackPeriodP50Ms)) p95=\(String(format: "%.3f", dev.callbackPeriodP95Ms)) p99=\(String(format: "%.3f", dev.callbackPeriodP99Ms)) max=\(String(format: "%.3f", dev.callbackPeriodMaxMs))  discont=\(dev.sampleTimeDiscontinuities)")
        print("  schedAhead(outHT-nowHT): p50=\(String(format: "%.3f", dev.schedAheadP50Ms))ms p95=\(String(format: "%.3f", dev.schedAheadP95Ms))ms mean=\(String(format: "%.3f", dev.schedAheadMeanMs))ms  (devLat=\(dev.deviceLatencyFrames)f safe=\(dev.safetyOffsetFrames)f streamLat=\(dev.streamLatencyFrames)f buf=\(dev.bufferFrames)f)\n")
    }
    print("Relative Clock Drift (AirPlay vs BuiltIn): \(String(format: "%+.2f", report.relativeDriftAirPlayVsBuiltInPPM)) ppm")
    print("AirPlay before/after: \(report.airplayStreamLatencyBefore)f@\(Int(report.airplaySRBefore))Hz -> \(report.airplayStreamLatencyAfter)f@\(Int(report.airplaySRAfter))Hz")
    for n in report.notes { print("  note: \(n)") }
    if let outPath = jsonOutPath {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(report) {
            try? data.write(to: URL(fileURLWithPath: outPath))
            print("Saved clock bench JSON to \(outPath)")
        }
    }
    exit(0)
}

if probeP0 {
    let snap = HALProber.snapshot(outputsOnly: true)
    guard let airplay = snap.devices.first(where: { $0.transportRaw == kAudioDeviceTransportTypeAirPlay }),
          let builtin = snap.devices.first(where: { $0.uid == "BuiltInSpeakerDevice" }) else {
        fputs("ERROR: Need both AirPlay and BuiltInSpeakerDevice present for --probe-p0.\n", stderr)
        exit(1)
    }
    print("=== M1 P0 Multi-Output / Aggregate Matrix Probe ===")
    print("AirPlay : \(airplay.name) uid=\(airplay.uid) sr=\(Int(airplay.nominalSampleRate)) streamLat=\(airplay.primaryOutputStreamLatency ?? 0)f")
    print("BuiltIn : \(builtin.name) uid=\(builtin.uid) sr=\(Int(builtin.nominalSampleRate)) streamLat=\(builtin.primaryOutputStreamLatency ?? 0)f\n")
    let results = MultiOutputProber.runMatrix(airplayUID: airplay.uid, builtinUID: builtin.uid, windowSeconds: 1.2, playSoftTone: false)
    for r in results {
        print("[\(r.label)]")
        print("  create=\(r.createStatusString)  ioStart=\(r.ioProcStartStatusString ?? "n/a")  callbacks=\(r.callbacksInWindow)  avgSchedAhead=\(r.avgSchedAheadMs.map { String(format: "%.2fms", $0) } ?? "n/a")")
        print("  agg: outCh=\(r.aggregateOutputChannels.map(String.init) ?? "nil") bufs=\(r.aggregateOutputBuffers.map { "\($0)" } ?? "nil") sr=\(r.aggregateSampleRate.map { "\(Int($0))" } ?? "nil") bufF=\(r.aggregateBufferFrames.map(String.init) ?? "nil") devLat=\(r.aggregateDeviceLatency.map(String.init) ?? "nil") safe=\(r.aggregateSafetyOffset.map(String.init) ?? "nil") streamLats=\(r.aggregateStreamLatencies) volRW=\(r.aggregateVolumeSettable.map(String.init) ?? "nil")")
        print("  airplay: before=\(r.airplayBeforeStreamLat)f@\(Int(r.airplayBeforeSR))Hz during=\(r.airplayDuringStreamLat.map(String.init) ?? "nil")f@\(r.airplayDuringSR.map { "\(Int($0))" } ?? "nil")Hz(buf=\(r.airplayDuringBufferFrames.map(String.init) ?? "nil"),run=\(r.airplayDuringRunning.map(String.init) ?? "nil")) after=\(r.airplayAfterStreamLat.map(String.init) ?? "nil")f")
        print("  notes: \(r.notes)\n")
    }
    if let outPath = jsonOutPath {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(results) {
            try? data.write(to: URL(fileURLWithPath: outPath))
            print("Saved P0 matrix JSON to \(outPath)")
        }
    }
    exit(0)
}

if probeP1 {
    let snap = HALProber.snapshot(outputsOnly: true)
    guard let airplay = snap.devices.first(where: { $0.transportRaw == kAudioDeviceTransportTypeAirPlay }),
          let builtin = snap.devices.first(where: { $0.uid == "BuiltInSpeakerDevice" }) else {
        fputs("ERROR: Need both AirPlay and BuiltInSpeakerDevice present for --probe-p1.\n", stderr)
        exit(1)
    }
    print("=== M1 P1 Process Tap Probe ===")
    let modes: [(String, String?)] = [
        ("P1-i: Tap + BuiltInSpeakerDevice single-aggregate", builtin.uid),
        ("P1-ii: Tap-only aggregate (no sub-device)", nil),
        ("P1-iii: Tap + AirPlay sub-device", airplay.uid),
    ]
    var results: [P1TapProbeResult] = []
    for (modeName, subUID) in modes {
        let r = TapProber.probeTap(mode: modeName, backingSubDeviceUID: subUID, airplayUID: airplay.uid, durationSeconds: 2.0)
        results.append(r)
        print("[\(r.mode)]")
        print("  tapCreate=\(r.tapCreateStatusString)  aggCreate=\(r.aggCreateStatusString ?? "n/a")  ioStart=\(r.ioProcStartStatusString ?? "n/a")  selfProcObj=\(r.selfProcessObjectID.map(String.init) ?? "nil")")
        if let fmt = r.tapFormat {
            print("  tapFormat: \(fmt.formatID) \(Int(fmt.sampleRate))Hz \(fmt.channelsPerFrame)ch \(fmt.bitsPerChannel)b float=\(fmt.isFloat) nonInt=\(fmt.isNonInterleaved)")
        }
        print("  io: cbs=\(r.callbacks) nonSilent=\(r.nonSilentCallbacks) peak=\(String(format: "%.5f", r.peakAbsSample)) rms=\(String(format: "%.1f", r.rmsDBFS))dBFS inBufs=\(r.inputBufferCount)(ch0=\(r.inputChannelsFirstBuffer)) outBufs=\(r.outputBufferCount)")
        print("  airplay: before=\(r.airplayBeforeStreamLat)f@\(Int(r.airplayBeforeSR))Hz during=\(r.airplayDuringStreamLat)f@\(Int(r.airplayDuringSR))Hz running=\(r.airplayDuringRunning)")
        print("  suspectedTCCDenied=\(r.suspectedTCCDenied)  notes=\(r.notes)\n")
        Thread.sleep(forTimeInterval: 0.35)
    }
    if let outPath = jsonOutPath {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(results) {
            try? data.write(to: URL(fileURLWithPath: outPath))
            print("Saved P1 tap probe JSON to \(outPath)")
        }
    }
    exit(0)
}

let snap = HALProber.snapshot(outputsOnly: outputsOnly)

if jsonMode {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? enc.encode(snap), let str = String(data: data, encoding: .utf8) {
        print(str)
    }
} else {
    print("HAL Snapshot @ \(snap.timestampISO8601)")
    print("Default Output=\(snap.defaultOutputDeviceID)  Default System Output=\(snap.defaultSystemOutputDeviceID)  Default Input=\(snap.defaultInputDeviceID)")
    print("")
    for dev in snap.devices {
        printDevice(dev)
    }
    if showProcesses {
        print("=== Active CoreAudio Processes ===")
        for p in HALProber.audioProcesses() where p.isRunning || p.isRunningOutput {
            print("  obj=\(p.objectID) pid=\(p.pid) running=\(p.isRunning) runningOut=\(p.isRunningOutput) bundle=\(p.bundleID)")
        }
        print("")
    }
}

if let secs = watchSeconds {
    print("--- Watching HAL events for \(secs) s ---")
    fflush(stdout)
    let monitor = HALMonitor { event in
        print("[\(event.timestampISO8601)] \(event.source) sel=\(event.selector) -> \(event.detail)")
        fflush(stdout)
    }
    monitor.start()
    RunLoop.main.run(until: Date().addingTimeInterval(secs))
    monitor.stop()
}
