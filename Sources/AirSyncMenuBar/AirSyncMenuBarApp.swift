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
    @Published private(set) var additionalVolume: VolumeSnapshot?
    var selectedLocalUID: String { localOutput.uid }
    var localDevice: HALDeviceInfo? { localDevices.first { $0.uid == selectedLocalUID } }
    var usingMacSpeakers: Bool { selectedLocalUID == LocalOutputSelection.speakers }
    var localName: String { usingMacSpeakers ? tr(.volumeMacLabel) : localDevice?.name ?? localOutput.name }
    var canIncludeSpeakers: Bool { !usingMacSpeakers && mode != .p2MutedFanOut }
    var usesAdditionalSpeakers: Bool { localOutput.usesAdditionalSpeakers(mode: mode, listening: activeListeningMode) }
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
    private let speakers = DualOutputEngine(role: .additionalSpeakers)
    private var speakerGeneration: UInt64 = 0
    private var speakerSession = false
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
    private var delayEditGeneration: UInt64 = 0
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
    private var realizableTrimRange: ClosedRange<Double>? {
        let rate = telemetry?.sampleRate
            ?? homepodDevices.first(where: { $0.uid == selectedHomePodUID })?.nominalSampleRate ?? 48000
        guard baseDelayMs.isFinite, rate.isFinite, rate > 0 else { return nil }
        let minimum = mode == .p2MutedFanOut ? -3000
            : DualOutputEngine.minimumLocalDelayMs(mode: mode, sampleRate: rate)
        let lower = max(-50, minimum - baseDelayMs)
        let upper = min(50, 3000 - baseDelayMs)
        guard lower < upper else { return nil }
        return lower...upper
    }
    var manualTrimRange: ClosedRange<Double> { realizableTrimRange ?? (-50...50) }
    var canAdjustDelay: Bool {
        !controlsBusy && !systemSleeping && !isCalibrating && !isMacOnlyPassthrough && (!isRunning || engineState == .active)
            && (calibrationContext() != nil || (followsCurrentAirPlay && isRunning)) && realizableTrimRange != nil
    }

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
        if homepodVolumeAvailable && macVolumeAvailable {
            return homepodMuted && macMuted
        }
        if homepodVolumeAvailable { return homepodMuted }
        return macMuted
    }

    var hasVolumeImbalance: Bool {
        homepodVolumeAvailable && macVolumeAvailable && abs(homepodVolume - macVolume) >= 0.015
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
                self.statusText = self.formatState(state)
                if state != .calibrating && !state.canRequestAcousticCalibration { self.isCalibrating = false }
                if state == .waitingForLocalOutput || state == .fallbackLocalOnly || state == .sleeping {
                    self.stopAdditionalSpeakers()
                }
                if state == .waitingForLocalOutput {
                    // The session still owns the requested mode while its local IOProc is stopped.
                    self.isStarting = false
                    self.isRunning = self.wantsDualOutput
                    self.pollTimer?.invalidate()
                    self.pollTimer = nil
                    self.telemetry = nil
                }
                if case .error(let message) = state {
                    self.stopAdditionalSpeakers()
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
        engine.onBaseDelayChanged = { [weak self] _, reason in
            Task { @MainActor in
                guard let self, self.operationGeneration == generation, self.wantsDualOutput else { return }
                let applied = self.engine.telemetrySnapshot()
                self.baseDelayMs = applied.baseDelayMs
                self.manualTrimMs = applied.manualTrimMs
                self.alignmentSummary = self.fmt(.baseDelayUpdatedSummaryFormat, reason,
                                                applied.baseDelayMs, applied.baseDelayMs + applied.manualTrimMs)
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
                self.delayEditGeneration &+= 1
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
        delayEditGeneration &+= 1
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
        if let data = defaults.data(forKey: PrefKeys.localOutput),
           let output = try? JSONDecoder().decode(LocalOutputSelection.self, from: data), !output.uid.isEmpty {
            localOutput = output
        }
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

    private func calibrationContext() -> CalibrationProfileContext? {
        guard isAirPlayRouteReady, let target = selectedTargetHomePod, target.id == confirmedTargetID,
              bonjourBrowser.currentDevices.contains(where: { $0.id == target.id && $0.isHomePod }),
              let hp = homepodDevices.first(where: { $0.uid == selectedHomePodUID && $0.isAlive }),
              let local = localDevices.first(where: { $0.uid == selectedLocalUID && $0.isAlive }) else { return nil }
        return CalibrationProfileContext(receiverIdentity: target.id, mode: mode, homepod: hp, local: local)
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
        if recomputeDelay ?? (!isRunning && !isStarting) { recomputeAutoDelay() }
        checkCurrentReceiver(userConfirmed: false)
        return true
    }

    private func applyDevices(_ snap: HALSnapshot) {
        homepodDevices = snap.devices.filter { $0.transportRaw == kAudioDeviceTransportTypeAirPlay && $0.isAlive && $0.outputChannels > 0 }
        localDevices = snap.devices.filter {
            $0.transportRaw != kAudioDeviceTransportTypeAirPlay && $0.isAlive && $0.outputChannels > 0
                && $0.isHidden != true && !$0.uid.isEmpty && !$0.uid.hasPrefix("com.airsync.")
        }

        let output = snap.devices.first { $0.objectID == snap.defaultOutputDeviceID }
        defaultOutputUID = output?.uid ?? ""
        defaultOutputName = output?.name ?? ""
        updateRouteReadiness()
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
        } else if isRunning && canIncludeSpeakers && localOutput.includeSpeakers {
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

    func setSyncVolumes(_ enabled: Bool) {
        guard !controlsBusy else { return }
        syncVolumes = enabled
        defaults.set(enabled, forKey: localOutput.preferenceKey(PrefKeys.followSystemVolume))
        if isRunning {
            engine.setFollowSystemVolume(enabled)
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
        guard !controlsBusy, !isMacOnlyPassthrough, homepodVolumeAvailable && macVolumeAvailable else { return }
        let target = homepodVolume
        macVolume = target
        masterVolume = target
        volumeBalanceOffset = 0.0
        defaults.set(0.0, forKey: localOutput.preferenceKey(PrefKeys.volumeBalanceOffset))
        if isRunning {
            engine.alignVolumesEqual()
        } else {
            systemVolumeController.alignEqual()
        }
        appendLog(fmt(.volumesAlignedLogFormat, target * 100))
    }

    // MARK: - Optional built-in speaker alongside the selected local output

    private var enginesStoppedCleanly: Bool { engine.didCleanlyStop && speakers.didCleanlyStop }

    private func stopEngines(completion: @escaping @Sendable () -> Void) {
        let group = DispatchGroup()
        group.enter()
        stopAdditionalSpeakers { group.leave() }
        group.enter()
        engine.stopAsync { group.leave() }
        group.notify(queue: .main, execute: completion)
    }

    private func stopAdditionalSpeakers(completion: (@Sendable () -> Void)? = nil) {
        guard speakerSession || completion != nil else { return }
        speakerGeneration &+= 1
        speakerSession = false
        additionalVolume = nil
        speakers.stopAsync(completion: completion)
    }

    private func startAdditionalSpeakersIfNeeded() {
        guard usesAdditionalSpeakers, !speakerSession, isRunning, !systemSleeping,
              isAirPlayRouteReady, confirmedRouteRevision == routeRevision.load(ordering: .acquiring),
              let primary = activeAirPlayOutput, localDevice != nil else { return }
        guard let mac = localDevices.first(where: { $0.uid == LocalOutputSelection.speakers }) else {
            lastError = tr(.noLocalSpeakerError)
            return
        }
        // A separate unmuted tap lets each local clock have its own ASRC and delay.
        // This bridge never owns default-output fallback, receiver mute or calibration.
        let delay = DualOutputEngine.computeAutoAlignment(mode: .p1DecoupledRing, homepod: primary, local: mac)
        let config = DualOutputConfig(mode: .p1DecoupledRing, homepodUID: primary.uid,
            localUID: mac.uid, initialDelayMs: delay.baseDelayMs, followSystemVolume: false,
            restoreLocalHardwareOnStop: false)
        speakerGeneration &+= 1
        let generation = speakerGeneration
        speakerSession = true
        speakers.onVolumeChanged = { [weak self] volume in
            Task { @MainActor in
                guard let self, self.speakerGeneration == generation else { return }
                self.additionalVolume = volume
            }
        }
        speakers.onStateChanged = { [weak self] state in
            Task { @MainActor in
                guard let self, self.speakerGeneration == generation else { return }
                switch state {
                case .error(let message):
                    self.additionalSpeakerFailure(message)
                case .waitingForLocalOutput, .fallbackLocalOnly, .idle:
                    self.stopAdditionalSpeakers()
                default: break
                }
            }
        }
        speakers.startAsync(config: config) { [weak self] result in
            Task { @MainActor in
                guard let self, self.speakerGeneration == generation else { return }
                switch result {
                case .success:
                    guard self.confirmedRouteRevision == self.routeRevision.load(ordering: .acquiring),
                          self.isRunning, self.usesAdditionalSpeakers else {
                        self.stopAdditionalSpeakers()
                        return
                    }
                    self.additionalVolume = self.speakers.currentVolumeSnapshot()
                    self.appendLog(String(format: "Additional Mac speakers active, HAL delay %.2f ms", delay.baseDelayMs))
                case .failure(let error):
                    self.additionalSpeakerFailure(String(describing: error))
                }
            }
        }
    }

    private func additionalSpeakerFailure(_ message: String) {
        stopAdditionalSpeakers()
        lastError = "Mac — " + message
        appendLog("Additional Mac output failed: " + message)
    }

    func setAdditionalVolume(_ value: Double) {
        guard speakerSession, !controlsBusy, value.isFinite else { return }
        speakers.setLocalHardwareVolume(Float(value))
    }

    func toggleAdditionalMute() {
        guard speakerSession, !controlsBusy, let volume = additionalVolume else { return }
        speakers.setLocalHardwareMuted(!volume.localMuted)
    }

    // MARK: - Mode, Delay & Calibration

    private func loadLocalVolumePreferences() {
        let syncKey = localOutput.preferenceKey(PrefKeys.followSystemVolume)
        syncVolumes = defaults.object(forKey: syncKey) == nil ? usingMacSpeakers : defaults.bool(forKey: syncKey)
        volumeBalanceOffset = max(-1, min(1, defaults.double(forKey: localOutput.preferenceKey(PrefKeys.volumeBalanceOffset))))
    }

    func selectLocalOutput(_ uid: String) {
        guard canChangeLocalOutput, uid != selectedLocalUID,
              let device = localDevices.first(where: { $0.uid == uid }) else { return }
        localOutput = LocalOutputSelection(uid: uid, name: device.name)
        loadLocalVolumePreferences()
        hasSavedCalibration = false
        manualTrimMs = 0
        applyLocalSelection()
    }

    func setIncludeSpeakers(_ enabled: Bool) {
        guard canChangeLocalOutput, canIncludeSpeakers else { return }
        localOutput.includeSpeakers = enabled
        applyLocalSelection()
    }

    private func applyLocalSelection() {
        if let data = try? JSONEncoder().encode(localOutput) { defaults.set(data, forKey: PrefKeys.localOutput) }
        if isRunning {
            restartPlayback(requestedListeningMode)
        } else {
            if pendingAutoTakeoverMode == nil { advanceOperation() }
            refreshDevices(recomputeDelay: true)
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

    func reapplyAutoHALDelay() async {
        guard !controlsBusy, !systemSleeping, !isCalibrating, !isMacOnlyPassthrough else { return }
        let generation = operationGeneration
        isResettingAlignment = true
        let refreshed = await refreshDevicesNow(recomputeDelay: false)
        guard generation == operationGeneration else { return }
        isResettingAlignment = false
        guard refreshed, !controlsBusy, !isCalibrating, !systemSleeping, !isMacOnlyPassthrough else { return }
        let context = calibrationContext()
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
        delayEditGeneration &+= 1
        engine.applyAutoHALDelay { [weak self, store = calibrationProfiles] applied in
            // Revoke older persistence receipts before the UI can start another measurement.
            if applied != nil, let context { store.invalidate(context) }
            Task { @MainActor in
                guard let self, self.operationGeneration == generation else { return }
                self.isResettingAlignment = false
                guard let applied else { self.lastError = self.tr(.autoHALUnavailable); return }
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
        calibrationStatus = status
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
                    self.startAdditionalSpeakersIfNeeded()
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
        guard isRunning, !controlsBusy, !isMacOnlyPassthrough, !usesAdditionalSpeakers, engineState.canRequestAcousticCalibration else { return }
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

    func applyTrim(_ value: Double) {
        guard value.isFinite, canAdjustDelay, let range = realizableTrimRange else { return }
        let context = calibrationContext()
        let bounded = max(range.lowerBound, min(range.upperBound, value))
        delayEditGeneration &+= 1
        let editID = delayEditGeneration
        let generation = operationGeneration
        let profileRevision = context.map { calibrationProfiles.revision(for: $0) }
        let routeAtStart = confirmedRouteRevision
        if isRunning {
            engine.setManualTrimMs(bounded) { [weak self] applied in
                Task { @MainActor in
                    guard let self, let applied, self.operationGeneration == generation,
                          self.delayEditGeneration == editID, self.isRunning,
                          self.isAirPlayRouteReady, self.confirmedRouteRevision == routeAtStart,
                          self.calibrationContext() == context else { return }
                    if let context, let profileRevision, !self.calibrationProfiles.saveManualTrim(applied, for: context,
                                                                  expectedRevision: profileRevision) { return }
                    self.manualTrimMs = applied
                }
            }
        } else {
            if let context, let profileRevision, calibrationProfiles.saveManualTrim(bounded, for: context, expectedRevision: profileRevision) {
                manualTrimMs = bounded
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
                if self.speakerSession, case .error(let reason) = self.speakers.currentState {
                    self.additionalSpeakerFailure(reason)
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
                self.stopAdditionalSpeakers()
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

                    Text(vm.tr(
                        vm.followsCurrentAirPlay ? .followingSystemAirPlay : vm.activeListeningMode == .macOnlyPassthrough
                            ? .triModeMacOnlyHint
                            : (vm.activeListeningMode == .dualSync ? .triModeDualHint : .triModeHomePodHint)
                    ))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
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

            // 2. System Volume Mixer Card (Synced Master + Independent HomePod & Mac)
            VStack(alignment: .leading, spacing: 6) {
                Text(vm.tr(.systemVolumeTitle))
                    .font(.caption.weight(.semibold))
                if !vm.isMacOnlyPassthrough {
                    HStack(spacing: 6) {
                        Spacer()
                        if vm.hasVolumeImbalance {
                            Button(vm.tr(.alignVolumesButton)) {
                                vm.alignVolumesEqual()
                            }
                            .controlSize(.mini)
                            .help(vm.tr(.alignVolumesHelp))
                        }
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
                        .frame(width: 152)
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

                volumeSliderRow(
                    icon: vm.macMuted ? "speaker.slash.fill" : (vm.usingMacSpeakers ? "laptopcomputer" : "headphones"),
                    isMuted: vm.macMuted,
                    label: vm.localName,
                    value: Binding(
                        get: { vm.macVolume },
                        set: { vm.setMacVolume($0) }
                    ),
                    enabled: !vm.controlsBusy && vm.macVolumeAvailable,
                    unavailableText: vm.tr(.volumeDisconnectedLabel),
                    onEditingChanged: { vm.setSliderDragging("mac", isEditing: $0) },
                    onToggleMute: { vm.toggleMacMute() }
                )

                if let volume = vm.additionalVolume {
                    volumeSliderRow(
                        icon: volume.localMuted ? "speaker.slash.fill" : "laptopcomputer",
                        isMuted: volume.localMuted,
                        label: vm.tr(.volumeMacLabel),
                        value: Binding(get: { Double(volume.localVolume) }, set: { vm.setAdditionalVolume($0) }),
                        enabled: !vm.controlsBusy && volume.localAvailable,
                        unavailableText: vm.tr(.volumeDisconnectedLabel),
                        onEditingChanged: { _ in },
                        onToggleMute: { vm.toggleAdditionalMute() }
                    )
                }

                if !vm.isMacOnlyPassthrough {
                    Text(vm.tr(vm.syncVolumes ? .volumeSyncedHint : .volumeIndependentHint))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .padding(8)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))

            // 3. Devices & Routing Mode
            VStack(alignment: .leading, spacing: 6) {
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
                    .disabled(vm.isRunning || vm.controlsBusy)
                }

                HStack {
                    Text(vm.tr(.localOutputLabel))
                        .font(.caption)
                        .frame(width: 72, alignment: .leading)
                    Picker(vm.tr(.localOutputLabel), selection: Binding(
                        get: { vm.selectedLocalUID }, set: { vm.selectLocalOutput($0) }
                    )) {
                        if vm.localDevice == nil {
                            Text("\(vm.localName) · \(vm.tr(.volumeDisconnectedLabel))").tag(vm.selectedLocalUID)
                        }
                        ForEach(vm.localDevices, id: \.uid) { device in
                            let repeated = vm.localDevices.filter { $0.name == device.name }.count > 1
                            Text(repeated ? "\(device.name) · \(device.objectID)" : device.name).tag(device.uid)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .disabled(!vm.canChangeLocalOutput)
                }

                if vm.localDevice == nil {
                    Text(vm.fmt(.localUnavailableFormat, vm.localName))
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                if vm.canIncludeSpeakers {
                    Toggle(vm.tr(.includeMacSpeakers), isOn: Binding(
                        get: { vm.localOutput.includeSpeakers }, set: { vm.setIncludeSpeakers($0) }
                    ))
                    .controlSize(.small)
                    .disabled(!vm.canChangeLocalOutput)
                    if vm.localOutput.includeSpeakers {
                        Text(vm.tr(.additionalSpeakerHint))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Text(vm.tr(.syncRouteLabel))
                        .font(.caption)
                        .frame(width: 72, alignment: .leading)
                    Picker("", selection: $vm.mode) {
                        Text(vm.tr(.routeP1Ring)).tag(RoutingMode.p1DecoupledRing)
                        Text(vm.tr(.routeP1Single)).tag(RoutingMode.p1SingleAggregate)
                        Text(vm.tr(.routeP2Muted)).tag(RoutingMode.p2MutedFanOut)
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .disabled(vm.isRunning || vm.controlsBusy)
                    .onChange(of: vm.mode) { _, _ in vm.onModeChanged() }
                }
            }

            // 4. Delay Alignment & Acoustic Calibration
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(vm.fmt(.localDelayFormat, vm.baseDelayMs + vm.manualTrimMs, vm.manualTrimMs))
                        .font(.caption.monospacedDigit())
                    Spacer()
                    Button(vm.tr(vm.hasSavedCalibration ? .resetHALButton : .autoHALButton)) {
                        Task { await vm.reapplyAutoHALDelay() }
                    }
                    .controlSize(.mini)
                    .disabled(vm.isCalibrating || vm.controlsBusy || !vm.isAirPlayRouteReady
                              || vm.isMacOnlyPassthrough || (vm.isRunning && vm.engineState != .active))
                    .help(vm.tr(.autoHALTooltip))
                    Button(vm.tr(vm.isCalibrating ? .cancelCalibrateButton : .micCalibrateButton)) {
                        Task { await vm.runAcousticCalibration() }
                    }
                    .controlSize(.mini)
                    .disabled(!vm.isCalibrating && (!vm.isRunning || vm.controlsBusy || !vm.engineState.canRequestAcousticCalibration || vm.usesAdditionalSpeakers || vm.isMacOnlyPassthrough))
                    .help(vm.isCalibrating ? vm.tr(.cancelCalibrateButton) : vm.tr(.calibrationPreparationHint))
                }
                Slider(value: Binding(
                    get: { vm.manualTrimMs },
                    set: { vm.applyTrim($0) }
                ), in: vm.manualTrimRange, step: 0.5)
                .disabled(!vm.canAdjustDelay)
                Text(vm.alignmentSummary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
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

            // 5. Real-Time Telemetry
            if let t = vm.telemetry {
                Divider()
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
                    if t.suspectedTCCDenied {
                        HStack {
                            Text(vm.tr(.tccSilenceWarning))
                                .font(.caption2)
                                .foregroundStyle(.orange)
                            Button(vm.tr(.openSettingsButton)) { vm.openTCCAudioCaptureSettings() }
                                .controlSize(.mini)
                        }
                    }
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

                Button(vm.tr(.refreshButton)) { vm.refreshReceiver() }
                Spacer()
                Button(vm.tr(.safeQuitButton)) { vm.safeQuit() }
            }

            if !vm.logs.isEmpty {
                DisclosureGroup(vm.fmt(.diagnosticLogsFormat, vm.logs.count)) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(vm.logs) { entry in
                                Text(entry.text)
                                    .font(.system(size: 9, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .frame(height: 85)
                }
                .font(.caption)
            }
        }
        .padding(12)
        .frame(width: 400)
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

            Text(label)
                .help(label)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 58, alignment: .leading)
                .foregroundStyle(enabled ? .primary : .secondary)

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
