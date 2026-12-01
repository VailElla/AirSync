import Foundation

public enum SyncState: Equatable, Sendable {
    case idle
    case starting
    case awaitingTCC
    case active
    case calibrating
    case homepodDisconnected
    case fallbackLocalOnly
    case reconnecting
    case sleeping
    case tccDenied
    case error(String)

    /// Silence alone can put an otherwise live pipeline into tccDenied. An explicit
    /// test sound can distinguish a quiet room from unavailable system audio.
    public var canRequestAcousticCalibration: Bool { self == .active || self == .tccDenied }
}

public enum SyncEvent: Equatable, Sendable {
    case userStart(homepodUID: String, localUID: String, initialDefaultUID: String)
    case userStop
    case ioProcCreating // macOS 27.2 triggers TCC inside AudioDeviceCreateIOProcID
    case pipelineStarted
    case audioSignalDetected
    case silentCallbacksThresholdReached
    case homepodDisconnected
    case homepodReappeared(newUID: String)
    case localDeviceDisconnected
    case localDeviceReappeared
    case localDeviceReappearedWithHomePodState(homepodUID: String?)
    case sampleRateChanged(newRate: Double)
    case calibrationRequested
    case calibrationFinished(offsetMs: Double)
    case calibrationFailed(String)
    case systemWillSleep
    case systemDidWake(homepodPresent: Bool)
    case pipelineFailed(String)
}

public enum SyncAction: Equatable, Sendable {
    case startDualPipeline(homepodUID: String, localUID: String)
    case stopDualPipeline(fadeOut: Bool)
    case switchDefaultOutputToLocalFallback(localUID: String)
    case restoreDefaultOutput(uid: String)
    case warmRestartPipeline(reason: String)
    case runAcousticCalibration
    case applyCalibratedDelayMs(Double)
    case notifyTCCRequired
    case log(String)
}

/// Pure deterministic finite state machine managing dual-output lifecycle,
/// HomePod disconnect/reconnect resilience, sleep/wake recovery, format changes, and TCC handling.
public struct SyncStateMachine: Sendable {
    public private(set) var state: SyncState = .idle
    public private(set) var homepodUID: String?
    public private(set) var localUID: String?
    public private(set) var initialDefaultOutputUID: String?
    public private(set) var reconnectCount: Int = 0
    public private(set) var calibrationCount: Int = 0
    public private(set) var lastCalibratedDelayMs: Double?
    public private(set) var hasEverReceivedAudio: Bool = false
    private var pendingReconnectRecalibration: Bool = false
    private var wasFallbackBeforeSleep: Bool = false
    private var isLocalDeviceMissing: Bool = false
    private var reconnectingFromLocalMissing: Bool = false

    public init() {}

