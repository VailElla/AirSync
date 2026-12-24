import AirSyncCore
import AppKit
import CoreAudio
import ServiceManagement
import SwiftUI
import Synchronization

struct LogEntry: Identifiable {
    let id = UUID()
    let text: String
}

private enum PrefKeys {
    static let autoStart = "airsync.autoStartAirPlay"
    static let showVirtual = "airsync.showVirtualOutputs"
    static let outputs = "airsync.outputs.v2"
    static let localOutput = "airsync.localOutput.v1"
    static let mode = "airsync.mode"
    static let localGain = "airsync.localGain"
    static let followSystemVolume = "airsync.followSystemVolume"
    static let volumeBalanceOffset = "airsync.volumeBalanceOffset"
    static let preferredHomePodName = "airsync.preferredHomePodName"
    static let preferredHomePod = "airsync.preferredHomePod.v1"
    static let language = "airsync.language"
}

@MainActor
final class AirSyncViewModel: ObservableObject {
    // Localization (auto-detects macOS system language by default; can be overridden live)
    @Published var appLanguage: AppLanguage = .system
    @Published var resolvedLanguage: ResolvedLanguage = ResolvedLanguage.detect()

    // Pipeline lifecycle
    @Published var isRunning = false
    @Published var isStarting = false
    @Published var isCalibrating = false
    @Published var isMacOnlyPassthrough = false
    @Published var engineState: SyncState = .idle
    @Published var statusText = ""
    @Published var mode: RoutingMode = .p1DecoupledRing

    // Devices and output switching
    @Published var homepodDevices: [HALDeviceInfo] = []
    @Published var localDevices: [HALDeviceInfo] = []
    @Published var bonjourHomePods: [BonjourAirPlayDevice] = []
    @Published var selectedHomePodUID: String = ""
    @Published private(set) var localOutput = LocalOutputSelection()
    @Published private(set) var autoStart = AirPlayAutoStart(enabled: true)
    @Published private(set) var outputs = SyncOutputs([LocalOutputSelection()])
    @Published private(set) var volumes: [String: VolumeSnapshot] = [:]
    @Published private(set) var failedOutputs: Set<String> = []
    var availableUIDs: Set<String> { Set(localDevices.map(\.uid)) }
    @Published var showVirtual = UserDefaults.standard.bool(forKey: PrefKeys.showVirtual) {
        didSet { defaults.set(showVirtual, forKey: PrefKeys.showVirtual) }
    }
    @Published private var bridgeDelays: [String: OutputDelay] = [:]

    func delay(for uid: String) -> OutputDelay? {
        guard !isMacOnlyPassthrough, outputs.contains(uid), availableUIDs.contains(uid) else { return nil }
        if uid != selectedLocalUID { return bridgeDelays[uid] }
        if isRunning && telemetry?.localUID != uid { return nil }
        let rate = telemetry?.sampleRate ?? activeAirPlayOutput?.nominalSampleRate ?? 48000
        return OutputDelay(baseMs: baseDelayMs, trimMs: manualTrimMs, mode: mode, sampleRate: rate)
    }

    private func outputEngine(for uid: String) -> DualOutputEngine? {
        uid == selectedLocalUID ? engine : bridges[uid]
    }

    func canAdjustDelay(for uid: String) -> Bool {
        guard !controlsBusy, !systemSleeping, !isCalibrating, !isMacOnlyPassthrough,
              isAirPlayRouteReady, confirmedRouteRevision == routeRevision.load(ordering: .acquiring),
              delay(for: uid)?.trimRange != nil else { return false }
        if !isRunning { return uid == selectedLocalUID && calibrationContext() != nil }
        guard let output = outputEngine(for: uid), output.currentState.canRequestAcousticCalibration else { return false }
        return followsCurrentAirPlay || calibrationContext(for: uid) != nil
    }

    var outputRows: [LocalOutputSelection] {
        let connected = localDevices.filter {
            outputs.isVisible(uid: $0.uid, transport: $0.transportRaw, showVirtual: showVirtual)
        }.map { device in
            let repeated = localDevices.filter { $0.name == device.name }.count > 1
            return LocalOutputSelection(uid: device.uid, name: repeated ? "\(device.name) · \(device.objectID)" : device.name)
        }
        return connected + outputs.members.filter { !availableUIDs.contains($0.uid) }
    }
    var selectedLocalUID: String { localOutput.uid }
    var localDevice: HALDeviceInfo? { localDevices.first { $0.uid == selectedLocalUID } }
    var usingMacSpeakers: Bool { selectedLocalUID == LocalOutputSelection.speakers }
    var localName: String { usingMacSpeakers ? tr(.volumeMacLabel) : localDevice?.name ?? localOutput.name }
    var multipleOutputs: Bool { outputs.members.count > 1 }
    var additionalUIDs: Set<String> {
        outputs.additional(available: availableUIDs, primary: selectedLocalUID, mode: mode, listening: activeListeningMode)
    }
    var canChangeLocalOutput: Bool {
        !controlsBusy && !isCalibrating && !systemSleeping && !awaitingReceiverValidation
            && (!isRunning || engineState.canRequestAcousticCalibration || engineState == .waitingForLocalOutput)
    }
    @Published var selectedTargetHomePodName: String = ""
    @Published var selectedTargetHomePodID: String = ""
    @Published var defaultOutputUID: String = ""
    @Published var defaultOutputName: String = ""
    @Published var isAirPlayRouteReady: Bool = false
    @Published var isSwitchingOutput: Bool = false
    @Published var isChangingListeningMode = false
    @Published var isResettingAlignment = false
    @Published var pendingAutoTakeoverMode: OutputListeningMode?
    @Published var routeStatusMessage: String?

    // Delay & Calibration
    @Published var baseDelayMs: Double = 340.0
    @Published var manualTrimMs: Double = 0.0
    @Published var localGain: Double = 1.0
    @Published var launchAtLogin: Bool = false
    @Published var hasSavedCalibration: Bool = false

    // System Volume Control (Synced + Independent HomePod & Mac)
    @Published var syncVolumes: Bool = true
    @Published var masterVolume: Double = 0.5
    @Published var homepodVolume: Double = 0.5
    @Published var homepodMuted: Bool = false
    @Published var homepodVolumeAvailable: Bool = false
    @Published var macVolume: Double = 0.5
    @Published var macMuted: Bool = false
    @Published var macVolumeAvailable: Bool = false
    @Published var volumeBalanceOffset: Double = 0.0

    // Telemetry & Logs
    @Published var telemetry: DualOutputTelemetry?
    @Published var alignmentSummary: String = ""
    @Published var calibrationStatus: String?
    @Published var logs: [LogEntry] = []
    private enum MenuError {
        case message(String)
        case calibration(AcousticCalibrationError)
    }
    @Published private var menuError: MenuError?
    var lastError: String? {
        get {
            switch menuError {
            case .message(let text): return text
            case .calibration(let error): return error.message(in: resolvedLanguage)
            case nil: return nil
            }
        }
        set { menuError = newValue.map(MenuError.message) }
    }
    var needsMicPermission: Bool {
        if case .calibration(.microphonePermissionDenied) = menuError { return true }
        return false
    }

    private let defaults = UserDefaults.standard
    private let calibrationProfiles = CalibrationProfileStore()
    private let engine = DualOutputEngine(role: .menuOutput)
    private var bridges: [String: DualOutputEngine] = [:]
    private var stoppingBridges: Set<String> = []
    private let bridgeStops = DispatchGroup()
    private var cleanupFailed = false
    private var restartRevision: UInt64?
    private let bonjourBrowser = AirPlayBonjourBrowser()
    private let systemVolumeController = SystemVolumeController()
    nonisolated(unsafe) private var idleHALMonitor: HALMonitor?

    private let diagnosticLog = DiagnosticLog()
    private let shortTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
    nonisolated(unsafe) private var pollTimer: Timer?
    nonisolated(unsafe) private var sleepObserver: NSObjectProtocol?
    nonisolated(unsafe) private var wakeObserver: NSObjectProtocol?
    nonisolated(unsafe) private var localeObserver: NSObjectProtocol?
    nonisolated(unsafe) private var halRefreshWorkItem: DispatchWorkItem?
    nonisolated(unsafe) private var routeTask: Task<Void, Never>?
    nonisolated(unsafe) private var routeCancellation: RouteSwitchCancellation?
    nonisolated(unsafe) private var wakeTask: Task<Void, Never>?
    private let deviceReads = DispatchQueue(label: "com.airsync.menu.device-reads", qos: .userInitiated)
    private var snapshotSequence: UInt64 = 0
    private var appliedSnapshotSequence: UInt64 = 0
    private var operationGeneration: UInt64 = 0
    private var halRefreshGeneration: UInt64 = 0
    private var calibrationGeneration: UInt64 = 0
    private var delayEdits = OutputDelayEdits()
    private var selectedTargetHomePod: BonjourAirPlayDevice?
    private var confirmedTargetID: String?
    private let routeRevision = Atomic<UInt64>(0)
    private var confirmedRouteRevision: UInt64?
    private var confirmedOutputID: AudioDeviceID?
    private var requiresFreshAutoCheck = false
    private var lastIdleCheck: (id: String, revision: UInt64, output: AudioDeviceID, at: TimeInterval)?
    private var pendingCheckCount = 0
    private var activeCalibrationContext: CalibrationProfileContext?
    private var sessionReceiverID: String?
    private var recoveryReceiverID: String?
    private var requestedListeningMode: OutputListeningMode = .homePodOnly
    private var wantsDualOutput: Bool { requestedListeningMode != .homePodOnly }
    private var isStopping = false
    private var isQuitting = false
    private var systemSleeping = false
    private var awaitingReceiverValidation = false
    private var lastVolumeListenerError: OSStatus?

    var controlsBusy: Bool { isStarting || isStopping || isSwitchingOutput || isChangingListeningMode || isResettingAlignment || isQuitting }
    var canStop: Bool { wantsDualOutput || awaitingReceiverValidation || pendingAutoTakeoverMode != nil || isRunning || controlsBusy }

    private enum DraggingVolumeSlider {
        case master, homepod, mac
    }

    private var activeDraggingSlider: DraggingVolumeSlider?
    private var suppressVolumeSnapshotUntil: Date = .distantPast

    func tr(_ key: L10nKey) -> String {
        L10n.t(key, lang: resolvedLanguage)
    }

    func fmt(_ key: L10nKey, _ args: CVarArg...) -> String {
        let template = L10n.t(key, lang: resolvedLanguage)
        return String(format: template, locale: Locale.current, arguments: args)
    }

    var followsCurrentAirPlay: Bool { isAirPlayRouteReady && confirmedTargetID == nil }
    var canManuallyConfirmReceiver: Bool {
        !isRunning && !selectedTargetHomePodID.isEmpty && activeAirPlayOutput != nil
            && (followsCurrentAirPlay || recoveryReceiverID == selectedTargetHomePodID)
    }
    var outputDisplayName: String { followsCurrentAirPlay ? defaultOutputName : preferredHomePodDisplayName }

    var preferredHomePodDisplayName: String {
        if !selectedTargetHomePodName.isEmpty {
            return selectedTargetHomePodName
        }
        return "HomePod"
    }

    var isLocalDefaultOutput: Bool {
        !selectedLocalUID.isEmpty && defaultOutputUID == selectedLocalUID
    }

    var activeAirPlayOutput: HALDeviceInfo? { homepodDevices.first { $0.isDefaultOutput } }

    /// Active tri-mode selection when HomePod is mounted in HAL.
    var activeListeningMode: OutputListeningMode {
        if isRunning {
            return isMacOnlyPassthrough ? .macOnlyPassthrough : .dualSync
        }
        return .homePodOnly
    }

    func displayName(for listeningMode: OutputListeningMode) -> String {
        switch listeningMode {
        case .macOnlyPassthrough: return tr(usingMacSpeakers ? .modeMacOnly : .modeLocalOnly)
        case .dualSync: return tr(.modeDualSync)
        case .homePodOnly: return tr(.modeHomePodOnly)
        }
    }

    var isMasterMuted: Bool {
        (!homepodVolumeAvailable || homepodMuted) && (!macVolumeAvailable || macMuted)
            && volumes.values.allSatisfy { $0.localMuted }
            && (homepodVolumeAvailable || macVolumeAvailable || !volumes.isEmpty)
    }

