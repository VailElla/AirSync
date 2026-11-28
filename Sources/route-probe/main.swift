import AirSyncCore
import AVFoundation
import CoreAudio
import Foundation

nonisolated func number(_ value: Double) -> String {
    value.isFinite ? String(format: "%.6g", value) : "INVALID(\(value))"
}

nonisolated func printDevice(_ d: HALDeviceInfo) {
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
    print("  sampleRate    : \(number(d.nominalSampleRate)) Hz  available=\(d.availableSampleRates.map(number))")
    print("  bufferFrames  : \(d.bufferFrameSizeOutput.map(String.init) ?? "nil")  range=\(d.bufferFrameSizeMin.map(number) ?? "nil")...\(d.bufferFrameSizeMax.map(number) ?? "nil")  (\(String(format: "%.2f", d.bufferDurationMs)) ms)")
    print("  latency(out)  : device=\(d.deviceLatencyOutput.map(String.init) ?? "nil")f (\(String(format: "%.2f", d.deviceLatencyMs)) ms), safety=\(d.safetyOffsetOutput.map(String.init) ?? "nil")f (\(String(format: "%.2f", d.safetyOffsetMs)) ms), stream=\(d.primaryOutputStreamLatency.map(String.init) ?? "nil")f (\(String(format: "%.2f", d.streamLatencyMs)) ms)")
    print("  clock         : domain=\(d.clockDomain.map { String(format: "0x%08X", $0) } ?? "nil")  source=\(d.clockSource.map { HALProber.fourCC($0) } ?? "nil")")
    print("  volume(out)   : main=\(d.volumeScalarMain.map { String(format: "%.3f", $0) } ?? "nil")(set=\(d.volumeSettableMain.map(String.init) ?? "nil")), ch1=\(d.volumeScalarCh1.map { String(format: "%.3f", $0) } ?? "nil")(set=\(d.volumeSettableCh1.map(String.init) ?? "nil")), ch2=\(d.volumeScalarCh2.map { String(format: "%.3f", $0) } ?? "nil"), muted=\(d.isMutedMain.map(String.init) ?? "nil")")
    if let engine = d.inferredAirPlayEngine {
        print("  airplayEngine : \(engine)")
    }
    if !d.streamsOutput.isEmpty {
        print("  outputStreams (\(d.streamsOutput.count)):")
        for s in d.streamsOutput {
            let vf = s.virtualFormat.map { "\($0.formatID) \(number($0.sampleRate))Hz \($0.channelsPerFrame)ch \($0.bitsPerChannel)b float=\($0.isFloat) nonInt=\($0.isNonInterleaved)" } ?? "nil"
            let pf = s.physicalFormat.map { "\($0.formatID) \(number($0.sampleRate))Hz \($0.channelsPerFrame)ch \($0.bitsPerChannel)b" } ?? "nil"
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

struct Options {
    var json = false
    var outputsOnly = false
    var processes = false
    var tcc = false
    var globalTap = false
    var help = false
    var probe: String?
    var duration = 10.0
    var watch: Double?
    var jsonOut: String?
    var airplayUID: String?
    var localUID = "BuiltInSpeakerDevice"

    static func parse(_ args: [String]) throws -> Options {
        var result = Options()
        var seen = Set<String>()
        var i = 0
        while i < args.count {
            let flag = args[i]
            guard seen.insert(flag).inserted else { throw DiagnosticProbeError.invalidArgument("Duplicate option: \(flag)") }
            func value() throws -> String {
                guard i + 1 < args.count, !args[i + 1].hasPrefix("--"), !args[i + 1].isEmpty else {
                    throw DiagnosticProbeError.invalidArgument("Missing value for \(flag)")
                }
                i += 1
                return args[i]
            }
            func seconds(_ raw: String) throws -> Double {
                guard let duration = Double(raw), duration.isFinite, (0.05...600).contains(duration) else {
                    throw DiagnosticProbeError.invalidArgument("\(flag) must be finite and between 0.05 and 600 seconds")
                }
                return duration
            }
            switch flag {
            case "--help", "-h": result.help = true
            case "--json": result.json = true
            case "--outputs-only": result.outputsOnly = true
            case "--processes": result.processes = true
            case "--tcc": result.tcc = true
            case "--global-tap": result.globalTap = true
            case "--probe-p0", "--probe-p1", "--probe-tap-layouts", "--probe-clocks":
                guard result.probe == nil else { throw DiagnosticProbeError.invalidArgument("Choose exactly one probe mode") }
                result.probe = flag
            case "--duration": result.duration = try seconds(value())
            case "--watch":
                if i + 1 < args.count && !args[i + 1].hasPrefix("--") {
                    result.watch = try seconds(value())
                } else { result.watch = 10 }
            case "--json-out": result.jsonOut = try value()
            case "--airplay-uid": result.airplayUID = try value()
            case "--local-uid": result.localUID = try value()
            default: throw DiagnosticProbeError.invalidArgument("Unknown option: \(flag)")
            }
            i += 1
        }
        if result.help { return result }
        if result.json && (result.watch != nil || result.tcc || result.processes) {
            throw DiagnosticProbeError.invalidArgument("--json cannot be combined with textual --watch/--tcc/--processes output")
        }
        if result.probe != nil && (result.watch != nil || result.tcc || result.processes) {
            throw DiagnosticProbeError.invalidArgument("Run --watch/--tcc/--processes separately from a probe")
        }
        if result.globalTap && result.probe != "--probe-p1" && result.probe != "--probe-tap-layouts" {
            throw DiagnosticProbeError.invalidArgument("--global-tap requires --probe-p1 or --probe-tap-layouts")
        }
        if seen.contains("--duration") && result.probe != "--probe-clocks" {
            throw DiagnosticProbeError.invalidArgument("--duration requires --probe-clocks")
        }
        if result.probe == nil && (result.airplayUID != nil || seen.contains("--local-uid")) {
            throw DiagnosticProbeError.invalidArgument("Endpoint selection requires an explicit probe mode")
        }
        return result
    }
}

final class WatchStatus: @unchecked Sendable {
    private let lock = NSLock()
    private var failed = false
    func recordFailure() { lock.lock(); failed = true; lock.unlock() }
    var hasFailed: Bool { lock.lock(); defer { lock.unlock() }; return failed }
}

nonisolated func writeJSON<T: Encodable>(_ value: T, options: Options) throws {
    guard options.json || options.jsonOut != nil else { return }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    // Non-finite measurements are invalid evidence. JSONEncoder must reject them.
    let data = try encoder.encode(value)
    if let path = options.jsonOut {
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        fputs("Saved JSON to \(path)\n", stderr)
    }
    if options.json {
        guard let json = String(data: data, encoding: .utf8) else {
            throw DiagnosticProbeError.unavailable("JSON encoding did not produce UTF-8")
        }
        print(json)
    }
}

nonisolated func selectedEndpoints(_ options: Options) throws -> (HALDeviceInfo, HALDeviceInfo) {
    let snapshot = HALProber.snapshot(outputsOnly: true)
    let airplay: HALDeviceInfo?
    if let uid = options.airplayUID {
        airplay = snapshot.devices.first { $0.uid == uid }
    } else {
        airplay = snapshot.devices.first { $0.objectID == snapshot.defaultOutputDeviceID }
    }
    guard let airplay, airplay.transportRaw == kAudioDeviceTransportTypeAirPlay,
          airplay.isAlive, airplay.outputChannels > 0,
          let local = snapshot.devices.first(where: { $0.uid == options.localUID && $0.isAlive && $0.outputChannels > 0 }),
          local.objectID != airplay.objectID else {
        throw DiagnosticProbeError.unavailable("Select a live AirPlay default output or pass --airplay-uid, plus a distinct live --local-uid (default BuiltInSpeakerDevice)")
    }
    fputs("Selected HAL endpoints: AirPlay=\(airplay.uid) (\(airplay.name)); local=\(local.uid) (\(local.name)). A HAL UID is not confirmation of physical HomePod identity.\n", stderr)
    return (airplay, local)
}

nonisolated func reportFailures(_ failures: [String]) -> Int32 {
    for failure in failures { fputs("FAILED: \(failure)\n", stderr) }
    return failures.isEmpty ? 0 : 1
}

nonisolated func runRouteProbe() throws -> Int32 {
    let options = try Options.parse(Array(CommandLine.arguments.dropFirst()))
    if options.help {
        print("""
        Usage: route-probe [--json] [--json-out PATH] [--outputs-only] [--processes] [--tcc] [--watch [SECONDS]]
               route-probe (--probe-p0 | --probe-p1 | --probe-tap-layouts | --probe-clocks)
                           [--airplay-uid UID] [--local-uid UID] [--json] [--json-out PATH]
                           [--duration SECONDS] [--global-tap]
        Default operation only reads HAL state. Probes explicitly create temporary audio resources;
        clock/P0 outputs are silent, P1 captures system audio and may require TCC approval.
        --duration applies to clocks (0.05...600 seconds). --global-tap explicitly enables
        the historical global capture experiment for P1/layouts; default capture is device-scoped.
        Without --airplay-uid the current live AirPlay default is required. No route is switched.
        A reused AirPlay HAL UID does not prove the identity of the physical receiver.
        Probe failures, incomplete data, cleanup failures and JSON write errors exit nonzero.
        """)
        return 0
    }
    if let probe = options.probe {
        let (airplay, local) = try selectedEndpoints(options)
        switch probe {
        case "--probe-tap-layouts":
            let results = try ClockBenchProber.probeTapLayoutsNonBlocking(
                airplayUID: airplay.uid, builtinUID: local.uid, globalCapture: options.globalTap)
            if !options.json {
                for result in results {
                    print("[\(result.mode)] tap=\(result.tapCreateStatusString) aggregate=\(result.aggCreateStatusString ?? "n/a") in=\(result.aggInputChannels ?? 0) out=\(result.aggOutputChannels ?? 0) sr=\(result.aggSampleRate.map(number) ?? "n/a")")
                    print("  \(result.notes)")
                }
            }
            try writeJSON(results, options: options)
            return reportFailures(results.flatMap(\.failures) + (results.count == 5 ? [] : ["Incomplete layout matrix"]))
        case "--probe-clocks":
            let report = try ClockBenchProber.runDualClockBench(airplay: airplay, builtin: local, durationSeconds: options.duration)
            if !options.json {
                for device in [report.airplay, report.builtin] {
                    print("[\(device.deviceName)] start=\(device.startStatusString) callbacks=\(device.callbackCount) frames=\(device.totalFrames) elapsed=\(number(device.elapsedHostSeconds))s")
                    print("  nominal=\(number(device.nominalSampleRate))Hz measured=\(number(device.measuredSampleRateHz))Hz drift=\(number(device.driftFromNominalPPM))ppm discontinuities=\(device.sampleTimeDiscontinuities)")
                    print("  period p50/p95/p99/max=\(number(device.callbackPeriodP50Ms))/\(number(device.callbackPeriodP95Ms))/\(number(device.callbackPeriodP99Ms))/\(number(device.callbackPeriodMaxMs))ms schedule mean=\(number(device.schedAheadMeanMs))ms")
                }
                print("Normalized relative clock drift: \(number(report.relativeDriftAirPlayVsBuiltInPPM))ppm")
                for note in report.notes { print("  \(note)") }
            }
            try writeJSON(report, options: options)
            return reportFailures(report.failures)
        case "--probe-p0":
            let results = try MultiOutputProber.runMatrix(airplayUID: airplay.uid, builtinUID: local.uid)
            if !options.json {
                for result in results {
                    print("[\(result.label)] create=\(result.createStatusString) start=\(result.ioProcStartStatusString ?? "n/a") callbacks=\(result.callbacksInWindow)")
                    print("  out=\(result.aggregateOutputChannels ?? 0) buffers=\(result.aggregateOutputBuffers ?? []) sr=\(result.aggregateSampleRate.map(number) ?? "n/a") \(result.notes)")
                }
            }
            try writeJSON(results, options: options)
            return reportFailures(results.flatMap(\.failures) + (results.count == 6 ? [] : ["Incomplete P0 matrix"]))
        case "--probe-p1":
            var results: [P1TapProbeResult] = []
            for (name, backing) in [("P1-i: Tap + local output", Optional(local.uid)),
                                    ("P1-ii: Tap-only aggregate", nil),
                                    ("P1-iii: Tap + AirPlay", Optional(airplay.uid))] {
                let result = try TapProber.probeTap(mode: name, backingSubDeviceUID: backing,
                    airplayUID: airplay.uid, globalCapture: options.globalTap)
                results.append(result)
                if !options.json {
                    print("[\(result.mode)] tap=\(result.tapCreateStatusString) aggregate=\(result.aggCreateStatusString ?? "n/a") start=\(result.ioProcStartStatusString ?? "n/a")")
                    print("  callbacks=\(result.callbacks) nonSilent=\(result.nonSilentCallbacks) peak=\(result.peakAbsSample) rms=\(number(result.rmsDBFS))dBFS")
                    print("  \(result.notes)")
                }
                if result.failures.contains(where: { $0.contains("cleanup") || $0.contains("did not drain") }) { break }
                Thread.sleep(forTimeInterval: 0.35)
            }
            try writeJSON(results, options: options)
            return reportFailures(results.flatMap(\.failures) + (results.count == 3 ? [] : ["Incomplete P1 matrix"]))
        default: throw DiagnosticProbeError.invalidArgument("Unsupported probe mode")
        }
    }

    if options.tcc {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        print("TCC Microphone authorizationStatus = \(status.rawValue)")
    }
    let snapshot = HALProber.snapshot(outputsOnly: options.outputsOnly)
    try writeJSON(snapshot, options: options)
    if !options.json {
        print("HAL Snapshot @ \(snapshot.timestampISO8601)")
        print("Default Output=\(snapshot.defaultOutputDeviceID) Default System Output=\(snapshot.defaultSystemOutputDeviceID) Default Input=\(snapshot.defaultInputDeviceID)\n")
        for device in snapshot.devices { printDevice(device) }
        if options.processes {
            for process in HALProber.audioProcesses() where process.isRunning || process.isRunningOutput {
                print("process obj=\(process.objectID) pid=\(process.pid) running=\(process.isRunning) output=\(process.isRunningOutput) bundle=\(process.bundleID)")
            }
        }
    }
    if let seconds = options.watch {
        let status = WatchStatus()
        let monitor = HALMonitor { event in
            if event.source == "Monitor:RegistrationFailed" { status.recordFailure() }
            print("[\(event.timestampISO8601)] \(event.source) sel=\(event.selector) -> \(event.detail)")
            fflush(stdout)
        }
        monitor.start()
        defer { monitor.stop() }
        // HALMonitor has its own queue. Keep the main executor free for platform IPC.
        Thread.sleep(forTimeInterval: seconds)
        if status.hasFailed { return reportFailures(["HAL event watch did not register all listeners"]) }
    }
    return 0
}

// Swift 6 main.swift is MainActor-isolated. The entire diagnostic lifecycle,
// including synchronous TCC-gated IOProc creation, runs on this worker task.
let probeExitStatus = await Task.detached(priority: .userInitiated) { () -> Int32 in
    do { return try runRouteProbe() }
    catch {
        fputs("ERROR: \(error)\n", stderr)
        return 1
    }
}.value
exit(probeExitStatus)
