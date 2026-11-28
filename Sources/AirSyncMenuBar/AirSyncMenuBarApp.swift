import AirSyncCore
import AppKit
import CoreAudio
import ServiceManagement
import SwiftUI

struct LogEntry: Identifiable {
    let id = UUID()
    let text: String
}

private enum PrefKeys {
    static let mode = "airsync.mode"
    static let manualTrimMs = "airsync.manualTrimMs"
    static let localGain = "airsync.localGain"
    static let followSystemVolume = "airsync.followSystemVolume"
    static let volumeBalanceOffset = "airsync.volumeBalanceOffset"
    static let preferredHomePodName = "airsync.preferredHomePodName"
    static let language = "airsync.language"
    static let preferAccessibilityAutoSwitch = "airsync.preferAccessibilityAutoSwitch"
    static func calibratedHALOffset(for mode: RoutingMode) -> String {
        "airsync.calibratedHALOffsetMs.\(mode.rawValue)"
    }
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

    // Devices & Route Switching (Scheme A tri-mode + Scheme B auto-takeover + retained Accessibility option)
    @Published var homepodDevices: [HALDeviceInfo] = []
    @Published var localDevices: [HALDeviceInfo] = []
    @Published var bonjourHomePods: [BonjourAirPlayDevice] = []
    @Published var selectedHomePodUID: String = ""
    @Published var selectedLocalUID: String = "BuiltInSpeakerDevice"
    @Published var selectedTargetHomePodName: String = ""
    @Published var defaultOutputUID: String = ""
    @Published var defaultOutputName: String = ""
    @Published var isHomePodDefaultOutput: Bool = false
    @Published var isSwitchingOutput: Bool = false
    @Published var pendingAutoTakeoverMode: OutputListeningMode?
    @Published var preferAccessibilityAutoSwitch: Bool = false
    @Published var routeStatusMessage: String?
    @Published var needsAccessibilityPrompt: Bool = false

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
    @Published var lastError: String?

    private let defaults = UserDefaults.standard
    private let engine = DualOutputEngine()
    private let bonjourBrowser = AirPlayBonjourBrowser()
    private let systemVolumeController = SystemVolumeController()
    nonisolated(unsafe) private var idleHALMonitor: HALMonitor?

    private let logDateFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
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

    var preferredHomePodDisplayName: String {
        if !selectedTargetHomePodName.isEmpty {
            return selectedTargetHomePodName
        }
        if let firstBonjour = bonjourHomePods.first {
            return firstBonjour.name
        }
        if let firstHAL = homepodDevices.first {
            return firstHAL.name
        }
        return "HomePod"
    }

    var isLocalDefaultOutput: Bool {
        !selectedLocalUID.isEmpty && defaultOutputUID == selectedLocalUID
    }

    var hasMountedHomePod: Bool {
        !homepodDevices.isEmpty
    }

    /// Active tri-mode selection when HomePod is mounted in HAL.
    var activeListeningMode: OutputListeningMode {
        if isRunning || isStarting {
            return isMacOnlyPassthrough ? .macOnlyPassthrough : .dualSync
        }
        return .homePodOnly
    }

    func displayName(for listeningMode: OutputListeningMode) -> String {
        switch listeningMode {
        case .macOnlyPassthrough: return tr(.modeMacOnly)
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
        if isHomePodDefaultOutput {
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
        loadPreferences()
        statusText = formatState(.idle)
        alignmentSummary = tr(.defaultAlignmentSummary)

        engine.onLog = { [weak self] msg in
            Task { @MainActor in
                self?.appendLog(msg)
            }
        }
        engine.onStateChanged = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                self.engineState = state
                self.statusText = (state == .active && self.isMacOnlyPassthrough)
                    ? self.tr(.stateMacOnlyPassthrough)
                    : self.formatState(state)
                if state != .calibrating && self.isCalibrating {
                    self.isCalibrating = false
                }
            }
        }
        engine.onBaseDelayChanged = { [weak self] newBaseMs, reason in
            Task { @MainActor in
                guard let self else { return }
                self.baseDelayMs = newBaseMs
                self.alignmentSummary = self.fmt(.baseDelayUpdatedSummaryFormat, reason, newBaseMs, newBaseMs + self.manualTrimMs)
            }
        }
        engine.onVolumeChanged = { [weak self] snap in
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                self.applyVolumeSnapshot(snap)
            }
        }

        systemVolumeController.onSnapshotChanged = { [weak self] snap in
            Task { @MainActor in
                guard let self, !self.isRunning else { return }
                self.applyVolumeSnapshot(snap)
            }
        }

        bonjourBrowser.onDevicesChanged = { [weak self] devices in
            Task { @MainActor in
                guard let self else { return }
                self.bonjourHomePods = devices
                if self.selectedTargetHomePodName.isEmpty ||
                    (!devices.isEmpty && !devices.contains(where: { $0.name == self.selectedTargetHomePodName })) {
                    if let first = devices.first {
                        self.selectedTargetHomePodName = first.name
                        self.defaults.set(first.name, forKey: PrefKeys.preferredHomePodName)
                    }
                }
            }
        }
        bonjourBrowser.start()