    var hasVolumeImbalance: Bool {
        homepodVolumeAvailable && ((macVolumeAvailable && abs(homepodVolume - macVolume) >= 0.015)
            || volumes.values.contains { $0.localAvailable && abs(Double($0.localVolume) - homepodVolume) >= 0.015 })
    }

    var activeSystemOutputDescription: String {
        if isAirPlayRouteReady {
            if followsCurrentAirPlay { return defaultOutputName }
            let friendly = preferredHomePodDisplayName
            if friendly != "AirPlay" && friendly != "HomePod" {
                return "\(friendly) (HomePod / AirPlay)"
            }
            return "\(defaultOutputName) (HomePod)"
        }
        if !defaultOutputName.isEmpty {
            return defaultOutputName
        }
        return tr(.unknownOutput)
    }

    init() {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "development"
        appendLog("AirSync started (build \(build))")
        loadPreferences()
        statusText = formatState(.idle)
        alignmentSummary = tr(.defaultAlignmentSummary)

        engine.onLog = { [weak self] msg in
            Task { @MainActor in
                self?.appendLog(msg)
            }
        }
        installEngineCallbacks(generation: operationGeneration)

        systemVolumeController.onSnapshotChanged = { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isRunning, !self.controlsBusy else { return }
                self.applyVolumeSnapshot(self.systemVolumeController.currentSnapshot())
            }
        }