    @discardableResult
    public mutating func handle(_ event: SyncEvent) -> [SyncAction] {
        switch event {
        case .userStart(let hpUID, let locUID, let initDef):
            guard state == .idle || state == .tccDenied || isErrorState else {
                return [.log("Ignored userStart in state \(state)")]
            }
            homepodUID = hpUID
            localUID = locUID
            initialDefaultOutputUID = initDef
            hasEverReceivedAudio = false
            lastCalibratedDelayMs = nil
            pendingReconnectRecalibration = false
            wasFallbackBeforeSleep = false
            isLocalDeviceMissing = false
            reconnectingFromLocalMissing = false
            state = .starting
            return [
                .log("Starting dual output: HomePod=\(hpUID), Local=\(locUID)"),
                .startDualPipeline(homepodUID: hpUID, localUID: locUID),
            ]

        case .ioProcCreating:
            if state == .starting || state == .reconnecting {
                if state == .reconnecting {
                    pendingReconnectRecalibration = true
                }
                state = .awaitingTCC
                return [.log("Creating Tap IOProc (may await TCC System Audio Recording approval)")]
            }
            return []

        case .pipelineStarted:
            guard state == .starting || state == .awaitingTCC || state == .tccDenied || state == .reconnecting else { return [] }
            let wasReconnecting = (state == .reconnecting) || pendingReconnectRecalibration
            pendingReconnectRecalibration = false
            wasFallbackBeforeSleep = false
            reconnectingFromLocalMissing = false
            state = .active
            var actions: [SyncAction] = [.log("Dual-output pipeline active")]
            if wasReconnecting {
                reconnectCount += 1
                state = .calibrating
                actions.append(.log("HomePod reconnected (#\(reconnectCount)); triggering recalibration"))
                actions.append(.runAcousticCalibration)
            }
            return actions

        case .audioSignalDetected:
            guard state == .active || state == .calibrating || state == .awaitingTCC || state == .tccDenied else { return [] }
            hasEverReceivedAudio = true
            if state == .awaitingTCC || state == .tccDenied {
                state = .active
            }
            return []

        case .silentCallbacksThresholdReached:
            if (state == .active || state == .awaitingTCC) && !hasEverReceivedAudio {
                state = .tccDenied
                return [
                    .log("Suspected TCC System Audio Recording denial (continuous silence)"),
                    .notifyTCCRequired,
                ]
            }
            return []

        case .homepodDisconnected:
            guard state == .active || state == .calibrating || state == .starting || state == .awaitingTCC || state == .tccDenied || state == .reconnecting || (isErrorState && !isLocalDeviceMissing) else {
                return []
            }
            pendingReconnectRecalibration = false
            reconnectingFromLocalMissing = false
            state = .fallbackLocalOnly
            var actions: [SyncAction] = [
                .log("HomePod disconnected! Stopping dual tap bridge and switching to Mac local speaker fallback"),
                .stopDualPipeline(fadeOut: true),
            ]
            if let loc = localUID {
                actions.append(.switchDefaultOutputToLocalFallback(localUID: loc))
            }
            return actions

        case .homepodReappeared(let newUID):
            guard state == .fallbackLocalOnly || state == .homepodDisconnected || (isErrorState && !isLocalDeviceMissing) else {
                return []
            }
            homepodUID = newUID
            pendingReconnectRecalibration = true
            wasFallbackBeforeSleep = false
            reconnectingFromLocalMissing = false
            state = .reconnecting
            var actions: [SyncAction] = [
                .log("HomePod reappeared (uid=\(newUID)); restoring route and restarting dual output"),
                .restoreDefaultOutput(uid: newUID),
            ]
            if let loc = localUID {
                actions.append(.startDualPipeline(homepodUID: newUID, localUID: loc))
            }
            return actions

        case .localDeviceDisconnected:
            guard state == .active || state == .calibrating || state == .starting || state == .awaitingTCC || state == .tccDenied || state == .reconnecting else {
                return []
            }
            pendingReconnectRecalibration = false
            reconnectingFromLocalMissing = false
            isLocalDeviceMissing = true
            state = .error("Local output device disconnected")
            return [
                .log("Local output device lost; stopping tap bridge cleanly (HomePod native path preserved)"),
                .stopDualPipeline(fadeOut: false),
            ]

        case .localDeviceReappeared:
            if case .error = state, isLocalDeviceMissing, let hp = homepodUID, let loc = localUID {
                isLocalDeviceMissing = false
                reconnectingFromLocalMissing = true
                pendingReconnectRecalibration = true
                state = .reconnecting
                return [
                    .log("Local output device restored; restarting dual output"),
                    .startDualPipeline(homepodUID: hp, localUID: loc),
                ]
            }
            return []

        case .localDeviceReappearedWithHomePodState(let liveHomePodUID):
            guard case .error = state, isLocalDeviceMissing, let loc = localUID else {
                return []
            }
            isLocalDeviceMissing = false
            if let hp = liveHomePodUID {
                let uidChanged = (hp != homepodUID)
                homepodUID = hp
                reconnectingFromLocalMissing = true
                pendingReconnectRecalibration = true
                state = .reconnecting
                var actions: [SyncAction] = [
                    .log("Local output device restored (HomePod uid=\(hp)); restarting dual output"),
                ]
                if uidChanged {
                    actions.append(.restoreDefaultOutput(uid: hp))
                }
                actions.append(.startDualPipeline(homepodUID: hp, localUID: loc))
                return actions
            } else {
                reconnectingFromLocalMissing = false
                pendingReconnectRecalibration = false
                state = .fallbackLocalOnly
                return [
                    .log("Local output device restored while HomePod absent; switching to Mac local fallback"),
                    .switchDefaultOutputToLocalFallback(localUID: loc),
                ]
            }

        case .sampleRateChanged(let newRate):
            guard (state == .active || state == .calibrating || state == .tccDenied), newRate.isFinite, newRate > 0, newRate <= 768_000 else { return [] }
            state = .reconnecting
            pendingReconnectRecalibration = true
            lastCalibratedDelayMs = nil
            return [
                .log("Sample rate changed to \(Int(newRate)) Hz; warm-restarting pipeline"),
                .warmRestartPipeline(reason: "sampleRateChanged(\(Int(newRate)))"),
            ]

        case .calibrationRequested:
            guard state.canRequestAcousticCalibration else { return [] }
            state = .calibrating
            return [.runAcousticCalibration]

        case .calibrationFinished(let offsetMs):
            guard state == .calibrating, offsetMs.isFinite, abs(offsetMs) <= 3000 else { return [] }
            calibrationCount += 1
            lastCalibratedDelayMs = offsetMs
            if state == .calibrating || state == .active {
                state = .active
            }
            return [
                .applyCalibratedDelayMs(offsetMs),
                .log(String(format: "Calibration #%d applied: localDelay=%.2f ms", calibrationCount, offsetMs)),
            ]

        case .calibrationFailed(let reason):
            guard state == .calibrating else { return [] }
            if state == .calibrating {
                state = .active
            }
            return [.log("Calibration failed/cancelled: \(reason)")]

        case .systemWillSleep:
            guard state != .idle else { return [] }
            wasFallbackBeforeSleep = (state == .fallbackLocalOnly)
            pendingReconnectRecalibration = false
            reconnectingFromLocalMissing = false
            state = .sleeping
            return [
                .log("System entering sleep; pausing dual-output pipeline cleanly"),
                .stopDualPipeline(fadeOut: true),
            ]

        case .systemDidWake(let homepodPresent):
            guard state == .sleeping else { return [] }
            if homepodPresent, let hp = homepodUID, let loc = localUID {
                let restore = wasFallbackBeforeSleep
                wasFallbackBeforeSleep = false
                pendingReconnectRecalibration = true
                state = .reconnecting
                var actions: [SyncAction] = [
                    .log("System woke with HomePod present; restarting dual output and recalibrating"),
                ]
                if restore {
                    actions.append(.restoreDefaultOutput(uid: hp))
                }
                actions.append(.startDualPipeline(homepodUID: hp, localUID: loc))
                return actions
            } else {
                wasFallbackBeforeSleep = false
                state = .fallbackLocalOnly
                var actions: [SyncAction] = [.log("System woke without HomePod; falling back to Mac local output")]
                if let loc = localUID {
                    actions.append(.switchDefaultOutputToLocalFallback(localUID: loc))
                }
                return actions
            }

        case .pipelineFailed(let msg):
            guard state != .idle && state != .sleeping else { return [] }
            if reconnectingFromLocalMissing {
                reconnectingFromLocalMissing = false
                pendingReconnectRecalibration = false
                isLocalDeviceMissing = true
                state = .error("Local output reconnect failed: \(msg)")
                return [
                    .log("Transient local-output reconnect failure (\(msg)); preserving HomePod native path"),
                    .stopDualPipeline(fadeOut: false),
                ]
            }
            let wasReconnecting = (state == .reconnecting) || pendingReconnectRecalibration
            pendingReconnectRecalibration = false
            if wasReconnecting {
                state = .fallbackLocalOnly
                var actions: [SyncAction] = [
                    .log("Transient reconnect failure (\(msg)); returning to Mac local fallback for retry"),
                    .stopDualPipeline(fadeOut: false),
                ]
                if let loc = localUID {
                    actions.append(.switchDefaultOutputToLocalFallback(localUID: loc))
                }
                return actions
            }
            state = .error(msg)
            return [
                .log("Pipeline error: \(msg)"),
                .stopDualPipeline(fadeOut: false),
            ]

        case .userStop:
            let wasFallback = (state == .fallbackLocalOnly) || (state == .sleeping && wasFallbackBeforeSleep)
            pendingReconnectRecalibration = false
            wasFallbackBeforeSleep = false
            isLocalDeviceMissing = false
            reconnectingFromLocalMissing = false
            state = .idle
            var actions: [SyncAction] = [
                .log("User requested safe stop"),
                .stopDualPipeline(fadeOut: true),
            ]
            if wasFallback, let initDef = initialDefaultOutputUID {
                actions.append(.restoreDefaultOutput(uid: initDef))
            }
            return actions
        }
    }

    private var isErrorState: Bool {
        if case .error = state { return true }
        return false
    }
}