        let halMon = HALMonitor { [weak self] event in
            if event.source.hasPrefix("System:") {
                Task { @MainActor in
                    self?.scheduleHALRefresh()
                }
            }
        }
        halMon.start(watchDeviceIDs: [])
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
        case .active: return tr(.stateActive)
        case .calibrating: return tr(.stateCalibrating)
        case .homepodDisconnected: return tr(.stateHomePodDisconnected)
        case .fallbackLocalOnly: return tr(.stateFallbackLocalOnly)
        case .reconnecting: return tr(.stateReconnecting)
        case .sleeping: return tr(.stateSleeping)
        case .tccDenied: return tr(.stateTCCDenied)
        case .error(let msg): return fmt(.stateErrorFormat, msg)
        }
    }

    deinit {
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
        if defaults.object(forKey: PrefKeys.manualTrimMs) != nil {
            manualTrimMs = max(-50.0, min(50.0, defaults.double(forKey: PrefKeys.manualTrimMs)))
        }
        if defaults.object(forKey: PrefKeys.localGain) != nil {
            localGain = max(0.0, min(1.5, defaults.double(forKey: PrefKeys.localGain)))
        }
        if defaults.object(forKey: PrefKeys.followSystemVolume) != nil {
            syncVolumes = defaults.bool(forKey: PrefKeys.followSystemVolume)
        }
        if defaults.object(forKey: PrefKeys.volumeBalanceOffset) != nil {
            volumeBalanceOffset = max(-1.0, min(1.0, defaults.double(forKey: PrefKeys.volumeBalanceOffset)))
        }
        if let savedName = defaults.string(forKey: PrefKeys.preferredHomePodName), !savedName.isEmpty {
            selectedTargetHomePodName = savedName
        }
        if defaults.object(forKey: PrefKeys.preferAccessibilityAutoSwitch) != nil {
            preferAccessibilityAutoSwitch = defaults.bool(forKey: PrefKeys.preferAccessibilityAutoSwitch)
        }
    }

    func setPreferAccessibilityAutoSwitch(_ enabled: Bool) {
        preferAccessibilityAutoSwitch = enabled
        defaults.set(enabled, forKey: PrefKeys.preferAccessibilityAutoSwitch)
    }

    func setLanguage(_ selection: AppLanguage) {
        appLanguage = selection
        defaults.set(selection.rawValue, forKey: PrefKeys.language)
        L10n.language = selection
        resolvedLanguage = L10n.resolved
        statusText = (engineState == .active && isMacOnlyPassthrough)
            ? tr(.stateMacOnlyPassthrough)
            : formatState(engineState)
        if !isRunning && !isStarting {
            recomputeAutoDelay(clearSavedCalibration: false)
        }
    }

    private func savedCalibratedOffset(for routeMode: RoutingMode) -> Double? {
        let key = PrefKeys.calibratedHALOffset(for: routeMode)
        guard defaults.object(forKey: key) != nil else { return nil }
        let val = defaults.double(forKey: key)
        return val.isFinite ? val : nil
    }

    private func saveCalibratedOffset(_ offsetMs: Double?, for routeMode: RoutingMode) {
        let key = PrefKeys.calibratedHALOffset(for: routeMode)
        if let offsetMs, offsetMs.isFinite {
            defaults.set(offsetMs, forKey: key)
            hasSavedCalibration = true
        } else {
            defaults.removeObject(forKey: key)
            hasSavedCalibration = false
        }
    }

    func appendLog(_ msg: String) {
        let ts = logDateFormatter.string(from: Date())
        logs.append(LogEntry(text: "[\(ts)] \(msg)"))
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
        halRefreshWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.refreshDevices(recomputeDelay: nil)
            }
        }
        halRefreshWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: item)
    }

    func refreshDevices(recomputeDelay: Bool? = nil) {
        let snap = HALProber.snapshot(outputsOnly: true)
        homepodDevices = snap.devices.filter { $0.transportRaw == kAudioDeviceTransportTypeAirPlay }
        localDevices = snap.devices.filter { $0.transportRaw != kAudioDeviceTransportTypeAirPlay }

        if let defDev = snap.devices.first(where: { $0.objectID == snap.defaultOutputDeviceID }) {
            defaultOutputUID = defDev.uid
            defaultOutputName = defDev.name
            isHomePodDefaultOutput = (defDev.transportRaw == kAudioDeviceTransportTypeAirPlay)
        } else {
            defaultOutputUID = ""
            defaultOutputName = ""
            isHomePodDefaultOutput = false
        }

        if selectedHomePodUID.isEmpty || !homepodDevices.contains(where: { $0.uid == selectedHomePodUID }) {
            if let defHP = homepodDevices.first(where: { $0.isDefaultOutput }) {
                selectedHomePodUID = defHP.uid
            } else {
                selectedHomePodUID = homepodDevices.first?.uid ?? ""
            }
        }
        if !localDevices.contains(where: { $0.uid == selectedLocalUID }) {
            selectedLocalUID = localDevices.first(where: { $0.uid == "BuiltInSpeakerDevice" })?.uid
                ?? localDevices.first?.uid ?? ""
        }

        reconfigureVolumeController()

        let shouldRecompute = recomputeDelay ?? (!isRunning && !isStarting)
        if shouldRecompute {
            recomputeAutoDelay(clearSavedCalibration: false)
        }

        // Scheme B: Automatic cold-start takeover as soon as HomePod mounts & becomes system Default Output!
        if let targetMode = pendingAutoTakeoverMode, isHomePodDefaultOutput, !selectedHomePodUID.isEmpty {
            pendingAutoTakeoverMode = nil
            routeStatusMessage = fmt(.autoTakeoverCompletedFormat, preferredHomePodDisplayName, displayName(for: targetMode))
            appendLog(routeStatusMessage ?? "")
            selectTriMode(targetMode)
        }
    }

    private func reconfigureVolumeController() {
        let hpID = homepodDevices.first(where: { $0.uid == selectedHomePodUID })?.objectID
        let locID = localDevices.first(where: { $0.uid == selectedLocalUID })?.objectID
        systemVolumeController.configure(
            primaryDeviceID: hpID,
            localDeviceID: locID,
            syncEnabled: syncVolumes,
            balanceOffset: Float32(volumeBalanceOffset),
            isEngineActive: isRunning
        )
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
        defaults.set(volumeBalanceOffset, forKey: PrefKeys.volumeBalanceOffset)
    }

    // MARK: - Speaker Output Switching (Scheme A Tri-Mode + Scheme B Auto-Takeover + Retained Accessibility)

    func selectPreferredHomePodName(_ name: String) {
        selectedTargetHomePodName = name
        defaults.set(name, forKey: PrefKeys.preferredHomePodName)
    }

    /// Scheme A: Seamless zero-disconnect switch across Mac Only / Dual Sync / HomePod Only while HomePod stays mounted.
    func selectTriMode(_ target: OutputListeningMode) {
        guard !isSwitchingOutput else { return }
        lastError = nil
        needsAccessibilityPrompt = false

        // If HomePod is not mounted in CoreAudio HAL yet, route via Scheme B (or retained AX option if user prefers it)
        if homepodDevices.isEmpty {
            if preferAccessibilityAutoSwitch && AirPlayRouteSwitcher.isAccessibilityTrusted(prompt: false) {
                switchSpeakerToHomePod(targetModeAfterSwitch: target)
            } else {
                beginGracefulAutoTakeover(targetMode: target)
            }
            return
        }

        // HomePod IS mounted in HAL: ensure it is Default Output via instant pure CoreAudio HAL (0 ms, no AX!)
        if !isHomePodDefaultOutput {
            if let hpDev = homepodDevices.first(where: { $0.uid == selectedHomePodUID }) ?? homepodDevices.first {
                let st = HALProber.setDefaultOutputDevice(hpDev.objectID)
                if st != noErr {
                    lastError = "\(AirPlayRouteSwitchError.halSetDefaultFailed(st))"
                    return
                }
                refreshDevices(recomputeDelay: false)
            }
        }

        switch target {
        case .homePodOnly:
            pendingAutoTakeoverMode = nil
            if isRunning || isStarting {
                stop()
            } else {
                isMacOnlyPassthrough = false
                statusText = formatState(.idle)
            }
            routeStatusMessage = tr(.triModeHomePodHint)

        case .dualSync:
            pendingAutoTakeoverMode = nil
            if isRunning {
                if isMacOnlyPassthrough {
                    isMacOnlyPassthrough = false
                    statusText = formatState(engineState)
                    routeStatusMessage = tr(.triModeDualHint)
                    engine.setZeroDelayLocalPassthrough(false) { [weak self] snap in
                        Task { @MainActor in
                            self?.telemetry = snap
                        }
                    }
                }
            } else if !isStarting {
                startPipelineDirectly(zeroDelayLocalPassthrough: false)
            }

        case .macOnlyPassthrough:
            pendingAutoTakeoverMode = nil
            if isRunning {
                if !isMacOnlyPassthrough {
                    isMacOnlyPassthrough = true
                    statusText = tr(.stateMacOnlyPassthrough)
                    routeStatusMessage = tr(.triModeMacOnlyHint)
                    engine.setZeroDelayLocalPassthrough(true) { [weak self] snap in
                        Task { @MainActor in
                            self?.telemetry = snap
                        }
                    }
                }
            } else if !isStarting {
                startPipelineDirectly(zeroDelayLocalPassthrough: true)
            }
        }
    }

    /// Scheme B: Opens macOS Sound Settings without requiring Accessibility permission and passively listens
    /// via CoreAudio HAL so AirSync automatically takes over the instant the user picks HomePod once.
    func beginGracefulAutoTakeover(targetMode: OutputListeningMode = .dualSync) {
        lastError = nil
        needsAccessibilityPrompt = false
        pendingAutoTakeoverMode = targetMode
        let name = preferredHomePodDisplayName
        routeStatusMessage = fmt(.waitingForHomePodTakeoverFormat, name)
        appendLog(routeStatusMessage ?? "")
        openSoundSettings()
    }

    func cancelAutoTakeover() {
        pendingAutoTakeoverMode = nil
        routeStatusMessage = nil
    }

    /// Retained Accessibility one-click auto-switch (also uses instant CoreAudio HAL whenever already mounted).
    func switchSpeakerToHomePod(targetModeAfterSwitch: OutputListeningMode? = nil) {
        guard !isSwitchingOutput else { return }
        lastError = nil
        needsAccessibilityPrompt = false
        pendingAutoTakeoverMode = nil

        let targetName = preferredHomePodDisplayName
        let preferredUID = selectedHomePodUID.isEmpty ? nil : selectedHomePodUID
        isSwitchingOutput = true
        routeStatusMessage = fmt(.switchingToHomePodFormat, targetName)
        appendLog(fmt(.switchingSpeakerLogFormat, targetName))

        Task { [weak self] in
            guard let self else { return }
            let result = await AirPlayRouteSwitcher.switchToHomePod(
                preferredHALUID: preferredUID,
                preferredTargetName: targetName == "HomePod" || targetName == "AirPlay" ? self.bonjourHomePods.first?.name : targetName,
                promptAccessibilityIfNeeded: true,
                onLog: { [weak self] msg in
                    Task { @MainActor in
                        self?.appendLog(msg)
                    }
                }
            )

            self.isSwitchingOutput = false
            self.refreshDevices(recomputeDelay: !self.isRunning && !self.isStarting)

            let finishSuccess: @MainActor (String, String) -> Void = { uid, status in
                self.selectedHomePodUID = uid
                self.routeStatusMessage = status
                if let targetMode = targetModeAfterSwitch {
                    self.selectTriMode(targetMode)
                }
            }

            switch result {
            case .alreadyActive(let uid):
                finishSuccess(uid, self.fmt(.routeAlreadyActiveFormat, self.preferredHomePodDisplayName))
            case .switchedViaHAL(let uid):
                finishSuccess(uid, self.fmt(.routeSwitchedViaHALFormat, self.preferredHomePodDisplayName))
            case .switchedViaControlCenter(let uid, let name):
                finishSuccess(uid, self.fmt(.routeSwitchedViaControlCenterFormat, name))
            case .switchedViaSystemSettings(let uid, let name):
                finishSuccess(uid, self.fmt(.routeSwitchedViaSystemSettingsFormat, name))
            case .needsAccessibilityPermission(let name):
                self.needsAccessibilityPrompt = true
                self.routeStatusMessage = nil
                self.lastError = self.fmt(.routeNeedsAccessibilityFormat, name)
            case .failed(let msg):
                self.routeStatusMessage = nil
                self.lastError = msg
            }
        }
    }

    func switchSpeakerToLocal() {
        guard !isSwitchingOutput else { return }
        lastError = nil
        needsAccessibilityPrompt = false
        pendingAutoTakeoverMode = nil
        let localUID = selectedLocalUID
        guard !localUID.isEmpty else {
            lastError = tr(.noLocalSpeakerError)
            return
        }

        let performSwitch: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            switch AirPlayRouteSwitcher.switchToLocalOutput(uid: localUID) {
            case .success:
                self.refreshDevices(recomputeDelay: false)
                self.routeStatusMessage = self.fmt(.routeSwitchedToMacFormat, self.defaultOutputName)
                self.appendLog(self.fmt(.switchedToLocalLogFormat, localUID))
            case .failure(let err):
                self.lastError = "\(err)"
            }
        }

        if isRunning || isStarting {
            appendLog(tr(.stopBeforeSwitchLocalLog))
            pollTimer?.invalidate()
            pollTimer = nil
            isRunning = false
            isStarting = false
            isCalibrating = false
            isMacOnlyPassthrough = false
            calibrationStatus = nil
            telemetry = nil
            statusText = tr(.statusSwitchingToMac)
            engine.stopAsync { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.engineState = .idle
                    self.statusText = self.formatState(.idle)
                    performSwitch()
                }
            }
        } else {
            performSwitch()
        }
    }

    // MARK: - System Volume Controls (Synced & Independent)

    func setSyncVolumes(_ enabled: Bool) {
        syncVolumes = enabled
        defaults.set(enabled, forKey: PrefKeys.followSystemVolume)
        if isRunning {
            engine.setFollowSystemVolume(enabled)
        }
        systemVolumeController.setSyncEnabled(enabled)
        appendLog(tr(enabled ? .volumeModeSyncedLog : .volumeModeIndependentLog))
    }

    func setMasterVolume(_ value: Double) {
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
        guard homepodVolumeAvailable else { return }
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
        guard homepodVolumeAvailable else { return }
        let nextMuted = !homepodMuted
        homepodMuted = nextMuted
        if isRunning {
            engine.setHomePodMuted(nextMuted)
        } else {
            systemVolumeController.setPrimaryMute(nextMuted)
        }
    }

    func setMacVolume(_ value: Double) {
        guard macVolumeAvailable else { return }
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
        guard macVolumeAvailable else { return }
        let nextMuted = !macMuted
        macMuted = nextMuted
        if isRunning {
            engine.setLocalHardwareMuted(nextMuted)
        } else {
            systemVolumeController.setLocalMute(nextMuted)
        }
    }

    func alignVolumesEqual() {
        guard homepodVolumeAvailable && macVolumeAvailable else { return }
        let target = homepodVolume
        macVolume = target
        masterVolume = target
        volumeBalanceOffset = 0.0
        defaults.set(0.0, forKey: PrefKeys.volumeBalanceOffset)
        if isRunning {
            engine.alignVolumesEqual()
        } else {
            systemVolumeController.alignEqual()
        }
        appendLog(fmt(.volumesAlignedLogFormat, target * 100))
    }

    // MARK: - Mode, Delay & Calibration

    func onModeChanged() {
        defaults.set(mode.rawValue, forKey: PrefKeys.mode)
        recomputeAutoDelay(clearSavedCalibration: false)
    }

    func recomputeAutoDelay(clearSavedCalibration: Bool = false) {
        if clearSavedCalibration {
            saveCalibratedOffset(nil, for: mode)
            calibrationStatus = nil
        }
        let savedOffset = savedCalibratedOffset(for: mode)
        hasSavedCalibration = (savedOffset != nil)

        guard let hp = homepodDevices.first(where: { $0.uid == selectedHomePodUID }),
              let loc = localDevices.first(where: { $0.uid == selectedLocalUID }) else {
            if let discovered = bonjourHomePods.first {
                alignmentSummary = fmt(.bonjourDiscoveredSummaryFormat, discovered.name)
            } else {
                alignmentSummary = tr(.noDeviceSummary)
            }
            return
        }
        let (plan, autoBase) = DualOutputEngine.computeAutoAlignment(
            mode: mode,
            homepod: hp,
            local: loc,
            manualTrimMs: manualTrimMs
        )
        if let savedOffset {
            let combined = autoBase + savedOffset
            baseDelayMs = (mode == .p2MutedFanOut)
                ? max(-3000.0, min(3000.0, combined))
                : max(min(0.0, -manualTrimMs), min(3000.0, combined))
            alignmentSummary = fmt(.savedCalibrationSummaryFormat, autoBase, savedOffset, baseDelayMs)
        } else {
            baseDelayMs = autoBase
            alignmentSummary = plan.explanation
        }
        if isRunning {
            engine.setDelayMs(baseDelayMs)
        }
    }

    /// Re-probes live CoreAudio HAL latency properties, clears any saved calibration and manual trim,
    /// recalculates the automatic HAL alignment delay, and immediately applies it.
    func reapplyAutoHALDelay() {
        guard !isCalibrating, !isStarting else { return }
        lastError = nil

        // Always take a fresh HAL snapshot so dynamic AirPlay streamLatency / buffer / SR changes are reflected.
        refreshDevices(recomputeDelay: false)

        // Reset saved acoustic calibration and manual fine trim so effective delay snaps to fresh Auto HAL.
        saveCalibratedOffset(nil, for: mode)
        manualTrimMs = 0.0
        defaults.set(0.0, forKey: PrefKeys.manualTrimMs)

        guard let hp = homepodDevices.first(where: { $0.uid == selectedHomePodUID }),
              let loc = localDevices.first(where: { $0.uid == selectedLocalUID }) else {
            calibrationStatus = nil
            if let discovered = bonjourHomePods.first {
                alignmentSummary = fmt(.bonjourDiscoveredSummaryFormat, discovered.name)
            } else {
                alignmentSummary = tr(.noDeviceSummary)
            }
            appendLog(alignmentSummary)
            return
        }

        let (plan, autoBase) = DualOutputEngine.computeAutoAlignment(
            mode: mode,
            homepod: hp,
            local: loc,
            manualTrimMs: 0.0
        )
        baseDelayMs = autoBase
        alignmentSummary = plan.explanation

        let hpStreamLat = hp.primaryOutputStreamLatency ?? 0
        let timeStr = shortTimeFormatter.string(from: Date())
        let statusMsg = fmt(
            .autoHALAppliedFormat,
            autoBase,
            hpStreamLat,
            hp.streamLatencyMs,
            timeStr
        )
        calibrationStatus = statusMsg
        appendLog(statusMsg)

        if isRunning {
            engine.applyAutoHALDelay(
                autoBase,
                resetManualTrim: true,
                homepodStreamLatencyFrames: hp.primaryOutputStreamLatency,
                homepodSampleRate: hp.nominalSampleRate
            ) { [weak self] snap in
                Task { @MainActor in
                    self?.telemetry = snap
                }
            }
        }
    }

    func toggleStartStop() {
        if isRunning || isStarting {
            stop()
        } else {
            start()
        }
    }

    func start() {
        refreshDevices(recomputeDelay: true)
        if !isHomePodDefaultOutput || selectedHomePodUID.isEmpty {
            if !homepodDevices.isEmpty {
                // Already mounted in HAL -> instant CoreAudio switch + start
                selectTriMode(.dualSync)
            } else if preferAccessibilityAutoSwitch {
                switchSpeakerToHomePod(targetModeAfterSwitch: .dualSync)
            } else {
                beginGracefulAutoTakeover(targetMode: .dualSync)
            }
            return
        }
        startPipelineDirectly(zeroDelayLocalPassthrough: false)
    }

    private func startPipelineDirectly(zeroDelayLocalPassthrough: Bool = false) {
        refreshDevices(recomputeDelay: true)
        guard !selectedHomePodUID.isEmpty, !selectedLocalUID.isEmpty else {
            lastError = tr(.noHomePodOrLocalError)
            return
        }
        lastError = nil
        calibrationStatus = nil
        needsAccessibilityPrompt = false
        pendingAutoTakeoverMode = nil
        isMacOnlyPassthrough = zeroDelayLocalPassthrough
        isStarting = true
        statusText = tr(.statusStartingWithTCCPrompt)

        let savedOffset = savedCalibratedOffset(for: mode)
        let cfg = DualOutputConfig(
            mode: mode,
            homepodUID: selectedHomePodUID,
            localUID: selectedLocalUID,
            initialDelayMs: baseDelayMs,
            manualTrimMs: manualTrimMs,
            initialCalibratedHALOffsetMs: savedOffset,
            localGain: Float(localGain),
            localMuted: zeroDelayLocalPassthrough ? false : macMuted,
            followSystemVolume: syncVolumes,
            initialLocalVolumeOffset: Float(volumeBalanceOffset),
            restoreLocalHardwareOnStop: false,
            zeroDelayLocalPassthrough: zeroDelayLocalPassthrough
        )

        engine.startAsync(config: cfg) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.isStarting = false
                switch result {
                case .success:
                    self.isRunning = true
                    self.statusText = self.isMacOnlyPassthrough
                        ? self.tr(.stateMacOnlyPassthrough)
                        : self.formatState(self.engineState)
                    self.routeStatusMessage = self.isMacOnlyPassthrough
                        ? self.tr(.triModeMacOnlyHint)
                        : self.tr(.triModeDualHint)
                    self.reconfigureVolumeController()
                    self.startPolling()
                case .failure(let err):
                    self.isRunning = false
                    self.isMacOnlyPassthrough = false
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
        engine.stopAsync { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.engineState = .idle
                self.statusText = self.formatState(.idle)
                self.reconfigureVolumeController()
            }
        }
    }

    func runAcousticCalibration() {
        if isCalibrating {
            engine.cancelAcousticCalibration()
            calibrationStatus = tr(.calibrationCancelling)
            return
        }
        guard isRunning, !isStarting else {
            lastError = tr(.calibrationRequiresRunning)
            return
        }
        lastError = nil
        isCalibrating = true
        calibrationStatus = tr(.calibrationRunning)

        let activeMode = mode
        engine.runInteractiveAcousticCalibration(amplitude: 0.30) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.isCalibrating = false
                switch result {
                case .success(let res):
                    self.baseDelayMs = res.newBaseDelayMs
                    if let offset = self.engine.currentCalibratedHALOffsetMs {
                        self.saveCalibratedOffset(offset, for: activeMode)
                    }
                    self.calibrationStatus = self.fmt(
                        .calibrationCompleteFormat,
                        res.residualErrorMs,
                        res.newBaseDelayMs,
                        res.consistencyErrorMs
                    )
                case .failure(let err):
                    self.calibrationStatus = nil
                    self.lastError = "\(err)"
                }
            }
        }
    }

    func applyTrim(_ value: Double) {
        manualTrimMs = value
        defaults.set(value, forKey: PrefKeys.manualTrimMs)
        engine.setManualTrimMs(value)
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

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func openSoundSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    func safeQuit() {
        pollTimer?.invalidate()
        pollTimer = nil
        isRunning = false
        isStarting = false
        isCalibrating = false
        bonjourBrowser.stop()
        systemVolumeController.stop()
        idleHALMonitor?.stop()
        let sem = DispatchSemaphore(value: 0)
        engine.stopAsync {
            sem.signal()
        }
        DispatchQueue.global(qos: .userInitiated).async {
            _ = sem.wait(timeout: .now() + 0.4)
            DispatchQueue.main.async {
                NSApplication.shared.terminate(nil)
            }
        }
    }

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.telemetry = self?.engine.telemetrySnapshot()
            }
        }
    }

    private func installObservers() {
        let wsNC = NSWorkspace.shared.notificationCenter
        sleepObserver = wsNC.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                self.pollTimer?.invalidate()
                self.pollTimer = nil
                self.appendLog(self.tr(.sleepPauseLog))
                self.engine.handleSystemWillSleep()
            }
        }
        wakeObserver = wsNC.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                self.appendLog(self.tr(.wakeReconnectLog))
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard self.isRunning else { return }
                self.refreshDevices(recomputeDelay: false)
                self.engine.handleSystemDidWake()
                self.startPolling()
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
        case .fallbackLocalOnly, .tccDenied: return .orange
        case .error: return .red
        default: return .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack(spacing: 6) {
                Image(systemName: vm.isRunning ? "hifispeaker.2.fill" : "hifispeaker.2")
                    .foregroundStyle(vm.isRunning ? statusColor : .secondary)
                Text(vm.tr(.appTitle))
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

            // 1. Output Mode & Switcher Card (Scheme A Tri-Mode + Scheme B Auto-Takeover + Retained Accessibility)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(vm.isHomePodDefaultOutput ? Color.green : (vm.pendingAutoTakeoverMode != nil ? Color.blue : Color.secondary.opacity(0.6)))
                        .frame(width: 7, height: 7)
                    Text(vm.fmt(.systemOutputPrefix, vm.activeSystemOutputDescription))
                        .font(.caption)
                        .lineLimit(1)
                    Spacer()
                    if vm.bonjourHomePods.count > 1 {
                        Menu(vm.preferredHomePodDisplayName) {
                            ForEach(vm.bonjourHomePods) { hp in
                                Button(hp.name) {
                                    vm.selectPreferredHomePodName(hp.name)
                                }
                            }
                        }
                        .controlSize(.mini)
                    }
                    if vm.isHomePodDefaultOutput || vm.hasMountedHomePod {
                        Button(vm.tr(.disconnectHomePodButton)) {
                            vm.switchSpeakerToLocal()
                        }
                        .buttonStyle(.link)
                        .font(.caption2)
                        .disabled(vm.isSwitchingOutput)
                        .help(vm.tr(.disconnectHomePodHelp))
                    }
                }

                if vm.isHomePodDefaultOutput {
                    // Scheme A: Instant zero-disconnect 3-way selector while HomePod is Default Output
                    Picker("", selection: Binding(
                        get: { vm.activeListeningMode },
                        set: { vm.selectTriMode($0) }
                    )) {
                        Text(vm.tr(.modeMacOnly)).tag(OutputListeningMode.macOnlyPassthrough)
                        Text(vm.tr(.modeDualSync)).tag(OutputListeningMode.dualSync)
                        Text(vm.tr(.modeHomePodOnly)).tag(OutputListeningMode.homePodOnly)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .disabled(vm.isSwitchingOutput || vm.isStarting)

                    Text(vm.tr(
                        vm.activeListeningMode == .macOnlyPassthrough
                            ? .triModeMacOnlyHint
                            : (vm.activeListeningMode == .dualSync ? .triModeDualHint : .triModeHomePodHint)
                    ))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                } else if vm.hasMountedHomePod {
                    // HomePod is already mounted in CoreAudio HAL -> instant pure CoreAudio switch (0 ms, no AX!)
                    HStack(spacing: 8) {
                        Button {
                            vm.selectTriMode(.dualSync)
                        } label: {
                            Label(vm.tr(.switchAndStartDualOutput), systemImage: "hifispeaker.2.fill")
                                .lineLimit(1)
                                .frame(maxWidth: .infinity)
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .disabled(vm.isSwitchingOutput)

                        Button {
                            vm.selectTriMode(.homePodOnly)
                        } label: {
                            Label(vm.fmt(.switchToTargetFormat, vm.preferredHomePodDisplayName), systemImage: "hifispeaker.fill")
                                .lineLimit(1)
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                        .disabled(vm.isSwitchingOutput)
                    }
                } else {
                    // Scheme B (default): Graceful Sound Settings + Auto-Takeover, plus retained Accessibility quick-switch
                    HStack(spacing: 8) {
                        Button {
                            vm.beginGracefulAutoTakeover(targetMode: .dualSync)
                        } label: {
                            Label(
                                vm.fmt(.connectHomePodAutoTakeoverFormat, vm.preferredHomePodDisplayName),
                                systemImage: "hifispeaker.fill"
                            )
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .disabled(vm.isSwitchingOutput)

                        Button {
                            vm.switchSpeakerToHomePod(targetModeAfterSwitch: .dualSync)
                        } label: {
                            Label(vm.tr(.accessibilityQuickSwitchButton), systemImage: "bolt.fill")
                                .lineLimit(1)
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                        .disabled(vm.isSwitchingOutput)
                    }

                    if vm.pendingAutoTakeoverMode != nil {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                            Text(vm.fmt(.waitingForHomePodTakeoverFormat, vm.preferredHomePodDisplayName))
                                .font(.caption2)
                                .foregroundStyle(.blue)
                                .lineLimit(2)
                            Spacer()
                            Button(vm.tr(.cancelWaitingButton)) {
                                vm.cancelAutoTakeover()
                            }
                            .controlSize(.mini)
                        }
                    }

                    Toggle(vm.tr(.accessibilityAutoSwitchToggle), isOn: Binding(
                        get: { vm.preferAccessibilityAutoSwitch },
                        set: { vm.setPreferAccessibilityAutoSwitch($0) }
                    ))
                    .controlSize(.mini)
                    .font(.caption2)
                }

                if let routeMsg = vm.routeStatusMessage, vm.pendingAutoTakeoverMode == nil, !vm.isHomePodDefaultOutput {
                    Text(routeMsg)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                if vm.needsAccessibilityPrompt {
                    HStack(spacing: 6) {
                        Button(vm.tr(.openAccessibilitySettings)) { vm.openAccessibilitySettings() }
                            .controlSize(.mini)
                        Button(vm.tr(.openSoundSettings)) { vm.openSoundSettings() }
                            .controlSize(.mini)
                    }
                }
            }
            .padding(8)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))

            // 2. System Volume Mixer Card (Synced Master + Independent HomePod & Mac)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(vm.tr(.systemVolumeTitle))
                        .font(.caption.weight(.semibold))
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
                }

                volumeSliderRow(
                    icon: vm.isMasterMuted ? "speaker.slash.fill" : "speaker.wave.3.fill",
                    isMuted: vm.isMasterMuted,
                    label: vm.tr(.volumeMasterLabel),
                    value: Binding(
                        get: { vm.masterVolume },
                        set: { vm.setMasterVolume($0) }
                    ),
                    enabled: vm.homepodVolumeAvailable || vm.macVolumeAvailable,
                    unavailableText: vm.tr(.volumeNoDeviceLabel),
                    onEditingChanged: { vm.setSliderDragging("master", isEditing: $0) },
                    onToggleMute: { vm.toggleMasterMute() }
                )

                volumeSliderRow(
                    icon: vm.homepodMuted ? "speaker.slash.fill" : "hifispeaker.fill",
                    isMuted: vm.homepodMuted,
                    label: vm.preferredHomePodDisplayName,
                    value: Binding(
                        get: { vm.homepodVolume },
                        set: { vm.setHomePodVolume($0) }
                    ),
                    enabled: vm.homepodVolumeAvailable,
                    unavailableText: vm.tr(.volumeDisconnectedLabel),
                    onEditingChanged: { vm.setSliderDragging("homepod", isEditing: $0) },
                    onToggleMute: { vm.toggleHomePodMute() }
                )

                volumeSliderRow(
                    icon: vm.macMuted ? "speaker.slash.fill" : "laptopcomputer",
                    isMuted: vm.macMuted,
                    label: vm.tr(.volumeMacLabel),
                    value: Binding(
                        get: { vm.macVolume },
                        set: { vm.setMacVolume($0) }
                    ),
                    enabled: vm.macVolumeAvailable,
                    unavailableText: vm.tr(.volumeDisconnectedLabel),
                    onEditingChanged: { vm.setSliderDragging("mac", isEditing: $0) },
                    onToggleMute: { vm.toggleMacMute() }
                )

                Text(vm.tr(vm.syncVolumes ? .volumeSyncedHint : .volumeIndependentHint))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .padding(8)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))

            // 3. Devices & Routing Mode
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(vm.tr(.homepodLabel))
                        .font(.caption)
                        .frame(width: 72, alignment: .leading)
                    Picker("", selection: $vm.selectedHomePodUID) {
                        if vm.homepodDevices.isEmpty {
                            Text(vm.bonjourHomePods.first.map { vm.fmt(.bonjourDisconnectedFormat, $0.name) } ?? vm.tr(.notConnected)).tag("")
                        }
                        ForEach(vm.homepodDevices, id: \.uid) { d in
                            let display = (vm.homepodDevices.count == 1 && !vm.preferredHomePodDisplayName.isEmpty && vm.preferredHomePodDisplayName != d.name)
                                ? "\(vm.preferredHomePodDisplayName) · \(d.name)"
                                : d.name
                            Text("\(display) (\(d.primaryOutputStreamLatency ?? 0)f)").tag(d.uid)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .disabled(vm.isRunning || vm.isStarting)
                    .onChange(of: vm.selectedHomePodUID) { _, _ in vm.recomputeAutoDelay(clearSavedCalibration: false) }
                }

                HStack {
                    Text(vm.tr(.localOutputLabel))
                        .font(.caption)
                        .frame(width: 72, alignment: .leading)
                    Picker("", selection: $vm.selectedLocalUID) {
                        ForEach(vm.localDevices, id: \.uid) { d in
                            Text(d.name).tag(d.uid)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .disabled(vm.isRunning || vm.isStarting)
                    .onChange(of: vm.selectedLocalUID) { _, _ in
                        vm.refreshDevices(recomputeDelay: !vm.isRunning && !vm.isStarting)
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
                    .disabled(vm.isRunning || vm.isStarting)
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
                        vm.reapplyAutoHALDelay()
                    }
                    .controlSize(.mini)
                    .disabled(vm.isCalibrating || vm.isStarting)
                    .help(vm.tr(.autoHALTooltip))
                    Button(vm.tr(vm.isCalibrating ? .cancelCalibrateButton : .micCalibrateButton)) {
                        vm.runAcousticCalibration()
                    }
                    .controlSize(.mini)
                    .disabled(!vm.isCalibrating && (!vm.isRunning || vm.isStarting || vm.engineState != .active || vm.isMacOnlyPassthrough))
                }
                Slider(value: Binding(
                    get: { vm.manualTrimMs },
                    set: { vm.applyTrim($0) }
                ), in: -50...50, step: 0.5)
                .disabled(vm.isCalibrating)
                Text(vm.alignmentSummary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if let cal = vm.calibrationStatus {
                    Text(cal)
                        .font(.caption2)
                        .foregroundStyle(vm.isCalibrating ? .blue : .green)
                        .lineLimit(2)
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
                        .lineLimit(3)
                    HStack(spacing: 6) {
                        if err.localizedCaseInsensitiveContains("microphone") || err.contains("麦克风") || err.contains("麥克風") || err.contains("マイク") || err.contains("마이크") {
                            Button(vm.tr(.openMicSettingsButton)) { vm.openTCCMicrophoneSettings() }
                                .controlSize(.mini)
                        }
                        if vm.needsAccessibilityPrompt || err.localizedCaseInsensitiveContains("accessibility") || err.contains("辅助功能") || err.contains("輔助使用") || err.contains("アクセシビリティ") || err.contains("손쉬운 사용") {
                            Button(vm.tr(.openAccessibilitySettings)) { vm.openAccessibilitySettings() }
                                .controlSize(.mini)
                            Button(vm.tr(.openSoundSettings)) { vm.openSoundSettings() }
                                .controlSize(.mini)
                        }
                    }
                }
            }

            Divider()

            HStack {
                Button(
                    vm.isRunning
                        ? vm.tr(.stopDualOutput)
                        : (vm.isStarting
                            ? vm.tr(.cancelStart)
                            : (vm.isHomePodDefaultOutput ? vm.tr(.startDualOutput) : vm.tr(.switchAndStartDualOutput)))
                ) {
                    vm.toggleStartStop()
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.isSwitchingOutput)

                Button(vm.tr(.refreshButton)) { vm.refreshDevices() }
                Spacer()
                Button(vm.tr(.safeQuitButton)) { vm.safeQuit() }
            }

            if !vm.logs.isEmpty {
                DisclosureGroup(vm.fmt(.diagnosticLogsFormat, vm.logs.count)) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(vm.logs.suffix(25)) { entry in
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
        MenuBarExtra("AirSync", systemImage: viewModel.isRunning ? "hifispeaker.2.fill" : "hifispeaker.2") {
            AirSyncMenuView(vm: viewModel)
        }
        .menuBarExtraStyle(.window)
    }
}