        bonjourBrowser.onDevicesChanged = { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.bonjourHomePods = self.bonjourBrowser.currentDevices.filter(\.isHomePod)
                if let current = self.bonjourHomePods.first(where: { $0.id == self.selectedTargetHomePodID }) {
                    self.rememberTarget(current)
                } else if self.selectedTargetHomePodID.isEmpty {
                    let candidates = self.selectedTargetHomePodName.isEmpty ? self.bonjourHomePods
                        : self.bonjourHomePods.filter { $0.name == self.selectedTargetHomePodName }
                    if candidates.count == 1 { self.rememberTarget(candidates[0]) }
                }
                if !self.bonjourHomePods.contains(where: { $0.id == self.selectedTargetHomePodID }),
                   self.confirmedTargetID != nil {
                    self.confirmedOutputID = nil
                    self.confirmedTargetID = nil
                    self.isAirPlayRouteReady = false
                    if let context = self.activeCalibrationContext { self.calibrationProfiles.invalidate(context) }
                    self.hasSavedCalibration = false
                    let resumeMode = self.requestedListeningMode
                    self.stop()
                    self.requestedListeningMode = resumeMode
                    self.awaitingReceiverValidation = self.wantsDualOutput
                }
                // An offline receiver remains selected. Discovery never substitutes another speaker.
                if self.wantsDualOutput, !self.isSwitchingOutput, !self.systemSleeping,
                   (self.awaitingReceiverValidation || self.engineState == .fallbackLocalOnly || self.engineState == .sleeping),
                   self.bonjourHomePods.contains(where: { $0.id == self.selectedTargetHomePodID }) {
                    self.beginGracefulAutoTakeover(targetMode: self.requestedListeningMode, requiring: self.sessionReceiverID)
                }
                self.scheduleHALRefresh()
            }
        }
        bonjourBrowser.start()

        let halMon = HALMonitor { [weak self] event in
            let defaultOutputChanged = event.selectors.contains(kAudioHardwarePropertyDefaultOutputDevice)
            if defaultOutputChanged { self?.routeRevision.wrappingAdd(1, ordering: .acquiringAndReleasing) }
            Task { @MainActor in
                guard let self, !self.isQuitting else { return }
                if event.source == "Monitor:RegistrationFailed" {
                    // Read current health: a failure notification from an older registration
                    // may be delivered after a successful explicit retry.
                    guard self.idleHALMonitor?.isOperational != true else { return }
                    self.confirmedOutputID = nil
                    self.confirmedTargetID = nil
                    self.isAirPlayRouteReady = false
                    if self.canStop { self.stop() }
                    self.reconfigureVolumeController()
                    self.lastError = "HAL route monitoring failed: \(event.detail)"
                    self.appendLog(self.lastError ?? "HAL route monitoring failed")
                    return
                }
                if defaultOutputChanged, self.confirmedRouteRevision != self.routeRevision.load(ordering: .acquiring) {
                    self.confirmedOutputID = nil
                    self.confirmedTargetID = nil
                    self.isAirPlayRouteReady = false
                    if self.isStarting || (self.restartRevision != nil && self.restartRevision != self.routeRevision.load(ordering: .acquiring)) {
                        self.stop()
                    }
                }
                self.scheduleHALRefresh()
            }
        }
        halMon.startWatchingSystem()
        self.idleHALMonitor = halMon

        refreshLaunchAtLoginStatus()
        refreshDevices(recomputeDelay: true)
        installObservers()
    }

    private func formatState(_ state: SyncState) -> String {
        switch state {
        case .idle: return tr(.stateIdle)
        case .starting: return tr(.stateStarting)
        case .awaitingTCC: return tr(.stateAwaitingTCC)
        case .active: return isMacOnlyPassthrough ? displayName(for: .macOnlyPassthrough) : tr(.stateActive)
        case .calibrating: return tr(.stateCalibrating)
        case .waitingForLocalOutput: return tr(.stateWaitingForLocalOutput)
        case .homepodDisconnected: return tr(.stateHomePodDisconnected)
        case .fallbackLocalOnly: return tr(.stateFallbackLocalOnly)
        case .reconnecting: return tr(.stateReconnecting)
        case .sleeping: return tr(.stateSleeping)
        case .tccDenied: return tr(.stateTCCDenied)
        case .error(let msg): return fmt(.stateErrorFormat, msg)
        }
    }

    private func installEngineCallbacks(generation: UInt64) {
        engine.onStateChanged = { [weak self] state in
            Task { @MainActor in
                guard let self, self.operationGeneration == generation, !self.isQuitting else { return }
                self.engineState = state
                if state.canRequestAcousticCalibration && self.isRunning {
                    self.reconcileBridges()
                    if self.pollTimer == nil { self.startPolling() }
                }
                self.statusText = self.formatState(state)
                if state != .calibrating && !state.canRequestAcousticCalibration { self.isCalibrating = false }
                if state == .waitingForLocalOutput || state == .fallbackLocalOnly || state == .sleeping {
                    self.stopBridges()
                }
                if state == .waitingForLocalOutput {
                    self.scheduleHALRefresh()
                    // The session still owns the requested mode while its local IOProc is stopped.
                    self.isStarting = false
                    self.isRunning = self.wantsDualOutput
                    self.pollTimer?.invalidate()
                    self.pollTimer = nil
                    self.telemetry = nil
                }
                if case .error(let message) = state {
                    self.stopBridges()
                    self.isStarting = false
                    self.isRunning = false
                    self.requestedListeningMode = .homePodOnly
                    self.isMacOnlyPassthrough = false
                    self.isChangingListeningMode = false
                    self.isResettingAlignment = false
                    self.pollTimer?.invalidate()
                    self.pollTimer = nil
                    self.telemetry = nil
                    self.lastError = message
                    self.reconfigureVolumeController()
                }
            }
        }
        engine.onBaseDelayChanged = { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.operationGeneration == generation, self.wantsDualOutput else { return }
                let applied = self.engine.telemetrySnapshot()
                self.baseDelayMs = applied.baseDelayMs
                self.manualTrimMs = applied.manualTrimMs
                self.alignmentSummary = self.fmt(.baseDelayUpdatedSummaryFormat, self.localName,
                                                applied.baseDelayMs, applied.baseDelayMs + applied.manualTrimMs)
            }
        }
        engine.onExternalVolumeChange = { [weak self] change in
            Task { @MainActor in
                guard let self, self.operationGeneration == generation else { return }
                if case .external = change, !self.syncVolumes { return }
                self.updateAdditionalVolumes(change)
            }
        }
        engine.onVolumeChanged = { [weak self] snapshot in
            Task { @MainActor in
                guard let self, self.operationGeneration == generation, self.isRunning else { return }
                self.applyVolumeSnapshot(snapshot)
            }
        }
        let profileStore = calibrationProfiles
        let sessionContext = activeCalibrationContext
        engine.onCalibrationInvalidated = { [weak self] reason in
            // Persistence must be invalidated before another session can read it. Only UI
            // delivery is asynchronous; a new UI generation must not suppress this safety work.
            if let sessionContext { profileStore.invalidate(sessionContext) }
            Task { @MainActor in
                guard let self, self.operationGeneration == generation else { return }
                self.activeCalibrationContext = nil
                self.hasSavedCalibration = false
                self.delayEdits.cancel(for: self.selectedLocalUID)
                self.manualTrimMs = 0
                self.engine.setManualTrimMs(0)
                self.calibrationGeneration &+= 1
                self.isCalibrating = false
                self.calibrationStatus = nil
                self.appendLog("Calibration invalidated: \(reason)")
                let invalidation = self.calibrationGeneration
                guard await self.refreshDevicesNow(recomputeDelay: false),
                      self.calibrationGeneration == invalidation else { return }
                self.activeCalibrationContext = self.calibrationContext()
            }
        }
        engine.onRouteRevalidationRequired = { [weak self] reason in
            Task { @MainActor in
                guard let self, self.operationGeneration == generation, self.wantsDualOutput,
                      !self.isQuitting else { return }
                self.confirmedOutputID = nil
                self.confirmedTargetID = nil
                self.isAirPlayRouteReady = false
                switch reason {
                case .defaultOutputChanged:
                    // An external output choice belongs to the user; do not switch it back.
                    self.stop()
                case .receiverReappeared, .systemWoke:
                    guard !self.isSwitchingOutput else { return }
                    self.beginGracefulAutoTakeover(targetMode: self.requestedListeningMode, requiring: self.sessionReceiverID)
                }
            }
        }
    }

    private func rememberTarget(_ target: BonjourAirPlayDevice) {
        selectedTargetHomePod = target
        selectedTargetHomePodID = target.id
        selectedTargetHomePodName = target.name
        defaults.set(target.name, forKey: PrefKeys.preferredHomePodName)
        if let data = try? JSONEncoder().encode(target) { defaults.set(data, forKey: PrefKeys.preferredHomePod) }
    }

    @discardableResult
    private func advanceOperation() -> UInt64 {
        operationGeneration &+= 1
        requestedListeningMode = .homePodOnly
        pendingAutoTakeoverMode = nil
        pendingCheckCount = 0
        restartRevision = nil
        recoveryReceiverID = nil
        lastIdleCheck = nil
        isChangingListeningMode = false
        isResettingAlignment = false
        awaitingReceiverValidation = false
        calibrationGeneration &+= 1
        delayEdits.cancelAll()
        routeCancellation?.cancel()
        routeTask?.cancel()
        routeTask = nil
        wakeTask?.cancel()
        wakeTask = nil
        engine.cancelAcousticCalibration()
        isCalibrating = false
        calibrationStatus = nil
        isSwitchingOutput = false
        return operationGeneration
    }

    deinit {
        routeCancellation?.cancel()
        routeTask?.cancel()
        wakeTask?.cancel()
        pollTimer?.invalidate()
        halRefreshWorkItem?.cancel()
        bonjourBrowser.stop()
        systemVolumeController.stop()
        idleHALMonitor?.stop()
        let wsNC = NSWorkspace.shared.notificationCenter
        if let s = sleepObserver { wsNC.removeObserver(s) }
        if let w = wakeObserver { wsNC.removeObserver(w) }
        if let l = localeObserver { NotificationCenter.default.removeObserver(l) }
    }

    private func loadPreferences() {
        if let rawLang = defaults.string(forKey: PrefKeys.language),
           let parsedLang = AppLanguage(rawValue: rawLang) {
            appLanguage = parsedLang
        } else {
            appLanguage = .system
        }
        L10n.language = appLanguage
        resolvedLanguage = L10n.resolved

        if let rawMode = defaults.string(forKey: PrefKeys.mode),
           let parsed = RoutingMode(rawValue: rawMode) {
            mode = parsed
        }
        // Legacy global trim/offsets cannot be attributed to a physical receiver and are not reused.
        if defaults.object(forKey: PrefKeys.localGain) != nil {
            localGain = max(0.0, min(1.5, defaults.double(forKey: PrefKeys.localGain)))
        }
        if let data = defaults.data(forKey: PrefKeys.outputs),
           let saved = try? JSONDecoder().decode([LocalOutputSelection].self, from: data) {
            outputs = SyncOutputs(saved)
        } else if let data = defaults.data(forKey: PrefKeys.localOutput),
           let output = try? JSONDecoder().decode(LocalOutputSelection.self, from: data), !output.uid.isEmpty {
            outputs = SyncOutputs(migrating: output)
        }
        if multipleOutputs && mode == .p2MutedFanOut { mode = .p1DecoupledRing }
        localOutput = outputs.members.first ?? LocalOutputSelection(uid: "", name: "")
        loadLocalVolumePreferences()
        if defaults.object(forKey: PrefKeys.autoStart) != nil {
            autoStart.setEnabled(defaults.bool(forKey: PrefKeys.autoStart))
        }
        if let savedName = defaults.string(forKey: PrefKeys.preferredHomePodName), !savedName.isEmpty {
            selectedTargetHomePodName = savedName
        }
        if let data = defaults.data(forKey: PrefKeys.preferredHomePod),
           let target = try? JSONDecoder().decode(BonjourAirPlayDevice.self, from: data), target.isHomePod {
            rememberTarget(target)
        }
    }

    func setLanguage(_ selection: AppLanguage) {
        appLanguage = selection
        defaults.set(selection.rawValue, forKey: PrefKeys.language)
        L10n.language = selection
        resolvedLanguage = L10n.resolved
        statusText = formatState(engineState)
        if !isRunning && !isStarting {
            recomputeAutoDelay()
        }
    }

    private func calibrationContext(for outputUID: String? = nil) -> CalibrationProfileContext? {
        let uid = outputUID ?? selectedLocalUID
        guard isAirPlayRouteReady, let target = selectedTargetHomePod, target.id == confirmedTargetID,
              bonjourBrowser.currentDevices.contains(where: { $0.id == target.id && $0.isHomePod }),
              let hp = homepodDevices.first(where: { $0.uid == selectedHomePodUID && $0.isAlive }),
              let local = localDevices.first(where: { $0.uid == uid && $0.isAlive }) else { return nil }
        return CalibrationProfileContext(receiverIdentity: target.id,
            mode: uid == selectedLocalUID ? mode : .p1DecoupledRing, homepod: hp, local: local)
    }

    private func savedCalibratedOffset() -> Double? {
        calibrationContext().flatMap { calibrationProfiles.offset(for: $0) }
    }

    func appendLog(_ msg: String) {
        logs.append(LogEntry(text: diagnosticLog.append(msg)))
        if logs.count > 120 {
            logs.removeFirst(logs.count - 120)
        }
    }

    func refreshLaunchAtLoginStatus() {
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLoginStatus()
            appendLog(tr(enabled ? .loginItemEnabledLog : .loginItemDisabledLog))
        } catch {
            refreshLaunchAtLoginStatus()
            lastError = fmt(.loginItemFailedFormat, error.localizedDescription)
            appendLog("SMAppService error: \(error)")
        }
    }

    private func scheduleHALRefresh() {
        halRefreshGeneration &+= 1
        let generation = halRefreshGeneration
        halRefreshWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.halRefreshGeneration == generation, !self.isQuitting else { return }
                self.refreshDevices(recomputeDelay: nil)
            }
        }
        halRefreshWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: item)
    }

    func setAutoStart(_ enabled: Bool) {
        autoStart.setEnabled(enabled)
        defaults.set(enabled, forKey: PrefKeys.autoStart)
        if enabled { refreshReceiver() }
    }

    private func suppressAutoStart() {
        autoStart.suppress(revision: routeRevision.load(ordering: .acquiring))
    }

    func refreshReceiver() {
        lastIdleCheck = nil
        failedOutputs.removeAll()
        refreshDevices()
    }

    func refreshDevices(recomputeDelay: Bool? = nil) {
        Task { await refreshDevicesNow(recomputeDelay: recomputeDelay) }
    }

    @discardableResult
    private func refreshDevicesNow(recomputeDelay: Bool?) async -> Bool {
        guard !isQuitting, !systemSleeping else { return false }
        let generation = operationGeneration
        let revision = routeRevision.load(ordering: .acquiring)
        snapshotSequence &+= 1
        let sequence = snapshotSequence
        let snap = await withCheckedContinuation { continuation in
            deviceReads.async { continuation.resume(returning: HALProber.snapshot(outputsOnly: true)) }
        }
        guard !Task.isCancelled, !isQuitting, !systemSleeping, generation == operationGeneration,
              revision == routeRevision.load(ordering: .acquiring) else { return false }
        if sequence > appliedSnapshotSequence {
            appliedSnapshotSequence = sequence
            applyDevices(snap)
        }
        guard generation == operationGeneration else { return false }
        if recomputeDelay ?? (!isRunning && !isStarting) { recomputeAutoDelay() }
        checkCurrentReceiver(userConfirmed: false)
        return true
    }

    private func applyDevices(_ snap: HALSnapshot) {
        homepodDevices = snap.devices.filter { $0.transportRaw == kAudioDeviceTransportTypeAirPlay && $0.isAlive && $0.outputChannels > 0 }
        var seen = Set<String>()
        localDevices = snap.devices.filter {
            $0.transportRaw != kAudioDeviceTransportTypeAirPlay && $0.isAlive && $0.outputChannels > 0
                && $0.isHidden != true && !$0.uid.isEmpty && !$0.uid.hasPrefix("com.airsync.")
                && seen.insert($0.uid).inserted
        }

        let output = snap.devices.first { $0.objectID == snap.defaultOutputDeviceID }
        defaultOutputUID = output?.uid ?? ""
        defaultOutputName = output?.name ?? ""
        updateRouteReadiness()
        if !controlsBusy && !isCalibrating && !awaitingReceiverValidation {
            failedOutputs.formIntersection(availableUIDs)
            if updatePrimary(), isRunning {
                restartPlayback(requestedListeningMode)
                return
            }
            reconcileBridges()
        }
        reconfigureVolumeController()
    }

    private func updateRouteReadiness() {
        guard let output = activeAirPlayOutput else { isAirPlayRouteReady = false; return }
        isAirPlayRouteReady = confirmedOutputID == output.objectID && output.uid == selectedHomePodUID
            && (confirmedTargetID == nil || confirmedTargetID == selectedTargetHomePodID)
            && confirmedRouteRevision == routeRevision.load(ordering: .acquiring)
    }

    private func reconfigureVolumeController() {
        let hpID = isAirPlayRouteReady
            ? homepodDevices.first(where: { $0.uid == selectedHomePodUID })?.objectID : nil
        let locID = localDevices.first(where: { $0.uid == selectedLocalUID })?.objectID
        let configured = systemVolumeController.configure(
            primaryDeviceID: hpID,
            localDeviceID: locID,
            syncEnabled: syncVolumes,
            balanceOffset: Float32(volumeBalanceOffset),
            isEngineActive: isRunning || isStarting || isStopping || isSwitchingOutput
        )
        if !configured, let status = systemVolumeController.lastListenerError {
            if lastVolumeListenerError != status {
                lastVolumeListenerError = status
                lastError = "HAL volume monitoring failed: \(HALProber.statusString(status))"
                appendLog(lastError ?? "HAL volume monitoring failed")
            }
        } else {
            lastVolumeListenerError = nil
        }
        if isRunning, let engSnap = engine.currentVolumeSnapshot() {
            applyVolumeSnapshot(engSnap)
        }
    }

    func setSliderDragging(_ slider: String, isEditing: Bool) {
        if isEditing {
            switch slider {
            case "master": activeDraggingSlider = .master
            case "homepod": activeDraggingSlider = .homepod
            case "mac": activeDraggingSlider = .mac
            default: activeDraggingSlider = nil
            }
        } else {
            activeDraggingSlider = nil
            suppressVolumeSnapshotUntil = Date().addingTimeInterval(0.12)
        }
    }

    private func applyVolumeSnapshot(_ snap: VolumeSnapshot) {
        if activeDraggingSlider != nil || Date() < suppressVolumeSnapshotUntil {
            return
        }
        homepodVolumeAvailable = snap.primaryAvailable
        if snap.primaryAvailable {
            homepodVolume = Double(snap.primaryVolume)
            homepodMuted = snap.primaryMuted
        } else {
            homepodMuted = false
        }
        macVolumeAvailable = snap.localAvailable
        if snap.localAvailable {
            macVolume = Double(snap.localVolume)
            macMuted = snap.localMuted
        } else {
            macMuted = false
        }
        masterVolume = Double(snap.masterVolume)
        volumeBalanceOffset = Double(snap.balanceOffset)
        defaults.set(volumeBalanceOffset, forKey: localOutput.preferenceKey(PrefKeys.volumeBalanceOffset))
    }

    // MARK: - Speaker Output Switching (Listening modes and receiver confirmation)

    func selectPreferredHomePod(_ target: BonjourAirPlayDevice) {
        guard !isRunning, !isStarting, !isStopping else { return }
        advanceOperation()
        confirmedOutputID = nil
        confirmedTargetID = nil
        selectedHomePodUID = ""
        isAirPlayRouteReady = false
        rememberTarget(target)
        hasSavedCalibration = false
        routeStatusMessage = nil
        refreshDevices(recomputeDelay: true)
    }

    func selectTriMode(_ target: OutputListeningMode) {
        guard !controlsBusy, !systemSleeping, !isCalibrating else { return }
        guard target == .homePodOnly || localDevice != nil else {
            lastError = tr(.selectOutputs)
            return
        }
        guard isAirPlayRouteReady, confirmedRouteRevision == routeRevision.load(ordering: .acquiring) else {
            beginGracefulAutoTakeover(targetMode: target)
            return
        }
        if requiresFreshAutoCheck, !isRunning, target != .homePodOnly {
            // A generic HAL UID can outlive the peer that was detected while idle.
            // Recheck the actual peer before enabling volume writes and the bridge.
            beginGracefulAutoTakeover(targetMode: target)
            return
        }
        guard target != activeListeningMode else { return }
        lastError = nil
        if target == .homePodOnly {
            suppressAutoStart()
            stop()
        } else if isRunning && multipleOutputs {
            restartPlayback(target)
        } else if isRunning {
            let generation = operationGeneration
            isChangingListeningMode = true
            engine.setZeroDelayLocalPassthrough(target == .macOnlyPassthrough) { [weak self] result in
                Task { @MainActor in
                    guard let self, self.operationGeneration == generation, self.isRunning else { return }
                    self.isChangingListeningMode = false
                    switch result {
                    case .success(let applied):
                        self.requestedListeningMode = target
                        self.isMacOnlyPassthrough = applied.zeroDelayLocalPassthrough == true
                        self.telemetry = applied
                        self.statusText = self.formatState(self.engineState)
                    case .failure(let error):
                        self.lastError = error.description
                    }
                }
            }
        } else {
            let generation = advanceOperation()
            requestedListeningMode = target
            startPipelineWithCurrentDevices(generation: generation)
        }
    }

    private func routeTarget() -> AirPlayRouteTarget? {
        guard let live = bonjourBrowser.currentDevices.first(where: { $0.id == selectedTargetHomePodID }) else { return nil }
        return AirPlayRouteTarget(device: live, discoveredDevices: bonjourHomePods,
                                  liveDevices: { [browser = bonjourBrowser] in browser.currentDevices })
    }

    func beginGracefulAutoTakeover(targetMode: OutputListeningMode, requiring receiverID: String? = nil) {
        guard !isQuitting, !isSwitchingOutput, pendingAutoTakeoverMode == nil, !systemSleeping else { return }
        guard let monitor = idleHALMonitor, monitor.isOperational || monitor.startWatchingSystem() else {
            lastError = tr(.noHomePodOrLocalError)
            return
        }
        let mustStop = isRunning || isStarting || isStopping
        let generation = advanceOperation()
        lastError = nil
        confirmedOutputID = nil
        confirmedTargetID = nil
        confirmedRouteRevision = nil
        isAirPlayRouteReady = false
        pendingAutoTakeoverMode = targetMode
        recoveryReceiverID = receiverID
        routeStatusMessage = nil
        if mustStop {
            pollTimer?.invalidate()
            pollTimer = nil
            telemetry = nil
            isRunning = false
            isStarting = false
            isMacOnlyPassthrough = false
            isStopping = true
            stopEngines { [weak self] in
                Task { @MainActor in
                    guard let self, self.operationGeneration == generation else { return }
                    self.isStopping = false
                    guard self.enginesStoppedCleanly else {
                        self.pendingAutoTakeoverMode = nil
                        self.lastError = DualOutputError.cleanupFailed.description
                        return
                    }
                    self.refreshDevices(recomputeDelay: false)
                }
            }
        } else {
            refreshDevices(recomputeDelay: false)
        }
    }

    func cancelAutoTakeover() {
        guard pendingAutoTakeoverMode != nil else { return }
        suppressAutoStart()
        if isStopping { stop(); return }
        advanceOperation()
        routeStatusMessage = nil
        reconfigureVolumeController()
    }

    func checkCurrentReceiver(userConfirmed: Bool) {
        let intent = pendingAutoTakeoverMode
        let target = routeTarget()
        let targetID = target?.device.id ?? ""
        let requiredID = recoveryReceiverID
        if let requiredID, targetID != requiredID { return }
        let revision = routeRevision.load(ordering: .acquiring)
        if let restartRevision, restartRevision != revision { stop(); return }
        let automatic = intent == nil && !userConfirmed && autoStart.shouldInspect(
            revision: revision, localAvailable: localDevice != nil)
        let recheckIdentity = followsCurrentAirPlay && target != nil && (userConfirmed || lastIdleCheck?.id != targetID)
        guard routeTask == nil, !controlsBusy, !isRunning, !systemSleeping, !isAirPlayRouteReady || recheckIdentity || automatic,
              intent != nil || (!wantsDualOutput && !awaitingReceiverValidation && (engineState == .idle || automatic)),
              idleHALMonitor?.isOperational == true, let observed = activeAirPlayOutput else { return }
        if let intent, intent != .homePodOnly, !localDevices.contains(where: { $0.uid == selectedLocalUID }) { return }
        if intent == nil {
            let now = ProcessInfo.processInfo.systemUptime
            if !automatic, !userConfirmed, let lastIdleCheck, lastIdleCheck.id == targetID, lastIdleCheck.revision == revision,
               lastIdleCheck.output == observed.objectID, now - lastIdleCheck.at < 3 { return }
            lastIdleCheck = (targetID, revision, observed.objectID, now)
        } else if !userConfirmed {
            pendingCheckCount += 1
        }
        let generation = operationGeneration
        let cancellation = RouteSwitchCancellation()
        routeCancellation = cancellation
        // A passive check must not disable the user's Start button.
        isSwitchingOutput = intent != nil
        if intent != nil || userConfirmed { lastError = nil }
        routeTask = Task { [weak self] in
            let result = await AirPlayRouteSwitcher.inspectCurrentAirPlay(target: target, cancellation: cancellation,
                userConfirmed: userConfirmed, followSystem: !userConfirmed && requiredID == nil)
            guard let self, !Task.isCancelled, !cancellation.isCancelled, self.operationGeneration == generation,
                  self.pendingAutoTakeoverMode == intent else { return }
            let refreshed = await self.refreshDevicesNow(recomputeDelay: false)
            guard !Task.isCancelled, !cancellation.isCancelled, self.operationGeneration == generation,
                  self.pendingAutoTakeoverMode == intent else { return }
            self.isSwitchingOutput = false
            self.routeTask = nil
            if let intent, intent != .homePodOnly, !self.localDevices.contains(where: { $0.uid == self.selectedLocalUID }) {
                return // Keep the request pending until the selected local output reappears.
            }
            let physicalID: String?
            switch result {
            case .currentSystemAirPlay: physicalID = nil
            default: physicalID = target?.device.id
            }
            let identityIsCurrent = physicalID == nil || (physicalID == self.selectedTargetHomePodID && target?.validationError == nil)
            guard refreshed, result.activeDeviceUID == observed.uid, identityIsCurrent, self.activeAirPlayOutput?.objectID == observed.objectID,
                  self.activeAirPlayOutput?.uid == observed.uid,
                  self.routeRevision.load(ordering: .acquiring) == revision else {
                if userConfirmed { self.lastError = self.fmt(.routeAutoSwitchFailedFormat, self.preferredHomePodDisplayName) }
                if intent != nil {
                    if !userConfirmed && self.pendingCheckCount < 2 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                            guard let self, self.operationGeneration == generation, self.pendingAutoTakeoverMode == intent else { return }
                            self.checkCurrentReceiver(userConfirmed: false)
                        }
                    }
                }
                if self.routeRevision.load(ordering: .acquiring) != revision { self.scheduleHALRefresh() }
                return
            }
            if case .manuallyConfirmed = result { self.requiresFreshAutoCheck = false }
            else { self.requiresFreshAutoCheck = true }
            self.confirmedOutputID = observed.objectID
            self.appendLog(physicalID == nil
                ? "Detected current system AirPlay output; using HAL alignment without a receiver profile"
                : "Confirmed selected receiver \(self.preferredHomePodDisplayName)")
            let startAutomatically = automatic && self.autoStart.claim(inspectedRevision: revision,
                currentRevision: self.routeRevision.load(ordering: .acquiring), localAvailable: self.localDevice != nil)
            if startAutomatically { self.appendLog("Auto-starting dual output on the current AirPlay route") }
            let requested = intent ?? (startAutomatically ? .dualSync : .homePodOnly)
            let session = startAutomatically ? self.advanceOperation() : generation
            self.acceptHomePodRoute(uid: observed.uid, physicalID: physicalID, mode: requested,
                                   generation: session, revision: revision)
            // A headset can appear, or auto-start can be enabled, during a passive read.
            if !startAutomatically, intent == nil, self.autoStart.shouldInspect(
                revision: revision, localAvailable: self.localDevice != nil) { self.scheduleHALRefresh() }
        }
    }

    private func acceptHomePodRoute(uid: String, physicalID: String?, mode: OutputListeningMode,
                                    generation: UInt64, revision: UInt64) {
        pendingAutoTakeoverMode = nil
        restartRevision = nil
        selectedHomePodUID = uid
        confirmedTargetID = physicalID
        confirmedRouteRevision = revision
        requestedListeningMode = mode
        recoveryReceiverID = nil
        updateRouteReadiness()
        recomputeAutoDelay()
        guard isAirPlayRouteReady, physicalID == nil || routeTarget()?.device.id == physicalID else {
            confirmedOutputID = nil
            confirmedTargetID = nil
            isAirPlayRouteReady = false
            requestedListeningMode = .homePodOnly
            lastError = fmt(.routeAutoSwitchFailedFormat, preferredHomePodDisplayName)
            reconfigureVolumeController()
            return
        }
        if wantsDualOutput {
            startPipelineWithCurrentDevices(generation: generation)
        } else {
            reconfigureVolumeController()
            engineState = .idle
            statusText = formatState(.idle)
        }
    }

    func switchSpeakerToLocal() {
        guard !controlsBusy, isAirPlayRouteReady else { return }
        suppressAutoStart()
        let localUID = selectedLocalUID
        guard localDevice != nil else {
            lastError = tr(.noLocalSpeakerError)
            return
        }
        let generation = advanceOperation()
        requestedListeningMode = .homePodOnly
        isSwitchingOutput = true
        isStopping = true
        isRunning = false
        isStarting = false
        lastError = nil
        confirmedOutputID = nil
        confirmedTargetID = nil
        pollTimer?.invalidate()
        pollTimer = nil
        telemetry = nil
        statusText = tr(.statusSwitchingToMac)
        reconfigureVolumeController()
        let cancellation = RouteSwitchCancellation()
        routeCancellation = cancellation
        routeTask = Task { [weak self] in
            guard let self else { return }
            await withCheckedContinuation { continuation in
                self.stopEngines { continuation.resume() }
            }
            guard !Task.isCancelled, !cancellation.isCancelled,
                  self.operationGeneration == generation else { return }
            guard self.enginesStoppedCleanly else {
                self.isStopping = false
                self.isSwitchingOutput = false
                self.routeTask = nil
                self.lastError = DualOutputError.cleanupFailed.description
                self.refreshDevices(recomputeDelay: true)
                return
            }
            let result = await AirPlayRouteSwitcher.switchToLocalOutputAsync(uid: localUID, cancellation: cancellation)
            guard !Task.isCancelled, !cancellation.isCancelled,
                  self.operationGeneration == generation else { return }
            self.isStopping = false
            self.isSwitchingOutput = false
            self.routeTask = nil
            self.engineState = .idle
            self.statusText = self.formatState(.idle)
            _ = await self.refreshDevicesNow(recomputeDelay: true)
            guard self.operationGeneration == generation else { return }
            switch result {
            case .success:
                self.routeStatusMessage = self.fmt(.routeSwitchedToMacFormat, self.defaultOutputName)
                self.appendLog(self.fmt(.switchedToLocalLogFormat, localUID))
            case .failure(let error):
                self.lastError = "\(error)"
            }
        }
    }

    // MARK: - System Volume Controls (Synced & Independent)

    private func updateAdditionalVolumes(_ change: GroupVolumeChange) {
        guard isRunning, !isMacOnlyPassthrough, isAirPlayRouteReady,
              confirmedRouteRevision == routeRevision.load(ordering: .acquiring) else { return }
        for uid in additionalUIDs where volumes[uid] != nil {
            bridges[uid]?.applyGroupChange(change)
        }
    }

    func setSyncVolumes(_ enabled: Bool) {
        guard !controlsBusy else { return }
        syncVolumes = enabled
        defaults.set(enabled, forKey: localOutput.preferenceKey(PrefKeys.followSystemVolume))
        if isRunning {
            engine.setFollowSystemVolume(enabled)
            if enabled, homepodVolumeAvailable { updateAdditionalVolumes(.rebase(primary: Float(homepodVolume))) }
        }
        systemVolumeController.setSyncEnabled(enabled)
        appendLog(tr(enabled ? .volumeModeSyncedLog : .volumeModeIndependentLog))
    }

    func setMasterVolume(_ value: Double) {
        guard !controlsBusy, !isMacOnlyPassthrough, value.isFinite else { return }
        let clamped = max(0.0, min(1.0, value))
        masterVolume = clamped
        if homepodVolumeAvailable && macVolumeAvailable {
            let (p, l) = VolumeSyncMath.splitMasterVolume(Float32(clamped), balanceOffset: Float32(volumeBalanceOffset))
            homepodVolume = Double(p)
            macVolume = Double(l)
            if clamped > 0.001 {
                homepodMuted = false
                macMuted = false
            }
        } else if homepodVolumeAvailable {
            homepodVolume = clamped
            if clamped > 0.001 { homepodMuted = false }
        } else if macVolumeAvailable {
            macVolume = clamped
            if clamped > 0.001 { macMuted = false }
        }

        if isRunning {
            engine.setSyncedMasterVolume(Float(clamped))
            if homepodVolumeAvailable {
                updateAdditionalVolumes(.master(level: Float(clamped), primary: Float(homepodVolume)))
            }
        } else {
            systemVolumeController.setMasterVolume(Float32(clamped))
        }
    }

    func toggleMasterMute() {
        guard !controlsBusy, !isMacOnlyPassthrough else { return }
        let nextMuted = !isMasterMuted
        if homepodVolumeAvailable { homepodMuted = nextMuted }
        if macVolumeAvailable { macMuted = nextMuted }
        if isRunning {
            engine.setSyncedMasterMuted(nextMuted)
            updateAdditionalVolumes(.mute(nextMuted))
        } else {
            systemVolumeController.setMasterMute(nextMuted)
        }
    }

    func setHomePodVolume(_ value: Double) {
        guard !controlsBusy, !isMacOnlyPassthrough, homepodVolumeAvailable, value.isFinite else { return }
        let clamped = max(0.0, min(1.0, value))
        homepodVolume = clamped
        if clamped > 0.001 { homepodMuted = false }
        if macVolumeAvailable {
            volumeBalanceOffset = Double(VolumeSyncMath.balanceOffset(primary: Float32(clamped), local: Float32(macVolume)))
            masterVolume = Double(VolumeSyncMath.masterVolume(primary: Float32(clamped), local: Float32(macVolume)))
        } else {
            masterVolume = clamped
        }

        if isRunning {
            engine.setHomePodVolume(Float(clamped))
            updateAdditionalVolumes(.rebase(primary: Float(clamped)))
        } else {
            systemVolumeController.setPrimaryVolume(Float32(clamped))
        }
    }

    func toggleHomePodMute() {
        guard !controlsBusy, !isMacOnlyPassthrough, homepodVolumeAvailable else { return }
        let nextMuted = !homepodMuted
        homepodMuted = nextMuted
        if isRunning {
            engine.setHomePodMuted(nextMuted)
        } else {
            systemVolumeController.setPrimaryMute(nextMuted)
        }
    }

    func setMacVolume(_ value: Double) {
        guard !controlsBusy, macVolumeAvailable, value.isFinite else { return }
        let clamped = max(0.0, min(1.0, value))
        macVolume = clamped
        if clamped > 0.001 { macMuted = false }
        if homepodVolumeAvailable {
            volumeBalanceOffset = Double(VolumeSyncMath.balanceOffset(primary: Float32(homepodVolume), local: Float32(clamped)))
            masterVolume = Double(VolumeSyncMath.masterVolume(primary: Float32(homepodVolume), local: Float32(clamped)))
        } else {
            masterVolume = clamped
        }

        if isRunning {
            engine.setLocalHardwareVolume(Float(clamped))
        } else {
            systemVolumeController.setLocalVolume(Float32(clamped))
        }
    }

    func toggleMacMute() {
        guard !controlsBusy, macVolumeAvailable else { return }
        let nextMuted = !macMuted
        macMuted = nextMuted
        if isRunning {
            engine.setLocalHardwareMuted(nextMuted)
        } else {
            systemVolumeController.setLocalMute(nextMuted)
        }
    }

    func alignVolumesEqual() {
        guard !controlsBusy, !isMacOnlyPassthrough, hasVolumeImbalance else { return }
        let target = homepodVolume
        macVolume = target
        masterVolume = target
        volumeBalanceOffset = 0.0
        defaults.set(0.0, forKey: localOutput.preferenceKey(PrefKeys.volumeBalanceOffset))
        if isRunning {
            if macVolumeAvailable { engine.alignVolumesEqual() }
            updateAdditionalVolumes(.match(primary: Float(target)))
        } else {
            systemVolumeController.alignEqual()
        }
        appendLog(fmt(.volumesAlignedLogFormat, target * 100))
    }

    // MARK: - Independent device-scoped taps for the other selected clocks

    private var enginesStoppedCleanly: Bool { engine.didCleanlyStop && !cleanupFailed }

    private func stopEngines(completion: @escaping @Sendable () -> Void) {
        stopBridges()
        bridgeStops.enter()
        engine.stopAsync { [bridgeStops] in bridgeStops.leave() }
        bridgeStops.notify(queue: .main, execute: completion)
    }

    private func stopBridges() {
        for uid in Array(bridges.keys) { stopBridge(uid) }
        failedOutputs.removeAll()
    }

    private func stopBridge(_ uid: String) {
        guard let bridge = bridges.removeValue(forKey: uid) else { return }
        volumes[uid] = nil
        bridgeDelays[uid] = nil
        delayEdits.cancel(for: uid)
        stoppingBridges.insert(uid)
        bridgeStops.enter()
        bridge.stopAsync { [weak self, bridgeStops, bridge] in
            Task { @MainActor in
                defer { bridgeStops.leave() }
                guard let self else { return }
                self.stoppingBridges.remove(uid)
                if !bridge.didCleanlyStop {
                    self.cleanupFailed = true
                    self.lastError = DualOutputError.cleanupFailed.description
                } else if self.additionalUIDs.contains(uid) {
                    self.scheduleHALRefresh()
                }
            }
        }
    }

    private func reconcileBridges() {
        guard isRunning, !systemSleeping, !controlsBusy, !isCalibrating,
              engineState == .active, isAirPlayRouteReady,
              confirmedRouteRevision == routeRevision.load(ordering: .acquiring),
              let source = activeAirPlayOutput else { return }
        let wanted = additionalUIDs
        for uid in Set(bridges.keys).subtracting(wanted) { stopBridge(uid) }
        guard !cleanupFailed else { return }
        for device in localDevices where wanted.contains(device.uid) && bridges[device.uid] == nil
            && !stoppingBridges.contains(device.uid) && !failedOutputs.contains(device.uid) {
            startBridge(device, source: source)
        }
    }

    private func startBridge(_ device: HALDeviceInfo, source: HALDeviceInfo) {
        let uid = device.uid
        let bridge = DualOutputEngine(role: .additionalSpeakers)
        bridges[uid] = bridge
        let delay = DualOutputEngine.computeAutoAlignment(mode: .p1DecoupledRing, homepod: source, local: device)
        let context = calibrationContext(for: uid)
        var offset = context.flatMap { calibrationProfiles.offset(for: $0) }
        var trim = context.flatMap { calibrationProfiles.manualTrim(for: $0) } ?? 0
        let proposed = OutputDelay(baseMs: delay.baseDelayMs + (offset ?? 0), trimMs: trim,
                                   mode: .p1DecoupledRing, sampleRate: source.nominalSampleRate)
        if !proposed.isRealizable {
            if let context { calibrationProfiles.invalidate(context) }
            offset = nil
            trim = 0
        }
        let config = DualOutputConfig(mode: .p1DecoupledRing, homepodUID: source.uid,
            localUID: uid, initialDelayMs: delay.baseDelayMs + (offset ?? 0), manualTrimMs: trim,
            initialCalibratedHALOffsetMs: offset, initialCalibrationContext: context,
            followSystemVolume: false, restoreLocalHardwareOnStop: false)
        bridge.onCalibrationInvalidated = { [weak self, weak bridge, store = calibrationProfiles] _ in
            if let context { store.invalidate(context) }
            Task { @MainActor in
                guard let self, let bridge, self.bridges[uid] === bridge else { return }
                self.delayEdits.cancel(for: uid)
                self.bridgeDelays[uid] = nil
            }
        }
        bridge.onVolumeChanged = { [weak self, weak bridge] volume in
            Task { @MainActor in
                guard let self, let bridge, self.bridges[uid] === bridge else { return }
                self.volumes[uid] = volume
            }
        }
        bridge.onStateChanged = { [weak self, weak bridge] state in
            Task { @MainActor in
                guard let self, let bridge, self.bridges[uid] === bridge else { return }
                switch state {
                case .error(let message): self.bridgeFailure(device, message)
                case .waitingForLocalOutput, .fallbackLocalOnly, .idle:
                    self.stopBridge(uid)
                    self.scheduleHALRefresh()
                default: break
                }
            }
        }
        bridge.startAsync(config: config) { [weak self, weak bridge] result in
            Task { @MainActor in
                guard let self, let bridge, self.bridges[uid] === bridge else { return }
                switch result {
                case .success:
                    guard self.confirmedRouteRevision == self.routeRevision.load(ordering: .acquiring),
                          self.isRunning, self.additionalUIDs.contains(uid) else {
                        self.stopBridge(uid)
                        return
                    }
                    self.volumes[uid] = bridge.currentVolumeSnapshot()
                    let applied = bridge.telemetrySnapshot()
                    self.bridgeDelays[uid] = OutputDelay(applied)
                    self.appendLog(String(format: "Additional output active: %@, %.2f ms", device.name, applied.targetLocalDelayMs))
                case .failure(let error): self.bridgeFailure(device, String(describing: error))
                }
            }
        }
    }

    private func bridgeFailure(_ device: HALDeviceInfo, _ message: String) {
        failedOutputs.insert(device.uid)
        stopBridge(device.uid)
        lastError = device.name + " — " + message
        appendLog("Additional output failed: " + device.name + " " + message)
    }

    func setAdditionalVolume(_ uid: String, _ value: Double) {
        guard !controlsBusy, value.isFinite else { return }
        bridges[uid]?.setLocalHardwareVolume(Float(value))
    }

    func toggleAdditionalMute(_ uid: String) {
        guard !controlsBusy, let volume = volumes[uid] else { return }
        bridges[uid]?.setLocalHardwareMuted(!volume.localMuted)
    }

    // MARK: - Mode, Delay & Calibration

    private func loadLocalVolumePreferences() {
        let syncKey = localOutput.preferenceKey(PrefKeys.followSystemVolume)
        syncVolumes = defaults.object(forKey: syncKey) == nil ? usingMacSpeakers : defaults.bool(forKey: syncKey)
        volumeBalanceOffset = max(-1, min(1, defaults.double(forKey: localOutput.preferenceKey(PrefKeys.volumeBalanceOffset))))
    }

    @discardableResult
    private func updatePrimary() -> Bool {
        let next = outputs.primary(available: availableUIDs, current: selectedLocalUID)
            ?? LocalOutputSelection(uid: "", name: "")
        guard next.uid != selectedLocalUID else { return false }
        localOutput = next
        loadLocalVolumePreferences()
        hasSavedCalibration = false
        manualTrimMs = 0
        calibrationStatus = nil
        return true
    }

    func setOutput(_ device: LocalOutputSelection, enabled: Bool) {
        guard canChangeLocalOutput, outputs.contains(device.uid) != enabled,
              !enabled || (availableUIDs.contains(device.uid) && (mode != .p2MutedFanOut || outputs.members.isEmpty))
              else { return }
        outputs.set(device, enabled: enabled)
        failedOutputs.remove(device.uid)
        if let data = try? JSONEncoder().encode(outputs.members) { defaults.set(data, forKey: PrefKeys.outputs) }
        let changed = updatePrimary()
        lastError = nil
        if outputs.members.isEmpty {
            suppressAutoStart()
            stop()
        } else if isRunning {
            if changed || isMacOnlyPassthrough { restartPlayback(.dualSync) }
            else { reconcileBridges() }
        } else {
            if pendingAutoTakeoverMode == nil { advanceOperation() }
            if enabled && activeAirPlayOutput != nil && pendingAutoTakeoverMode == nil {
                beginGracefulAutoTakeover(targetMode: .dualSync)
            } else {
                refreshDevices(recomputeDelay: true)
            }
        }
    }

    private func restartPlayback(_ listening: OutputListeningMode) {
        // A local edit belongs to this route only. Never carry it across a default-output change.
        guard let revision = confirmedRouteRevision, revision == routeRevision.load(ordering: .acquiring) else {
            stop()
            return
        }
        beginGracefulAutoTakeover(targetMode: listening, requiring: sessionReceiverID)
        if pendingAutoTakeoverMode != nil { restartRevision = revision }
    }

    func onModeChanged() {
        guard !isRunning, !isStarting, !isStopping else { return }
        if multipleOutputs && mode == .p2MutedFanOut { mode = .p1DecoupledRing }
        advanceOperation()
        defaults.set(mode.rawValue, forKey: PrefKeys.mode)
        refreshDevices(recomputeDelay: true)
    }

    func recomputeAutoDelay() {
        guard !isRunning, !isStarting else { return }
        var savedOffset = savedCalibratedOffset()
        hasSavedCalibration = (savedOffset != nil)
        var proposedTrim = calibrationContext().flatMap { calibrationProfiles.manualTrim(for: $0) } ?? 0

        guard let hp = homepodDevices.first(where: { $0.uid == selectedHomePodUID }),
              let loc = localDevices.first(where: { $0.uid == selectedLocalUID }) else {
            if let target = selectedTargetHomePod {
                alignmentSummary = fmt(.bonjourDiscoveredSummaryFormat, target.name)
            } else {
                alignmentSummary = tr(.noDeviceSummary)
            }
            return
        }
        let (plan, autoBase) = DualOutputEngine.computeAutoAlignment(
            mode: mode,
            homepod: hp,
            local: loc,
            manualTrimMs: proposedTrim
        )
        var proposedBase = autoBase + (savedOffset ?? 0)
        let minimum = mode == .p2MutedFanOut ? -3000
            : DualOutputEngine.minimumLocalDelayMs(mode: mode, sampleRate: hp.nominalSampleRate)
        let effective = proposedBase + proposedTrim
        if !effective.isFinite || effective < minimum || effective > 3000 {
            // A changed HAL latency can make an old residual/trim impossible even with the
            // same format. Discard it instead of silently clamping the DSP while showing it.
            if let context = calibrationContext() { calibrationProfiles.invalidate(context) }
            savedOffset = nil
            hasSavedCalibration = false
            proposedTrim = 0
            proposedBase = autoBase
        }
        let summary = savedOffset.map { fmt(.savedCalibrationSummaryFormat, autoBase, $0, proposedBase) }
            ?? plan.explanation
        baseDelayMs = proposedBase
        manualTrimMs = proposedTrim
        alignmentSummary = summary
    }

    func reapplyAutoHALDelay(for uid: String) async {
        guard canAdjustDelay(for: uid), let output = outputEngine(for: uid) else { return }
        let generation = operationGeneration
        isResettingAlignment = true
        let refreshed = await refreshDevicesNow(recomputeDelay: false)
        guard generation == operationGeneration else { return }
        isResettingAlignment = false
        guard refreshed, canAdjustDelay(for: uid), outputEngine(for: uid) === output else { return }
        let context = calibrationContext(for: uid)
        guard context != nil || followsCurrentAirPlay else { return }
        lastError = nil
        if !isRunning {
            guard let hp = activeAirPlayOutput, let local = localDevices.first(where: { $0.uid == selectedLocalUID }) else { return }
            let (_, base) = DualOutputEngine.computeAutoAlignment(mode: mode, homepod: hp, local: local, manualTrimMs: 0)
            let minimum = mode == .p2MutedFanOut ? -3000
                : DualOutputEngine.minimumLocalDelayMs(mode: mode, sampleRate: hp.nominalSampleRate)
            guard base.isFinite, base >= minimum, base <= 3000 else {
                lastError = tr(.autoHALUnavailable)
                return
            }
            if let context { calibrationProfiles.invalidate(context) }
            recomputeAutoDelay()
            showAutoHALReset(base: base, frames: hp.primaryOutputStreamLatency ?? 0, sampleRate: hp.nominalSampleRate)
            return
        }
        isResettingAlignment = true
        delayEdits.cancel(for: uid)
        let revision = confirmedRouteRevision
        output.applyAutoHALDelay { [weak self, store = calibrationProfiles] applied in
            // Revoke older persistence receipts before the UI can start another measurement.
            if applied != nil, let context { store.invalidate(context) }
            Task { @MainActor in
                guard let self, self.operationGeneration == generation else { return }
                self.isResettingAlignment = false
                guard self.outputEngine(for: uid) === output, self.isRunning,
                      self.confirmedRouteRevision == revision,
                      revision == self.routeRevision.load(ordering: .acquiring) else { return }
                guard let applied, applied.localUID == uid else { self.lastError = self.tr(.autoHALUnavailable); return }
                if uid != self.selectedLocalUID {
                    self.bridgeDelays[uid] = OutputDelay(applied)
                    self.appendLog(String(format: "Reset output delay: %@, %.2f ms", uid, applied.baseDelayMs))
                    return
                }
                self.telemetry = applied
                self.baseDelayMs = applied.baseDelayMs
                self.manualTrimMs = applied.manualTrimMs
                self.hasSavedCalibration = false
                self.showAutoHALReset(base: applied.baseDelayMs, frames: applied.homepodStreamLatencyFrames,
                                      sampleRate: applied.homepodSampleRate)
            }
        }
    }

    private func showAutoHALReset(base: Double, frames: UInt32, sampleRate: Double) {
        let latencyMs = sampleRate > 0 ? Double(frames) / sampleRate * 1000 : 0
        let status = fmt(.autoHALAppliedFormat, base, frames, latencyMs, shortTimeFormatter.string(from: Date()))
        calibrationStatus = nil
        appendLog(status)
    }

    func toggleStartStop() {
        if pendingAutoTakeoverMode != nil {
            cancelAutoTakeover()
        } else if canStop {
            suppressAutoStart()
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard !isRunning, !isStarting, !isSwitchingOutput, !isStopping, !isQuitting else { return }
        selectTriMode(.dualSync)
    }

    private func startPipelineWithCurrentDevices(generation: UInt64) {
        guard operationGeneration == generation, wantsDualOutput, !isQuitting,
              isAirPlayRouteReady, confirmedRouteRevision == routeRevision.load(ordering: .acquiring),
              HALProber.getDeviceID(forSystemSelector: kAudioHardwarePropertyDefaultOutputDevice) == confirmedOutputID,
              !selectedHomePodUID.isEmpty, !selectedLocalUID.isEmpty,
              localDevices.contains(where: { $0.uid == selectedLocalUID }) else {
            lastError = tr(.noHomePodOrLocalError)
            requestedListeningMode = .homePodOnly
            return
        }
        lastError = nil
        calibrationStatus = nil
        pendingAutoTakeoverMode = nil
        autoStart.suppress(revision: confirmedRouteRevision ?? routeRevision.load(ordering: .acquiring))
        let zeroDelayLocalPassthrough = requestedListeningMode == .macOnlyPassthrough
        isStarting = true
        statusText = tr(.statusStartingWithTCCPrompt)

        activeCalibrationContext = calibrationContext()
        sessionReceiverID = confirmedTargetID
        installEngineCallbacks(generation: generation)
        let savedOffset = savedCalibratedOffset()
        let cfg = DualOutputConfig(
            mode: mode,
            homepodUID: selectedHomePodUID,
            localUID: selectedLocalUID,
            initialDelayMs: baseDelayMs,
            manualTrimMs: manualTrimMs,
            initialCalibratedHALOffsetMs: savedOffset,
            initialCalibrationContext: activeCalibrationContext,
            localGain: Float(localGain),
            localMuted: false, // The volume follower tracks hardware mute independently.
            followSystemVolume: syncVolumes,
            initialLocalVolumeOffset: Float(volumeBalanceOffset),
            restoreLocalHardwareOnStop: false,
            zeroDelayLocalPassthrough: zeroDelayLocalPassthrough
        )
        reconfigureVolumeController()

        if followsCurrentAirPlay {
            appendLog(String(format: "Starting dual output on current AirPlay with HAL base %.2f ms, trim %+.2f ms (session only)",
                             cfg.initialDelayMs, cfg.manualTrimMs))
        }
        engine.startAsync(config: cfg) { [weak self] result in
            Task { @MainActor in
                guard let self, self.operationGeneration == generation, self.wantsDualOutput,
                      !self.isQuitting else { return }
                switch result {
                case .success:
                    let refreshed = await self.refreshDevicesNow(recomputeDelay: false)
                    guard self.operationGeneration == generation, self.isStarting, self.wantsDualOutput else { return }
                    self.isStarting = false
                    guard refreshed, self.isAirPlayRouteReady, self.confirmedTargetID == nil || self.calibrationContext() != nil else {
                        self.stop()
                        self.lastError = self.fmt(.routeAutoSwitchFailedFormat, self.preferredHomePodDisplayName)
                        return
                    }
                    self.isRunning = true
                    if let volume = self.engine.currentVolumeSnapshot() { self.applyVolumeSnapshot(volume) }
                    let actualContext = self.calibrationContext()
                    if let previous = self.activeCalibrationContext, previous != actualContext {
                        self.calibrationProfiles.invalidate(previous)
                        self.hasSavedCalibration = false
                    }
                    self.activeCalibrationContext = actualContext
                    let applied = self.engine.telemetrySnapshot()
                    self.isMacOnlyPassthrough = applied.zeroDelayLocalPassthrough == true
                    self.telemetry = applied
                    self.baseDelayMs = applied.baseDelayMs
                    self.manualTrimMs = applied.manualTrimMs
                    self.statusText = self.formatState(self.engineState)
                    self.appendLog(String(format: "Local output active: %@, %.1f ms",
                        self.localName, applied.baseDelayMs + applied.manualTrimMs))
                    self.startPolling()
                    self.reconcileBridges()
                case .failure(let err):
                    self.isStarting = false
                    self.isRunning = false
                    self.requestedListeningMode = .homePodOnly
                    self.reconfigureVolumeController()
                    if case DualOutputError.cancelled = err {
                        return
                    }
                    self.lastError = "\(err)"
                    self.statusText = self.tr(.statusStartFailed)
                }
            }
        }
    }

    func stop() {
        let generation = advanceOperation()
        requestedListeningMode = .homePodOnly
        isStopping = true
        pollTimer?.invalidate()
        pollTimer = nil
        isRunning = false
        isStarting = false
        isCalibrating = false
        isMacOnlyPassthrough = false
        calibrationStatus = nil
        lastError = nil
        statusText = tr(.statusStopping)
        telemetry = nil
        reconfigureVolumeController()
        stopEngines { [weak self] in
            Task { @MainActor in
                guard let self, self.operationGeneration == generation else { return }
                self.isStopping = false
                let stoppedState = self.engine.currentState
                self.engineState = self.awaitingReceiverValidation && self.wantsDualOutput && self.enginesStoppedCleanly
                    ? .fallbackLocalOnly : stoppedState
                self.statusText = self.formatState(self.engineState)
                if !self.enginesStoppedCleanly { self.lastError = DualOutputError.cleanupFailed.description }
                else { self.scheduleHALRefresh() }
                self.reconfigureVolumeController()
            }
        }
    }

    func runAcousticCalibration() async {
        if isCalibrating {
            calibrationGeneration &+= 1
            engine.cancelAcousticCalibration()
            isCalibrating = false
            calibrationStatus = nil
            return
        }
        // Format changes need not publish a system device-list event. Read the actual pair at
        // both measurement boundaries instead of saving a new measurement under a stale UI key.
        guard isRunning, !controlsBusy, !isMacOnlyPassthrough, !multipleOutputs, engineState.canRequestAcousticCalibration else { return }
        isCalibrating = true
        calibrationStatus = tr(.calibrationRunning)
        calibrationGeneration &+= 1
        let calibrationID = calibrationGeneration
        let generation = operationGeneration
        let refreshed = await refreshDevicesNow(recomputeDelay: false)
        guard generation == operationGeneration, calibrationID == calibrationGeneration else { return }
        let actualContext = calibrationContext()
        if let previous = activeCalibrationContext, previous != actualContext {
            calibrationProfiles.invalidate(previous)
            hasSavedCalibration = false
        }
        activeCalibrationContext = actualContext
        guard refreshed, isRunning, !controlsBusy, !isMacOnlyPassthrough, engineState.canRequestAcousticCalibration,
              isAirPlayRouteReady, actualContext != nil || followsCurrentAirPlay else {
            isCalibrating = false
            calibrationStatus = nil
            lastError = tr(.calibrationRequiresRunning)
            return
        }
        lastError = nil
        let context = actualContext
        let routeAtStart = confirmedRouteRevision
        let profileRevision = context.map { calibrationProfiles.revision(for: $0) }
        engine.runInteractiveAcousticCalibration(amplitude: 0.30, onProbeProgress: { [weak self] group, burst in
            Task { @MainActor in
                guard let self, self.operationGeneration == generation,
                      self.calibrationGeneration == calibrationID, self.isCalibrating else { return }
                self.calibrationStatus = group == 4 ? self.fmt(.calibrationReverseProgress, burst)
                    : self.fmt(.calibrationProbeProgress, group, burst)
            }
        }) { [weak self] result in
            Task { @MainActor in
                guard let self, self.operationGeneration == generation,
                      self.calibrationGeneration == calibrationID, self.isRunning else { return }
                let refreshed = await self.refreshDevicesNow(recomputeDelay: false)
                guard self.operationGeneration == generation, self.calibrationGeneration == calibrationID, self.isRunning else { return }
                guard refreshed, self.isAirPlayRouteReady, self.confirmedRouteRevision == routeAtStart, self.calibrationContext() == context else {
                    if let context { self.calibrationProfiles.invalidate(context) }
                    self.activeCalibrationContext = self.calibrationContext()
                    self.hasSavedCalibration = false
                    self.isCalibrating = false
                    self.calibrationStatus = nil
                    self.engine.cancelAcousticCalibration()
                    self.menuError = .calibration(.routeChanged)
                    return
                }
                self.isCalibrating = false
                switch result {
                case .success(let res):
                    guard let offset = self.engine.currentCalibratedHALOffsetMs else { return }
                    if let context, let profileRevision, !self.calibrationProfiles.save(
                        offsetMs: offset, for: context, expectedRevision: profileRevision) {
                        self.hasSavedCalibration = false
                        self.calibrationStatus = nil
                        return
                    }
                    self.baseDelayMs = res.newBaseDelayMs
                    self.hasSavedCalibration = context != nil
                    self.appendLog(String(format: "Calibration %@: base %.2f ms, pre-calibration residual %+.2f ms, spread %.2f ms",
                                          context == nil ? "applied to current session" : "saved",
                                          res.newBaseDelayMs, res.residualErrorMs, res.consistencyErrorMs))
                    self.calibrationStatus = self.fmt(
                        context == nil ? .sessionCalibrationCompleteFormat : .calibrationCompleteFormat,
                        res.residualErrorMs,
                        res.newBaseDelayMs,
                        res.consistencyErrorMs
                    )
                case .failure(let err):
                    self.appendLog("Calibration result: \(err)")
                    self.calibrationStatus = nil
                    if let error = err as? AcousticCalibrationError {
                        self.menuError = .calibration(error)
                    } else {
                        self.lastError = err.localizedDescription
                    }
                }
            }
        }
    }

    func applyTrim(_ value: Double, for uid: String) {
        guard value.isFinite, canAdjustDelay(for: uid), let range = delay(for: uid)?.trimRange,
              let output = outputEngine(for: uid) else { return }
        let context = calibrationContext(for: uid)
        let bounded = max(range.lowerBound, min(range.upperBound, value))
        let profileRevision = context.map { calibrationProfiles.revision(for: $0) }
        if !isRunning {
            if let context, let profileRevision,
               calibrationProfiles.saveManualTrim(bounded, for: context, expectedRevision: profileRevision) {
                manualTrimMs = bounded
            }
            return
        }
        let editID = delayEdits.begin(for: uid)
        let generation = operationGeneration
        let routeAtStart = confirmedRouteRevision
        output.setManualTrimMs(bounded) { [weak self, weak output] applied in
            Task { @MainActor in
                guard let self, let output, let applied, self.operationGeneration == generation,
                      self.outputEngine(for: uid) === output, self.delayEdits.accept(editID, for: uid),
                      self.isRunning, self.isAirPlayRouteReady, self.confirmedRouteRevision == routeAtStart,
                      routeAtStart == self.routeRevision.load(ordering: .acquiring),
                      self.calibrationContext(for: uid) == context else { return }
                let snapshot = output.telemetrySnapshot()
                guard snapshot.localUID == uid, snapshot.manualTrimMs == applied else { return }
                if let context, let profileRevision,
                   !self.calibrationProfiles.saveManualTrim(applied, for: context, expectedRevision: profileRevision) { return }
                if uid == self.selectedLocalUID {
                    self.telemetry = snapshot
                    self.manualTrimMs = applied
                } else {
                    self.bridgeDelays[uid] = OutputDelay(snapshot)
                }
            }
        }
    }

    func openTCCAudioCaptureSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func openTCCMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    func openSoundSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    func safeQuit() {
        guard !isQuitting else { return }
        let pendingRoute = routeTask
        isQuitting = true
        advanceOperation()
        requestedListeningMode = .homePodOnly
        halRefreshGeneration &+= 1
        halRefreshWorkItem?.cancel()
        pollTimer?.invalidate()
        pollTimer = nil
        isRunning = false
        isStarting = false
        isCalibrating = false
        bonjourBrowser.stop()
        systemVolumeController.stop()
        idleHALMonitor?.stop()
        stopEngines {
            Task { @MainActor in
                await pendingRoute?.value
                self.diagnosticLog.flush()
                NSApplication.shared.terminate(nil)
            }
        }
    }

    private func startPolling() {
        pollTimer?.invalidate()
        let generation = operationGeneration
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.operationGeneration == generation, self.isRunning else { return }
                self.telemetry = self.engine.telemetrySnapshot()
                for (uid, bridge) in self.bridges {
                    let t = bridge.telemetrySnapshot()
                    self.bridgeDelays[uid] = t.localUID == uid && t.sampleRate > 0 ? OutputDelay(t) : nil
                }
            }
        }
    }

    private func installObservers() {
        let wsNC = NSWorkspace.shared.notificationCenter
        sleepObserver = wsNC.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.systemSleeping = true
                self.bonjourBrowser.stop()
                self.wakeTask?.cancel()
                self.confirmedOutputID = nil
                self.confirmedTargetID = nil
                self.isAirPlayRouteReady = false
                if self.isSwitchingOutput || self.isStarting || self.pendingAutoTakeoverMode != nil { self.stop(); return }
                guard self.isRunning else { return }
                self.pollTimer?.invalidate()
                self.pollTimer = nil
                self.calibrationGeneration &+= 1
                self.isCalibrating = false
                self.appendLog(self.tr(.sleepPauseLog))
                self.stopBridges()
                self.engine.handleSystemWillSleep()
            }
        }
        wakeObserver = wsNC.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isQuitting else { return }
                self.systemSleeping = false
                self.bonjourBrowser.start()
                self.refreshDevices(recomputeDelay: false)
                // Always clear the engine sleep fence, including after a stop while asleep.
                self.engine.handleSystemDidWake()
                if self.isRunning && self.wantsDualOutput { self.appendLog(self.tr(.wakeReconnectLog)) }
            }
        }
        localeObserver = NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.appLanguage == .system else { return }
                self.resolvedLanguage = L10n.resolved
                self.statusText = self.formatState(self.engineState)
            }
        }
    }
}

struct AirSyncMenuView: View {
    @ObservedObject var vm: AirSyncViewModel
    @State private var showingDiagnostics = false

    private var outputHelp: String {
        if !vm.isAirPlayRouteReady { return vm.tr(.selectOutputs) }
        if vm.followsCurrentAirPlay { return vm.tr(.followingSystemAirPlay) }
        switch vm.activeListeningMode {
        case .macOnlyPassthrough: return vm.tr(.triModeMacOnlyHint)
        case .dualSync: return vm.tr(.triModeDualHint)
        case .homePodOnly: return vm.tr(.triModeHomePodHint)
        }
    }

    private var statusColor: Color {
        if vm.isSwitchingOutput { return .blue }
        switch vm.engineState {
        case .active: return .green
        case .calibrating, .starting, .reconnecting, .awaitingTCC: return .blue
        case .waitingForLocalOutput, .fallbackLocalOnly, .tccDenied: return .orange
        case .error: return .red
        default: return .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Header
            HStack(spacing: 6) {
                Image(nsImage: DevicePairIcon.image(isRunning: vm.isRunning))
                    .renderingMode(.template)
                    .foregroundStyle(vm.isRunning ? statusColor : .secondary)
                    .accessibilityHidden(true)
                Text("AirSync")
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Text(vm.isSwitchingOutput ? vm.tr(.statusSwitchingOutput) : vm.statusText)
                    .font(.caption)
                    .foregroundStyle(statusColor)
                    .lineLimit(1)
                Menu {
                    ForEach(AppLanguage.allCases) { lang in
                        Button {
                            vm.setLanguage(lang)
                        } label: {
                            HStack {
                                Text(lang.nativeDisplayName)
                                if vm.appLanguage == lang {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "globe")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(vm.tr(.languageMenuTitle))
            }

            // 1. Output Mode & Switcher Card (Listening modes and receiver confirmation)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(vm.isAirPlayRouteReady ? Color.green : (vm.pendingAutoTakeoverMode != nil ? Color.blue : Color.secondary.opacity(0.6)))
                        .frame(width: 7, height: 7)
                    Text(vm.fmt(.systemOutputPrefix, vm.activeSystemOutputDescription))
                        .font(.caption)
                        .help(outputHelp)
                        .lineLimit(1)
                    Spacer()
                    if vm.bonjourHomePods.count > 1 {
                        Menu(vm.preferredHomePodDisplayName) {
                            ForEach(vm.bonjourHomePods) { hp in
                                Button(hp.name) {
                                    vm.selectPreferredHomePod(hp)
                                }
                            }
                        }
                        .controlSize(.mini)
                        .disabled(vm.isRunning || vm.controlsBusy)
                    }
                    if vm.isAirPlayRouteReady && !vm.followsCurrentAirPlay {
                        Button(vm.tr(.disconnectHomePodButton)) {
                            vm.switchSpeakerToLocal()
                        }
                        .buttonStyle(.link)
                        .font(.caption2)
                        .disabled(vm.controlsBusy)
                        .help(vm.tr(.disconnectHomePodHelp))
                    }
                }

                Toggle(vm.tr(.autoStartAirPlay), isOn: Binding(
                    get: { vm.autoStart.enabled }, set: { vm.setAutoStart($0) }
                ))
                .controlSize(.small)

                if vm.isAirPlayRouteReady {
                    Picker("", selection: Binding(
                        get: { vm.activeListeningMode },
                        set: { vm.selectTriMode($0) }
                    )) {
                        Text(vm.displayName(for: .macOnlyPassthrough)).tag(OutputListeningMode.macOnlyPassthrough)
                        Text(vm.tr(.modeDualSync)).tag(OutputListeningMode.dualSync)
                        Text(vm.tr(vm.followsCurrentAirPlay ? .modeAirPlayOnly : .modeHomePodOnly)).tag(OutputListeningMode.homePodOnly)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .disabled(vm.controlsBusy || vm.isCalibrating)
                } else if vm.pendingAutoTakeoverMode != nil {
                    Text(vm.fmt(vm.activeAirPlayOutput != nil
                        ? .checkingCurrentReceiverFormat : .waitingForHomePodTakeoverFormat, vm.preferredHomePodDisplayName))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 8) {
                        Button {
                            vm.selectTriMode(.dualSync)
                        } label: {
                            Label(vm.fmt(.connectHomePodAutoTakeoverFormat, vm.preferredHomePodDisplayName),
                                  systemImage: "hifispeaker.fill")
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .disabled(vm.controlsBusy)

                    }
                }

                if let routeMsg = vm.routeStatusMessage, vm.pendingAutoTakeoverMode == nil {
                    Text(routeMsg)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

            }
            .padding(8)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))

            if !vm.isMacOnlyPassthrough {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(vm.tr(.systemVolumeTitle))
                            .font(.caption.weight(.semibold))
                            .fixedSize()
                            .help(vm.tr(vm.syncVolumes ? .volumeSyncedHint : .volumeIndependentHint))
                        Spacer(minLength: 0)
                        Button(vm.tr(.alignVolumesButton)) {
                            vm.alignVolumesEqual()
                        }
                        .controlSize(.mini)
                        .disabled(vm.controlsBusy || !vm.hasVolumeImbalance)
                        .help(vm.tr(.alignVolumesHelp))
                        Picker("", selection: Binding(
                            get: { vm.syncVolumes },
                            set: { vm.setSyncVolumes($0) }
                        )) {
                            Text(vm.tr(.volumeModeSynced)).tag(true)
                            Text(vm.tr(.volumeModeIndependent)).tag(false)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.mini)
                        .fixedSize()
                        .disabled(vm.controlsBusy)
                    }

                    volumeSliderRow(
                        icon: vm.isMasterMuted ? "speaker.slash.fill" : "speaker.wave.3.fill",
                        isMuted: vm.isMasterMuted,
                        label: vm.tr(.volumeMasterLabel),
                        value: Binding(
                            get: { vm.masterVolume },
                            set: { vm.setMasterVolume($0) }
                        ),
                        enabled: !vm.controlsBusy && (vm.homepodVolumeAvailable || vm.macVolumeAvailable),
                        unavailableText: vm.tr(.volumeNoDeviceLabel),
                        onEditingChanged: { vm.setSliderDragging("master", isEditing: $0) },
                        onToggleMute: { vm.toggleMasterMute() }
                    )

                    volumeSliderRow(
                        icon: vm.homepodMuted ? "speaker.slash.fill" : "hifispeaker.fill",
                        isMuted: vm.homepodMuted,
                        label: vm.outputDisplayName,
                        value: Binding(
                            get: { vm.homepodVolume },
                            set: { vm.setHomePodVolume($0) }
                        ),
                        enabled: !vm.controlsBusy && vm.homepodVolumeAvailable,
                        unavailableText: vm.tr(.volumeDisconnectedLabel),
                        onEditingChanged: { vm.setSliderDragging("homepod", isEditing: $0) },
                        onToggleMute: { vm.toggleHomePodMute() }
                    )
                }
                .padding(8)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            }

            if !vm.isRunning {
                HStack {
                    Text(vm.tr(.homepodLabel))
                        .font(.caption)
                        .frame(width: 72, alignment: .leading)
                    Picker("", selection: Binding(
                        get: { vm.selectedTargetHomePodID },
                        set: { id in
                            if let target = vm.bonjourHomePods.first(where: { $0.id == id }) {
                                vm.selectPreferredHomePod(target)
                            }
                        }
                    )) {
                        if !vm.bonjourHomePods.contains(where: { $0.id == vm.selectedTargetHomePodID }) {
                            Text(vm.selectedTargetHomePodID.isEmpty ? vm.tr(.notConnected)
                                 : vm.fmt(.bonjourDisconnectedFormat, vm.preferredHomePodDisplayName))
                                .tag(vm.selectedTargetHomePodID)
                        }
                        ForEach(vm.bonjourHomePods) { device in
                            let repeatedName = vm.bonjourHomePods.filter { $0.name == device.name }.count > 1
                            Text(repeatedName ? "\(device.name) · \(device.deviceID ?? device.id)" : device.name).tag(device.id)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .disabled(vm.controlsBusy)
                }
            }

            outputChecklist

            VStack(alignment: .leading, spacing: 4) {
                if vm.canManuallyConfirmReceiver {
                    Button(vm.fmt(.confirmReceiverProfileFormat, vm.preferredHomePodDisplayName)) {
                        vm.checkCurrentReceiver(userConfirmed: true)
                    }
                    .buttonStyle(.link)
                    .font(.caption2)
                    .disabled(vm.controlsBusy)
                }
                if let cal = vm.calibrationStatus {
                    Text(cal)
                        .font(.caption2)
                        .foregroundStyle(vm.isCalibrating ? .blue : .green)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    Toggle(vm.tr(.launchAtLogin), isOn: Binding(
                        get: { vm.launchAtLogin },
                        set: { vm.setLaunchAtLogin($0) }
                    ))
                    .controlSize(.small)
                    Spacer()
                    Button(vm.tr(.soundSettingsLink)) { vm.openSoundSettings() }
                        .buttonStyle(.link)
                        .font(.caption2)
                }
                .padding(.top, 2)
            }


            if vm.telemetry?.suspectedTCCDenied == true {
                HStack {
                    Text(vm.tr(.tccSilenceWarning))
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Button(vm.tr(.openSettingsButton)) { vm.openTCCAudioCaptureSettings() }
                        .controlSize(.mini)
                }
            }

            if let err = vm.lastError {
                VStack(alignment: .leading, spacing: 4) {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    HStack(spacing: 6) {
                        if vm.needsMicPermission {
                            Button(vm.tr(.openMicSettingsButton)) { vm.openTCCMicrophoneSettings() }
                                .controlSize(.mini)
                        }
                    }
                }
            }

            Divider()

            HStack {
                Button(
                    vm.pendingAutoTakeoverMode != nil ? vm.tr(.cancelWaitingButton)
                        : vm.isRunning || (vm.canStop && !vm.isStarting && !vm.isSwitchingOutput)
                        ? vm.tr(.stopDualOutput)
                        : (vm.isStarting || vm.isSwitchingOutput
                            ? vm.tr(.cancelStart)
                            : (vm.isAirPlayRouteReady ? vm.tr(.startDualOutput) : vm.tr(.switchAndStartDualOutput)))
                ) {
                    vm.toggleStartStop()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!vm.canStop && vm.localDevice == nil)

                Button(vm.tr(.refreshButton)) { vm.refreshReceiver() }
                Spacer()
                Button(vm.tr(.safeQuitButton)) { vm.safeQuit() }
            }

            DisclosureGroup(vm.tr(.diagnostics), isExpanded: $showingDiagnostics) {
                diagnostics
            }
            .font(.caption)
        }
        .padding(12)
        .frame(width: 400)
    }

    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(vm.tr(.syncRouteLabel))
                    .font(.caption)
                    .frame(width: 72, alignment: .leading)
                Picker("", selection: $vm.mode) {
                    Text(vm.tr(.routeP1Ring)).tag(RoutingMode.p1DecoupledRing)
                    Text(vm.tr(.routeP1Single)).tag(RoutingMode.p1SingleAggregate)
                    Text(vm.tr(.routeP2Muted)).tag(RoutingMode.p2MutedFanOut).disabled(vm.multipleOutputs)
                }
                .labelsHidden()
                .controlSize(.small)
                .disabled(vm.isRunning || vm.controlsBusy)
                .onChange(of: vm.mode) { _, _ in vm.onModeChanged() }
            }
            if let t = vm.telemetry {
                VStack(alignment: .leading, spacing: 2) {
                    Text(vm.fmt(.telemetryEngineFormat, t.homepodStreamLatencyFrames, t.homepodSampleRate, t.peakDBFS))
                        .font(.caption2.monospacedDigit())
                    Text(vm.fmt(.telemetryDelayFormat, t.activeLocalDelayMs, t.activeHomePodDelayMs, t.ringFillMs, t.driftCorrectionPPM))
                        .font(.caption2.monospacedDigit())
                    Text(vm.fmt(
                        .telemetryStatsFormat,
                        t.underruns,
                        t.overruns,
                        t.primaryVolume * 100,
                        t.primaryMuted ? vm.tr(.telemetryMutedSuffix) : "",
                        t.localVolume * 100,
                        t.localMuted ? vm.tr(.telemetryMutedSuffix) : ""
                    ))
                    .font(.caption2.monospacedDigit())
                }
            }
            if !vm.logs.isEmpty {
                Text(vm.fmt(.diagnosticLogsFormat, vm.logs.count)).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(vm.logs) { entry in
                            Text(entry.text)
                                .font(.system(size: 9, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .textSelection(.enabled)
                }
                .frame(height: 80)
            }
        }
        .padding(.top, 4)
    }

    private var outputChecklist: some View {
        let rows = vm.outputRows
        let count = vm.outputs.members.count
        let volumeRows = vm.volumes.count + (vm.localDevice == nil ? 0 : 1)
        let delayRows = rows.filter { vm.delay(for: $0.uid) != nil }.count
        let height = (rows.count + volumeRows + delayRows) * 24
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(vm.tr(.localOutputLabel)).fontWeight(.semibold)
                    .help(vm.tr(vm.mode == .p2MutedFanOut ? .singleOutputHint
                                : count == 0 ? .selectOutputs : .additionalSpeakerHint))
                Spacer()
                if !vm.multipleOutputs && count == 1 && !vm.isMacOnlyPassthrough {
                    Button(vm.tr(vm.isCalibrating ? .cancelCalibrateButton : .micCalibrateButton)) {
                        Task { await vm.runAcousticCalibration() }
                    }
                    .controlSize(.mini)
                    .disabled(!vm.isCalibrating && (!vm.isRunning || vm.controlsBusy || !vm.engineState.canRequestAcousticCalibration))
                    .help(vm.tr(vm.isCalibrating ? .cancelCalibrateButton : .calibrationPreparationHint))
                }
                Text(vm.fmt(.selectedCount, count)).foregroundStyle(.secondary)
                Menu {
                    Toggle(vm.tr(.showVirtualOutputs), isOn: $vm.showVirtual)
                } label: {
                    Image(systemName: vm.showVirtual ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(vm.tr(.showVirtualOutputs))
                .help(vm.tr(.showVirtualOutputs))
                Button { vm.refreshReceiver() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help(vm.tr(.refreshButton))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(rows, id: \.uid) { row in
                        outputRow(row)
                    }
                }
            }
            .frame(height: CGFloat(min(216, height)))
        }
        .font(.caption)
        .padding(8)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func outputRow(_ row: LocalOutputSelection) -> some View {
        let uid = row.uid
        let online = vm.availableUIDs.contains(uid)
        let selected = vm.outputs.contains(uid)
        let icon = uid == LocalOutputSelection.speakers ? "laptopcomputer"
            : uid.localizedCaseInsensitiveContains("headphone") ? "headphones" : "speaker.wave.2"
        Toggle(isOn: Binding(get: { vm.outputs.contains(uid) }, set: { vm.setOutput(row, enabled: $0) })) {
            HStack(spacing: 5) {
                Image(systemName: icon).frame(width: 18)
                Text(row.name).lineLimit(1).help(row.name)
                Spacer()
                if !online {
                    Text(vm.tr(.volumeDisconnectedLabel)).foregroundStyle(.secondary)
                } else if selected, vm.isRunning, let delay = vm.delay(for: uid) {
                    Text(vm.fmt(.compensationFormat, delay.baseMs + delay.trimMs))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                if vm.failedOutputs.contains(uid) { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
            }
            .contentShape(Rectangle())
        }
        .toggleStyle(.checkbox)
        .disabled(!vm.canChangeLocalOutput || (!selected && vm.mode == .p2MutedFanOut && !vm.outputs.members.isEmpty))
        .frame(height: 24)
        if selected && online && uid == vm.selectedLocalUID {
            volumeSliderRow(icon: vm.macMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                isMuted: vm.macMuted, label: "", value: Binding(get: { vm.macVolume }, set: { vm.setMacVolume($0) }),
                enabled: !vm.controlsBusy && vm.macVolumeAvailable, unavailableText: "—",
                onEditingChanged: { vm.setSliderDragging("mac", isEditing: $0) }, onToggleMute: { vm.toggleMacMute() })
                .padding(.leading, 20).frame(height: 24)
        } else if selected, let volume = vm.volumes[uid] {
            volumeSliderRow(icon: volume.localMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                isMuted: volume.localMuted, label: "",
                value: Binding(get: { Double(volume.localVolume) }, set: { vm.setAdditionalVolume(uid, $0) }),
                enabled: !vm.controlsBusy && volume.localAvailable, unavailableText: "—",
                onEditingChanged: { _ in }, onToggleMute: { vm.toggleAdditionalMute(uid) })
                .padding(.leading, 20).frame(height: 24)
        }
        if selected && online, let delay = vm.delay(for: uid) {
            delayRow(row, delay: delay)
                .padding(.leading, 20).frame(height: 24)
        }
    }

    private func delayRow(_ row: LocalOutputSelection, delay: OutputDelay) -> some View {
        let uid = row.uid
        let label = vm.fmt(.deviceTrimFormat, row.name)
        let resetTitle = vm.tr(uid == vm.selectedLocalUID && vm.hasSavedCalibration ? .resetHALButton : .autoHALButton)
        return HStack(spacing: 6) {
            Text(vm.tr(.trimLabel))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .help(vm.isRunning ? vm.fmt(.baseDelayUpdatedSummaryFormat, row.name,
                    delay.baseMs, delay.baseMs + delay.trimMs) : vm.alignmentSummary)
            Slider(value: Binding(
                get: { vm.delay(for: uid)?.trimMs ?? delay.trimMs },
                set: { vm.applyTrim($0, for: uid) }
            ), in: delay.trimRange ?? (-50...50), step: 0.5)
            .controlSize(.small)
            .accessibilityLabel(label)
            .accessibilityValue(String(format: "%+.1f ms", delay.trimMs))
            Text(String(format: "%+.1f ms", delay.trimMs))
                .font(.caption.monospacedDigit())
                .frame(width: 60, alignment: .trailing)
            Button(resetTitle) {
                Task { await vm.reapplyAutoHALDelay(for: uid) }
            }
            .controlSize(.mini)
            .accessibilityLabel(row.name + " " + resetTitle)
            .help(row.name + " · " + vm.tr(.autoHALTooltip))
        }
        .disabled(!vm.canAdjustDelay(for: uid))
    }

    @ViewBuilder
    private func volumeSliderRow(
        icon: String,
        isMuted: Bool,
        label: String,
        value: Binding<Double>,
        enabled: Bool,
        unavailableText: String,
        onEditingChanged: @escaping (Bool) -> Void,
        onToggleMute: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 6) {
            Button(action: onToggleMute) {
                Image(systemName: icon)
                    .frame(width: 16)
                    .foregroundStyle(enabled ? (isMuted ? .orange : .primary) : .secondary)
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .help(vm.tr(isMuted ? .volumeUnmuteTooltip : .volumeMuteTooltip))

            if !label.isEmpty {
                Text(label)
                    .help(label)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: 58, alignment: .leading)
                    .foregroundStyle(enabled ? .primary : .secondary)
            }

            Slider(value: value, in: 0...1, onEditingChanged: onEditingChanged)
                .controlSize(.small)
                .disabled(!enabled)

            Text(enabled ? (isMuted ? vm.tr(.volumeMutedLabel) : String(format: "%.0f%%", value.wrappedValue * 100)) : unavailableText)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(enabled ? (isMuted ? .orange : .secondary) : .secondary)
                .frame(width: 42, alignment: .trailing)
        }
    }
}

@main
struct AirSyncMenuBarApp: App {
    @StateObject private var viewModel = AirSyncViewModel()

    var body: some Scene {
        MenuBarExtra {
            AirSyncMenuView(vm: viewModel)
        } label: {
            Image(nsImage: DevicePairIcon.image(isRunning: viewModel.isRunning))
                .renderingMode(.template)
                .accessibilityLabel("AirSync")
        }
        .menuBarExtraStyle(.window)
    }
}
