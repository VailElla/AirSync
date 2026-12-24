import Foundation

/// Supported UI language preference (defaults to `.system`, which automatically follows macOS system language).
public enum AppLanguage: String, CaseIterable, Codable, Identifiable, Sendable {
    case system = "system"
    case english = "en"
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case japanese = "ja"
    case korean = "ko"

    public var id: String { rawValue }

    /// Native display name shown in the language menu.
    public var nativeDisplayName: String {
        switch self {
        case .system: return L10n.t(.languageAuto)
        case .english: return "English"
        case .simplifiedChinese: return "简体中文"
        case .traditionalChinese: return "繁體中文"
        case .japanese: return "日本語"
        case .korean: return "한국어"
        }
    }
}

/// Concrete resolved display language with exhaustive compile-time translations.
public enum ResolvedLanguage: String, CaseIterable, Equatable, Sendable {
    case en
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case ja
    case ko

    /// Detects the best supported language from macOS `Locale.preferredLanguages` in priority order.
    public static func detect(preferredLanguages: [String] = Locale.preferredLanguages) -> ResolvedLanguage {
        for raw in preferredLanguages {
            let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "_", with: "-")
                .lowercased()
            if tag.isEmpty { continue }

            if tag.hasPrefix("zh-hant") || tag.hasPrefix("zh-tw") || tag.hasPrefix("zh-hk") || tag.hasPrefix("zh-mo") {
                return .zhHant
            }
            if tag.hasPrefix("zh") {
                return .zhHans
            }
            if tag.hasPrefix("ja") {
                return .ja
            }
            if tag.hasPrefix("ko") {
                return .ko
            }
            if tag.hasPrefix("en") {
                return .en
            }
        }
        return .en
    }
}

public enum L10nKey: Sendable {
    // App & Status
    case appTitle
    case stateIdle
    case stateStarting
    case stateAwaitingTCC
    case stateActive
    case stateCalibrating
    case stateHomePodDisconnected
    case stateWaitingForLocalOutput
    case stateFallbackLocalOnly
    case stateReconnecting
    case stateSleeping
    case stateTCCDenied
    case stateErrorFormat
    case stateMacOnlyPassthrough
    case statusSwitchingOutput
    case statusStartingWithTCCPrompt
    case statusStartFailed
    case statusStopping
    case statusSwitchingToMac

    // Language menu
    case languageAuto
    case languageMenuTitle

    // Output switching and listening modes
    case systemOutputPrefix
    case unknownOutput
    case modeMacOnly
    case modeDualSync
    case modeHomePodOnly
    case triModeMacOnlyHint
    case triModeDualHint
    case triModeHomePodHint
    case disconnectHomePodButton
    case disconnectHomePodHelp
    case connectHomePodAutoTakeoverFormat
    case waitingForHomePodTakeoverFormat
    case checkingCurrentReceiverFormat
    case modeAirPlayOnly
    case confirmReceiverProfileFormat
    case followingSystemAirPlay
    case sessionCalibrationCompleteFormat
    case confirmSelectedHomePodFormat
    case cancelWaitingButton
    case accessibilityQuickSwitchButton
    case accessibilityAutoSwitchToggle
    case autoHALUnavailable
    case activeTargetFormat
    case switchToTargetFormat
    case activeMac
    case switchToMac
    case openAccessibilitySettings
    case openSoundSettings
    case switchingToHomePodFormat
    case routeAlreadyActiveFormat
    case routeSwitchedViaHALFormat
    case routeSwitchedViaControlCenterFormat
    case routeSwitchedViaSystemSettingsFormat
    case routeNeedsAccessibilityFormat
    case routeSwitchedToMacFormat
    case noLocalSpeakerError
    case noHomePodOrLocalError

    // Volume Mixer Card
    case systemVolumeTitle
    case alignVolumesButton
    case alignVolumesHelp
    case volumeModeSynced
    case volumeModeIndependent
    case volumeMasterLabel
    case volumeMacLabel
    case volumeMutedLabel
    case volumeDisconnectedLabel
    case volumeNoDeviceLabel
    case volumeMuteTooltip
    case volumeUnmuteTooltip
    case volumeSyncedHint
    case volumeIndependentHint

    // Devices & Route Pickers
    case homepodLabel
    case autoStartAirPlay
    case selectedCount
    case selectOutputs
    case singleOutputHint
    case additionalSpeakerHint
    case modeLocalOnly
    case localUnavailableFormat
    case localOutputLabel
    case syncRouteLabel
    case notConnected
    case bonjourDisconnectedFormat
    case routeP1Ring
    case routeP1Single
    case routeP2Muted

    // Delay & Calibration
    case localDelayFormat
    case trimLabel
    case autoHALButton
    case resetHALButton
    case autoHALTooltip
    case autoHALAppliedFormat
    case micCalibrateButton
    case cancelCalibrateButton
    case defaultAlignmentSummary
    case bonjourDiscoveredSummaryFormat
    case noDeviceSummary
    case savedCalibrationSummaryFormat
    case baseDelayUpdatedSummaryFormat
    case calibrationCancelling
    case calibrationRequiresRunning
    case calibrationRunning
    case calibrationProbeProgress
    case calibrationReverseProgress
    case calibrationProbeMissing
    case calibrationAmbiguous
    case calibrationProbeNotApplied
    case calibrationPipelineNoInput
    case calibrationPipelineNotReady
    case calibrationAudioInterrupted
    case calibrationSystemAudioMissing
    case calibrationDelayOutOfRange
    case calibrationRouteChanged
    case calibrationMuted
    case calibrationLowVolume
    case calibrationOtherAudio
    case calibrationWeakTestSound
    case calibrationPreparationHint
    case calibrationMicPermission
    case calibrationMicMissing
    case calibrationMicStartFailed
    case calibrationMicStopFailed
    case calibrationPlaybackFailed
    case calibrationPlayerExited
    case calibrationPlayerTimedOut
    case calibrationPlayerCleanupFailed
    case calibrationMissingPeaks
    case calibrationInconsistent
    case calibrationInvalidConfiguration
    case calibrationUnsupportedMic
    case calibrationCancelled
    case calibrationCompleteFormat

    // Options & Telemetry & Footer
    case launchAtLogin
    case soundSettingsLink
    case telemetryEngineFormat
    case telemetryDelayFormat
    case telemetryStatsFormat
    case telemetryMutedSuffix
    case tccSilenceWarning
    case openSettingsButton
    case openMicSettingsButton
    case startDualOutput
    case switchAndStartDualOutput
    case stopDualOutput
    case cancelStart
    case refreshButton
    case safeQuitButton
    case diagnostics
    case showVirtualOutputs
    case deviceTrimFormat
    case compensationFormat
    case diagnosticLogsFormat

    // Route Switcher & Core Errors / Logs
    case routeDeviceNotFoundFormat
    case routeHALSetDefaultFailedFormat
    case routeNoLanHomePodFound
    case routeAutoSwitchFailedFormat
    case loginItemEnabledLog
    case loginItemDisabledLog
    case loginItemFailedFormat
    case volumeModeSyncedLog
    case volumeModeIndependentLog
    case volumesAlignedLogFormat
    case switchingSpeakerLogFormat
    case switchedToLocalLogFormat
    case stopBeforeSwitchLocalLog
    case sleepPauseLog
    case wakeReconnectLog
    case routeAlreadyHomePodLogFormat
    case routeSwitchedHALLogFormat
    case routeHALFallbackLogFormat
    case routeNoAccessibilityLogFormat
    case routeActivatingViaCCLogFormat
    case routeFallbackToSettingsLogFormat
    case routeExpandedCCSoundLog
    case routeSelectedCCItemLogFormat
    case routeSelectedSettingsRowLogFormat
}

/// Thread-safe localization provider backed by compile-time exhaustive tables across 5 languages.
public enum L10n {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var _language: AppLanguage = .system

    public static var language: AppLanguage {
        get {
            lock.lock()
            let v = _language
            lock.unlock()
            return v
        }
        set {
            lock.lock()
            _language = newValue
            lock.unlock()
        }
    }

    public static var resolved: ResolvedLanguage {
        let sel = language
        switch sel {
        case .system: return ResolvedLanguage.detect()
        case .english: return .en
        case .simplifiedChinese: return .zhHans
        case .traditionalChinese: return .zhHant
        case .japanese: return .ja
        case .korean: return .ko
        }
    }

    public static func t(_ key: L10nKey, lang: ResolvedLanguage? = nil) -> String {
        let l = lang ?? resolved
        return string(for: key, lang: l)
    }

    public static func fmt(_ key: L10nKey, lang: ResolvedLanguage? = nil, _ args: CVarArg...) -> String {
        let template = t(key, lang: lang)
        return String(format: template, locale: Locale.current, arguments: args)
    }

    // MARK: - Exhaustive Multi-Language Table (en, zh-Hans, zh-Hant, ja, ko)

    private static func string(for key: L10nKey, lang: ResolvedLanguage) -> String {
        switch key {
        case .appTitle:
            switch lang {
            case .en: return "AirSync Multi-Device Sync"
            case .zhHans: return "AirSync 多设备同步"
            case .zhHant: return "AirSync 多裝置同步"
            case .ja: return "AirSync マルチデバイス同期"
            case .ko: return "AirSync 다중 기기 동기화"
            }
        case .stateIdle:
            switch lang {
            case .en: return "Idle"
            case .zhHans: return "未启动"
            case .zhHant: return "未啟動"
            case .ja: return "停止中"
            case .ko: return "대기 중"
            }
        case .stateStarting:
            switch lang {
            case .en: return "Starting…"
            case .zhHans: return "启动中…"
            case .zhHant: return "啟動中…"
            case .ja: return "起動中…"
            case .ko: return "시작 중…"
            }
        case .stateAwaitingTCC:
            switch lang {
            case .en: return "Awaiting Permission…"
            case .zhHans: return "等待权限授权…"
            case .zhHant: return "等待權限授權…"
            case .ja: return "権限の許可待ち…"
            case .ko: return "권한 승인 대기 중…"
            }
        case .stateActive:
            switch lang {
            case .en: return "Sync Active"
            case .zhHans: return "同步运行中"
            case .zhHant: return "同步運行中"
            case .ja: return "同期中"
            case .ko: return "동기화 실행 중"
            }
        case .stateCalibrating:
            switch lang {
            case .en: return "Calibrating…"
            case .zhHans: return "声学校准中…"
            case .zhHant: return "聲學校準中…"
            case .ja: return "音響キャリブレーション中…"
            case .ko: return "음향 보정 중…"
            }
        case .stateHomePodDisconnected:
            switch lang {
            case .en: return "HomePod Disconnected"
            case .zhHans: return "HomePod 已断开"
            case .zhHant: return "HomePod 已斷線"
            case .ja: return "HomePod 切断"
            case .ko: return "HomePod 연결 끊김"
            }
        case .stateWaitingForLocalOutput:
            switch lang {
            case .en: return "Waiting for local output"
            case .zhHans: return "等待本地输出重新连接"
            case .zhHant: return "等待本機輸出重新連線"
            case .ja: return "ローカル出力の再接続待ち"
            case .ko: return "로컬 출력 재연결 대기 중"
            }
        case .stateFallbackLocalOnly:
            switch lang {
            case .en: return "Mac Fallback"
            case .zhHans: return "已回退本机播放"
            case .zhHant: return "已回退本機播放"
            case .ja: return "Mac 本体にフォールバック"
            case .ko: return "Mac 로컬 출력으로 전환됨"
            }
        case .stateReconnecting:
            switch lang {
            case .en: return "Reconnecting…"
            case .zhHans: return "自动重连中…"
            case .zhHant: return "自動重連中…"
            case .ja: return "再接続中…"
            case .ko: return "자동 재연결 중…"
            }
        case .stateSleeping:
            switch lang {
            case .en: return "Paused (Sleep)"
            case .zhHans: return "休眠已暂停"
            case .zhHant: return "休眠已暫停"
            case .ja: return "スリープ一時停止"
            case .ko: return "잠자기 일시 중지"
            }
        case .stateTCCDenied:
            switch lang {
            case .en: return "Waiting for system audio"
            case .zhHans: return "等待系统音频输入"
            case .zhHant: return "等待系統音訊輸入"
            case .ja: return "システム音声を待機中"
            case .ko: return "시스템 오디오 대기 중"
            }
        case .stateErrorFormat:
            switch lang {
            case .en: return "Error: %@"
            case .zhHans: return "异常：%@"
            case .zhHant: return "異常：%@"
            case .ja: return "エラー: %@"
            case .ko: return "오류: %@"
            }
        case .stateMacOnlyPassthrough:
            switch lang {
            case .en: return "Mac Only (Instant)"
            case .zhHans: return "仅 Mac（无感直通）"
            case .zhHant: return "僅 Mac（無感直通）"
            case .ja: return "Mac のみ（即時直通）"
            case .ko: return "Mac 전용 (즉시 전환)"
            }
        case .statusSwitchingOutput:
            switch lang {
            case .en: return "Switching Output…"
            case .zhHans: return "切换扬声器中…"
            case .zhHant: return "切換揚聲器中…"
            case .ja: return "出力先を切替中…"
            case .ko: return "스피커 전환 중…"
            }
        case .statusStartingWithTCCPrompt:
            switch lang {
            case .en: return "Starting (approve System Audio Recording if prompted)…"
            case .zhHans: return "启动中（若弹出系统音频录制权限请点击允许）…"
            case .zhHant: return "啟動中（若彈出系統音訊錄製權限請點擊允許）…"
            case .ja: return "起動中（システム音声収録の許可ダイアログが出たら許可してください）…"
            case .ko: return "시작 중(시스템 오디오 녹음 권한 요청 시 허용해 주세요)…"
            }
        case .statusStartFailed:
            switch lang {
            case .en: return "Start Failed"
            case .zhHans: return "启动失败"
            case .zhHant: return "啟動失敗"
            case .ja: return "起動失敗"
            case .ko: return "시작 실패"
            }
        case .statusStopping:
            switch lang {
            case .en: return "Stopping…"
            case .zhHans: return "正在停止…"
            case .zhHant: return "正在停止…"
            case .ja: return "停止中…"
            case .ko: return "중지 중…"
            }
        case .statusSwitchingToMac:
            switch lang {
            case .en: return "Switching to Mac…"
            case .zhHans: return "正在切回 Mac…"
            case .zhHant: return "正在切回 Mac…"
            case .ja: return "Mac に切替中…"
            case .ko: return "Mac으로 전환 중…"
            }

        // Language menu
        case .languageAuto:
            switch lang {
            case .en: return "Follow System"
            case .zhHans: return "跟随系统"
            case .zhHant: return "跟隨系統"
            case .ja: return "システムに従う"
            case .ko: return "시스템 언어"
            }
        case .languageMenuTitle:
            switch lang {
            case .en: return "Language"
            case .zhHans: return "界面语言"
            case .zhHant: return "介面語言"
            case .ja: return "言語"
            case .ko: return "언어"
            }

        // Output Switcher Card
        case .systemOutputPrefix:
            switch lang {
            case .en: return "Output: %@"
            case .zhHans: return "系统输出：%@"
            case .zhHant: return "系統輸出：%@"
            case .ja: return "システム出力: %@"
            case .ko: return "시스템 출력: %@"
            }
        case .unknownOutput:
            switch lang {
            case .en: return "Unknown Output"
            case .zhHans: return "未知输出"
            case .zhHant: return "未知輸出"
            case .ja: return "不明な出力"
            case .ko: return "알 수 없는 출력"
            }
        case .modeMacOnly:
            switch lang {
            case .en: return "Mac Only"
            case .zhHans: return "仅 Mac"
            case .zhHant: return "僅 Mac"
            case .ja: return "Mac のみ"
            case .ko: return "Mac 전용"
            }
        case .modeDualSync:
            switch lang {
            case .en: return "Sync"
            case .zhHans: return "同步播放"
            case .zhHant: return "同步播放"
            case .ja: return "同期再生"
            case .ko: return "동기 재생"
            }
        case .modeHomePodOnly:
            switch lang {
            case .en: return "HomePod"
            case .zhHans: return "仅 HomePod"
            case .zhHant: return "僅 HomePod"
            case .ja: return "HomePod のみ"
            case .ko: return "HomePod 전용"
            }
        case .triModeMacOnlyHint:
            switch lang {
            case .en: return "HomePod stays connected and muted. The selected output plays without extra alignment delay."
            case .zhHans: return "HomePod 保持连接并静音，所选本机设备无需额外同步延迟。"
            case .zhHant: return "HomePod 保持連線並靜音，所選本機裝置無需額外同步延遲。"
            case .ja: return "HomePod は接続したまま消音し、選択した出力で同期遅延なしに再生します。"
            case .ko: return "HomePod의 연결을 유지하고 음소거한 채 선택한 출력에서 동기화 지연 없이 재생합니다."
            }
        case .triModeDualHint:
            switch lang {
            case .en: return "The selected output is delayed to align with HomePod."
            case .zhHans: return "根据所选设备的延迟与 HomePod 同步播放。"
            case .zhHant: return "根據所選裝置的延遲與 HomePod 同步播放。"
            case .ja: return "選択した出力の遅延を調整し、HomePod と同期します。"
            case .ko: return "선택한 출력의 지연을 조절하여 HomePod와 동기화합니다."
            }
        case .triModeHomePodHint:
            switch lang {
            case .en: return "HomePod uses native AirPlay. The Mac audio bridge is stopped."
            case .zhHans: return "HomePod 通过原生 AirPlay 播放，Mac 音频桥接停止。"
            case .zhHant: return "HomePod 透過原生 AirPlay 播放，Mac 音訊橋接停止。"
            case .ja: return "HomePod は標準の AirPlay で再生します。Mac のオーディオブリッジは停止します。"
            case .ko: return "HomePod는 기본 AirPlay로 재생합니다. Mac 오디오 브리지는 중지됩니다."
            }
        case .disconnectHomePodButton:
            switch lang {
            case .en: return "Disconnect HomePod"
            case .zhHans: return "断开 HomePod"
            case .zhHant: return "中斷 HomePod"
            case .ja: return "HomePod 切断"
            case .ko: return "HomePod 연결 해제"
            }
        case .disconnectHomePodHelp:
            switch lang {
            case .en: return "Switch the system output to the selected local device"
            case .zhHans: return "将系统默认输出切到所选本机设备"
            case .zhHant: return "將系統預設輸出切到所選本機裝置"
            case .ja: return "選択したローカル機器にシステム出力を切り替えます"
            case .ko: return "시스템 출력을 선택한 로컬 기기로 전환합니다"
            }
        case .connectHomePodAutoTakeoverFormat:
            switch lang {
            case .en: return "Connect %@"
            case .zhHans: return "连接 %@"
            case .zhHant: return "連線 %@"
            case .ja: return "%@ に接続"
            case .ko: return "%@ 연결"
            }
        case .confirmReceiverProfileFormat:
            switch lang {
            case .en: return "I selected %@ · Use its settings"
            case .zhHans: return "我确认当前是 %@，使用设备专属设置"
            case .zhHant: return "我確認目前是 %@，使用裝置專屬設定"
            case .ja: return "%@ を選択済み · このデバイスの設定を使う"
            case .ko: return "%@ 선택 확인 · 기기별 설정 사용"
            }
        case .modeAirPlayOnly:
            switch lang {
            case .en: return "AirPlay only"
            case .zhHans: return "仅 AirPlay"
            case .zhHant: return "僅 AirPlay"
            case .ja: return "AirPlayのみ"
            case .ko: return "AirPlay만"
            }
        case .followingSystemAirPlay:
            switch lang {
            case .en: return "Following the current system AirPlay output. This session starts with automatic HAL delay."
            case .zhHans: return "使用系统当前的 AirPlay 输出，自动计算延迟。本次连接不加载设备专属校准。"
            case .zhHant: return "使用系統目前的 AirPlay 輸出，自動計算延遲。本次連線不載入裝置專屬校準。"
            case .ja: return "システムの現在のAirPlay出力を使用します。開始時の遅延はHALで自動調整します。"
            case .ko: return "시스템의 현재 AirPlay 출력을 사용합니다. 시작 시 HAL 자동 지연을 적용합니다."
            }
        case .sessionCalibrationCompleteFormat:
            switch lang {
            case .en: return "Applied for this session. Before correction %+.2f ms · New base %.1f ms · Spread %.2f ms"
            case .zhHans: return "已应用到本次连接。校准前时间差 %+.2f 毫秒，新基准 %.1f 毫秒，各组最大差 %.2f 毫秒。"
            case .zhHant: return "已套用至本次連線。校準前時間差 %+.2f 毫秒，新基準 %.1f 毫秒，各組最大差 %.2f 毫秒。"
            case .ja: return "この接続に適用しました。校正前 %+.2f ms、基準 %.1f ms、推定差 %.2f ms。"
            case .ko: return "현재 연결에 적용했습니다. 보정 전 %+.2f ms, 새 기준 %.1f ms, 편차 %.2f ms."
            }
        case .checkingCurrentReceiverFormat:
            switch lang {
            case .en: return "Checking the current connection to %@…"
            case .zhHans: return "正在检查与 %@ 的现有连接…"
            case .zhHant: return "正在檢查與 %@ 的現有連線…"
            case .ja: return "%@ への現在の接続を確認中…"
            case .ko: return "%@의 현재 연결을 확인하는 중…"
            }
        case .waitingForHomePodTakeoverFormat:
            switch lang {
            case .en: return "Select %@ in Control Center → Sound. Sync starts when AirPlay becomes the system output."
            case .zhHans: return "在控制中心 → 声音中选择 %@。系统输出切到 AirPlay 后会自动接入。"
            case .zhHant: return "在控制中心 → 聲音中選擇 %@。系統輸出切到 AirPlay 後會自動接入。"
            case .ja: return "コントロールセンターのサウンドで %@ を選択してください。AirPlay接続後に自動で引き継ぎます。"
            case .ko: return "제어 센터의 사운드에서 %@를 선택하세요. AirPlay가 시스템 출력이 되면 자동 연결됩니다."
            }
        case .confirmSelectedHomePodFormat:
            switch lang {
            case .en: return "I selected %@"
            case .zhHans: return "我已选择 %@"
            case .zhHant: return "我已選擇 %@"
            case .ja: return "%@ を選択しました"
            case .ko: return "%@를 선택했어요"
            }
        case .cancelWaitingButton:
            switch lang {
            case .en: return "Cancel Wait"
            case .zhHans: return "取消等待"
            case .zhHant: return "取消等待"
            case .ja: return "待機中止"
            case .ko: return "대기 취소"
            }
        case .accessibilityQuickSwitchButton:
            switch lang {
            case .en: return "Auto-Switch (Accessibility)"
            case .zhHans: return "辅助功能一键切换"
            case .zhHant: return "輔助使用一鍵切換"
            case .ja: return "自動切替（アクセシビリティ）"
            case .ko: return "자동 전환 (손쉬운 사용)"
            }
        case .accessibilityAutoSwitchToggle:
            switch lang {
            case .en: return "Prefer Accessibility when connecting"
            case .zhHans: return "连接时优先使用辅助功能"
            case .zhHant: return "連線時優先使用輔助使用"
            case .ja: return "接続時にアクセシビリティを優先する"
            case .ko: return "연결 시 손쉬운 사용 우선"
            }
        case .autoHALUnavailable:
            switch lang {
            case .en: return "Auto HAL could not apply an alignment to the current outputs."
            case .zhHans: return "当前输出无法应用 Auto HAL 同步延迟。"
            case .zhHant: return "目前輸出無法套用 Auto HAL 同步延遲。"
            case .ja: return "現在の出力に Auto HAL の同期遅延を適用できませんでした。"
            case .ko: return "현재 출력에 Auto HAL 동기화 지연을 적용하지 못했습니다."
            }
        case .activeTargetFormat:
            switch lang {
            case .en: return "Active: %@"
            case .zhHans: return "当前：%@"
            case .zhHant: return "目前：%@"
            case .ja: return "使用中: %@"
            case .ko: return "현재: %@"
            }
        case .switchToTargetFormat:
            switch lang {
            case .en: return "Switch to %@"
            case .zhHans: return "切到 %@"
            case .zhHant: return "切至 %@"
            case .ja: return "%@ に切替"
            case .ko: return "%@(으)로 전환"
            }
        case .activeMac:
            switch lang {
            case .en: return "Active: Mac"
            case .zhHans: return "当前：Mac"
            case .zhHant: return "目前：Mac"
            case .ja: return "使用中: Mac"
            case .ko: return "현재: Mac"
            }
        case .switchToMac:
            switch lang {
            case .en: return "Switch to Mac"
            case .zhHans: return "切回 Mac"
            case .zhHant: return "切回 Mac"
            case .ja: return "Mac に戻す"
            case .ko: return "Mac으로 전환"
            }
        case .openAccessibilitySettings:
            switch lang {
            case .en: return "Accessibility Settings"
            case .zhHans: return "打开辅助功能设置"
            case .zhHant: return "開啟輔助使用設定"
            case .ja: return "アクセシビリティ設定を開く"
            case .ko: return "손쉬운 사용 설정 열기"
            }
        case .openSoundSettings:
            switch lang {
            case .en: return "Sound Settings"
            case .zhHans: return "打开声音设置"
            case .zhHant: return "開啟聲音設定"
            case .ja: return "サウンド設定を開く"
            case .ko: return "사운드 설정 열기"
            }
        case .switchingToHomePodFormat:
            switch lang {
            case .en: return "Switching system output to %@…"
            case .zhHans: return "正在将系统扬声器切换到 %@…"
            case .zhHant: return "正在將系統揚聲器切換至 %@…"
            case .ja: return "システム出力を %@ に切り替えています…"
            case .ko: return "시스템 스피커를 %@(으)로 전환하는 중…"
            }
        case .routeAlreadyActiveFormat:
            switch lang {
            case .en: return "System output is already %@"
            case .zhHans: return "当前系统输出已是 %@"
            case .zhHant: return "目前系統輸出已是 %@"
            case .ja: return "現在の出力はすでに %@ です"
            case .ko: return "현재 시스템 출력이 이미 %@입니다"
            }
        case .routeSwitchedViaHALFormat:
            switch lang {
            case .en: return "Switched system output to %@"
            case .zhHans: return "已切换系统输出到 %@"
            case .zhHant: return "已切換系統輸出至 %@"
            case .ja: return "システム出力を %@ に切り替えました"
            case .ko: return "시스템 출력을 %@(으)로 전환했습니다"
            }
        case .routeSwitchedViaControlCenterFormat:
            switch lang {
            case .en: return "Switched to %@ via Control Center"
            case .zhHans: return "已通过控制中心切换到 %@"
            case .zhHant: return "已透過控制中心切換至 %@"
            case .ja: return "コントロールセンター経由で %@ に切り替えました"
            case .ko: return "제어 센터를 통해 %@(으)로 전환했습니다"
            }
        case .routeSwitchedViaSystemSettingsFormat:
            switch lang {
            case .en: return "Switched to %@ via Sound Settings"
            case .zhHans: return "已通过系统声音设置切换到 %@"
            case .zhHant: return "已透過系統聲音設定切換至 %@"
            case .ja: return "サウンド設定経由で %@ に切り替えました"
            case .ko: return "사운드 설정을 통해 %@(으)로 전환했습니다"
            }
        case .routeNeedsAccessibilityFormat:
            switch lang {
            case .en: return "Grant Accessibility permission to wake and switch to dormant HomePod \"%@\" automatically, or pick it in Sound Settings."
            case .zhHans: return "自动唤醒并切换到休眠 HomePod“%@”需要授予“辅助功能”权限；授权后即可一键切换，也可先在系统声音设置中手动选择。"
            case .zhHant: return "自動喚醒並切換至休眠 HomePod「%@」需要授予「輔助使用」權限；授權後即可一鍵切換，亦可先於系統聲音設定中手動選擇。"
            case .ja: return "スリープ中の HomePod「%@」へ自動切替するには「アクセシビリティ」権限が必要です。許可するか、サウンド設定から手動選択してください。"
            case .ko: return "비활성 HomePod \"%@\"로 자동 전환하려면 '손쉬운 사용' 권한이 필요합니다. 권한을 허용하거나 사운드 설정에서 직접 선택하세요."
            }
        case .routeSwitchedToMacFormat:
            switch lang {
            case .en: return "Switched to %@"
            case .zhHans: return "已切换到 %@"
            case .zhHant: return "已切換到 %@"
            case .ja: return "%@ に切り替えました"
            case .ko: return "%@ 출력으로 전환했습니다"
            }
        case .noLocalSpeakerError:
            switch lang {
            case .en: return "No available local Mac speaker found."
            case .zhHans: return "未找到可用的 Mac 本机扬声器。"
            case .zhHant: return "找不到可用的 Mac 本機揚聲器。"
            case .ja: return "利用可能な Mac 内蔵スピーカーが見つかりません。"
            case .ko: return "사용 가능한 Mac 내장 스피커를 찾을 수 없습니다."
            }
        case .noHomePodOrLocalError:
            switch lang {
            case .en: return "No connected HomePod or local speaker found. Switch to HomePod first."
            case .zhHans: return "未检测到已连接的 HomePod 或 Mac 扬声器，请在控制中心的“声音”中确认所选 HomePod。"
            case .zhHant: return "未偵測到已連線的 HomePod 或 Mac 揚聲器，請在控制中心的「聲音」確認所選 HomePod。"
            case .ja: return "接続済みの HomePod または Mac スピーカーが見つかりません。先に HomePod へ切り替えてください。"
            case .ko: return "연결된 HomePod 또는 Mac 스피커가 없습니다. 먼저 HomePod로 전환해 주세요."
            }

        // Volume Mixer Card
        case .systemVolumeTitle:
            switch lang {
            case .en: return "System Volume"
            case .zhHans: return "系统音量"
            case .zhHant: return "系統音量"
            case .ja: return "システム音量"
            case .ko: return "시스템 음량"
            }
        case .alignVolumesButton:
            switch lang {
            case .en: return "Match"
            case .zhHans: return "对齐"
            case .zhHant: return "對齊"
            case .ja: return "揃える"
            case .ko: return "맞추기"
            }
        case .alignVolumesHelp:
            switch lang {
            case .en: return "Match the selected output to the AirPlay volume"
            case .zhHans: return "将所选设备的音量调至与 AirPlay 一致"
            case .zhHant: return "將所選裝置的音量調至與 AirPlay 一致"
            case .ja: return "選択した出力の音量を AirPlay に合わせます"
            case .ko: return "선택한 출력 음량을 AirPlay와 일치시킵니다"
            }
        case .volumeModeSynced:
            switch lang {
            case .en: return "Synced"
            case .zhHans: return "同步联动"
            case .zhHant: return "同步聯動"
            case .ja: return "連動"
            case .ko: return "동기화"
            }
        case .volumeModeIndependent:
            switch lang {
            case .en: return "Separate"
            case .zhHans: return "独立控制"
            case .zhHant: return "獨立控制"
            case .ja: return "個別"
            case .ko: return "개별 제어"
            }
        case .volumeMasterLabel:
            switch lang {
            case .en: return "Master"
            case .zhHans: return "总音量"
            case .zhHant: return "總音量"
            case .ja: return "全体"
            case .ko: return "전체"
            }
        case .volumeMacLabel:
            switch lang {
            case .en: return "Mac"
            case .zhHans: return "Mac"
            case .zhHant: return "Mac"
            case .ja: return "Mac"
            case .ko: return "Mac"
            }
        case .volumeMutedLabel:
            switch lang {
            case .en: return "Mute"
            case .zhHans: return "静音"
            case .zhHant: return "靜音"
            case .ja: return "消音"
            case .ko: return "음소거"
            }
        case .volumeDisconnectedLabel:
            switch lang {
            case .en: return "Offline"
            case .zhHans: return "未连接"
            case .zhHant: return "未連線"
            case .ja: return "未接続"
            case .ko: return "미연결"
            }
        case .volumeNoDeviceLabel:
            switch lang {
            case .en: return "N/A"
            case .zhHans: return "无设备"
            case .zhHant: return "無裝置"
            case .ja: return "なし"
            case .ko: return "없음"
            }
        case .volumeMuteTooltip:
            switch lang {
            case .en: return "Mute"
            case .zhHans: return "静音"
            case .zhHant: return "靜音"
            case .ja: return "消音"
            case .ko: return "음소거"
            }
        case .volumeUnmuteTooltip:
            switch lang {
            case .en: return "Unmute"
            case .zhHans: return "取消静音"
            case .zhHant: return "取消靜音"
            case .ja: return "消音解除"
            case .ko: return "음소거 해제"
            }
        case .volumeSyncedHint:
            switch lang {
            case .en: return "Volume keys and Master adjust all active outputs together. Use each slider to fine-tune its level."
            case .zhHans: return "音量键和总音量一起调节所有正在同步的设备。拖动单台设备的滑块可单独微调。"
            case .zhHant: return "音量鍵和總音量一起調整所有同步中的裝置。拖曳個別滑桿可單獨微調。"
            case .ja: return "音量キーと全体スライダーで同期中の機器をまとめて調整します。各機器のスライダーで個別に微調整できます。"
            case .ko: return "음량 키와 전체 슬라이더로 동기화 중인 기기를 함께 조절합니다. 각 기기의 슬라이더로 따로 조절할 수 있습니다."
            }
        case .volumeIndependentHint:
            switch lang {
            case .en: return "Volume keys control the default output. Adjust each device separately."
            case .zhHans: return "系统音量键只调节默认输出，各设备可单独调节音量和静音。"
            case .zhHant: return "系統音量鍵只調整預設輸出，各裝置可單獨調整音量和靜音。"
            case .ja: return "音量キーは既定の出力を調整します。各機器の音量と消音を個別に設定できます。"
            case .ko: return "음량 키는 기본 출력을 조절합니다. 각 기기의 음량과 음소거를 따로 설정할 수 있습니다."
            }
        case .homepodLabel:
            switch lang {
            case .en: return "HomePod:"
            case .zhHans: return "HomePod:"
            case .zhHant: return "HomePod:"
            case .ja: return "HomePod:"
            case .ko: return "HomePod:"
            }
        case .autoStartAirPlay:
            switch lang {
            case .en: return "Sync automatically when AirPlay is the default"
            case .zhHans: return "默认输出为 AirPlay 时自动开启多设备同步"
            case .zhHant: return "預設輸出為 AirPlay 時自動開啟多裝置同步"
            case .ja: return "AirPlay が既定出力のときに自動で同期"
            case .ko: return "AirPlay가 기본 출력이면 자동으로 동기화"
            }
        case .selectedCount:
            switch lang {
            case .en: return "%d selected"
            case .zhHans: return "已选 %d 台"
            case .zhHant: return "已選 %d 台"
            case .ja: return "%d 台を選択中"
            case .ko: return "%d개 선택"
            }
        case .selectOutputs:
            switch lang {
            case .en: return "Select an output to sync with AirPlay."
            case .zhHans: return "勾选设备即可与 AirPlay 同步播放。"
            case .zhHant: return "勾選裝置即可與 AirPlay 同步播放。"
            case .ja: return "AirPlay と同期する出力を選択してください。"
            case .ko: return "AirPlay와 동기화할 출력을 선택하세요."
            }
        case .singleOutputHint:
            switch lang {
            case .en: return "P2 supports one output. Choose P1 to select more."
            case .zhHans: return "P2 仅支持一台设备，切换到 P1 可多选。"
            case .zhHant: return "P2 僅支援一台裝置，切換到 P1 可多選。"
            case .ja: return "P2 は 1 台のみです。複数選択には P1 を使用してください。"
            case .ko: return "P2는 한 대만 지원합니다. 여러 대는 P1을 선택하세요."
            }
        case .additionalSpeakerHint:
            switch lang {
            case .en: return "Adjust each output independently. Select one for microphone calibration."
            case .zhHans: return "每台设备可单独调节音量和延迟。只选一台时可用麦克风校准。"
            case .zhHant: return "每台裝置可單獨調整音量和延遲。只選一台時可用麥克風校準。"
            case .ja: return "音量と遅延は個別に調整できます。マイク校正は 1 台を選択してください。"
            case .ko: return "음량과 지연을 개별 조절할 수 있습니다. 마이크 보정은 한 대만 선택하세요."
            }
        case .modeLocalOnly:
            switch lang {
            case .en: return "Local Only"
            case .zhHans: return "仅本机输出"
            case .zhHant: return "僅本機輸出"
            case .ja: return "ローカルのみ"
            case .ko: return "로컬 전용"
            }
        case .localUnavailableFormat:
            switch lang {
            case .en: return "Waiting for %@. Reconnect it or select another output."
            case .zhHans: return "正在等待 %@，请重新连接或选择其他输出。"
            case .zhHant: return "正在等待 %@，請重新連接或選擇其他輸出。"
            case .ja: return "%@ の再接続を待っています。別の出力も選択できます。"
            case .ko: return "%@ 재연결을 기다리는 중입니다. 다른 출력도 선택할 수 있습니다."
            }
        case .localOutputLabel:
            switch lang {
            case .en: return "Sync to"
            case .zhHans: return "同步到"
            case .zhHant: return "同步至"
            case .ja: return "同期先"
            case .ko: return "동기화 대상"
            }
        case .syncRouteLabel:
            switch lang {
            case .en: return "Route:"
            case .zhHans: return "同步路线:"
            case .zhHant: return "同步路線:"
            case .ja: return "同期方式:"
            case .ko: return "동기화 경로:"
            }
        case .notConnected:
            switch lang {
            case .en: return "Not Connected"
            case .zhHans: return "未连接"
            case .zhHant: return "未連線"
            case .ja: return "未接続"
            case .ko: return "연결 안 됨"
            }
        case .bonjourDisconnectedFormat:
            switch lang {
            case .en: return "%@ (Dormant — click Switch above)"
            case .zhHans: return "%@（未连接，点击上方切换）"
            case .zhHant: return "%@（未連線，點擊上方切換）"
            case .ja: return "%@（未接続・上から切替）"
            case .ko: return "%@ (대기 중 — 위 버튼으로 전환)"
            }
        case .routeP1Ring:
            switch lang {
            case .en: return "P1 Ring Buffer + ASRC (Recommended)"
            case .zhHans: return "P1 环形缓冲+ASRC（推荐）"
            case .zhHant: return "P1 環形緩衝+ASRC（推薦）"
            case .ja: return "P1 リングバッファ+ASRC（推奨）"
            case .ko: return "P1 링 버퍼+ASRC (권장)"
            }
        case .routeP1Single:
            switch lang {
            case .en: return "P1 Single Aggregate (HAL Drift)"
            case .zhHans: return "P1 单聚合（HAL 漂移）"
            case .zhHant: return "P1 單聚合（HAL 漂移）"
            case .ja: return "P1 単一アグリゲート（HAL ドリフト）"
            case .ko: return "P1 단일 어그리게이트 (HAL 드리프트)"
            }
        case .routeP2Muted:
            switch lang {
            case .en: return "P2 Muted Fan-Out (If Local Slower)"
            case .zhHans: return "P2 静音分流（本机更慢时）"
            case .zhHant: return "P2 靜音分流（本機較慢時）"
            case .ja: return "P2 ミュート分岐（本体が遅い時）"
            case .ko: return "P2 음소거 분배 (로컬이 느릴 때)"
            }

        // Delay & Calibration
        case .localDelayFormat:
            switch lang {
            case .en: return "Local Delay: %.1f ms (Trim %+.1f)"
            case .zhHans: return "本地延迟: %.1f ms（微调 %+.1f）"
            case .zhHant: return "本機延遲: %.1f ms（微調 %+.1f）"
            case .ja: return "ローカル遅延: %.1f ms（微調整 %+.1f）"
            case .ko: return "로컬 지연: %.1f ms (미세 조정 %+.1f)"
            }
        case .trimLabel:
            switch lang {
            case .en: return "Delay"
            case .zhHans: return "延迟"
            case .zhHant: return "延遲"
            case .ja: return "遅延"
            case .ko: return "지연"
            }
        case .autoHALButton:
            switch lang {
            case .en: return "Auto"
            case .zhHans: return "自动"
            case .zhHant: return "自動"
            case .ja: return "自動"
            case .ko: return "자동"
            }
        case .resetHALButton:
            switch lang {
            case .en: return "Reset Delay"
            case .zhHans: return "重置延迟"
            case .zhHant: return "重設延遲"
            case .ja: return "遅延をリセット"
            case .ko: return "지연 초기화"
            }
        case .autoHALTooltip:
            switch lang {
            case .en: return "Re-probe live CoreAudio HAL latency, reset trim & saved calibration, and apply auto delay"
            case .zhHans: return "重新计算延迟，同时清除当前设备的微调和已保存的校准。"
            case .zhHant: return "重新讀取即時 CoreAudio HAL 延遲，重設微調與歷史校準，並自動重設本機延遲"
            case .ja: return "CoreAudio HAL の最新遅延を再取得し、微調整・保存済み校正をリセットして自動設定します"
            case .ko: return "실시간 CoreAudio HAL 지연을 다시 조회하고 미세 조정 및 저장된 보정을 초기화하여 자동 설정합니다"
            }
        case .autoHALAppliedFormat:
            switch lang {
            case .en: return "Auto HAL applied: %.1f ms (HomePod %uf / %.1f ms, %@)"
            case .zhHans: return "已按实时 HAL 重设延迟：%.1f ms（HomePod %uf / %.1f ms，%@）"
            case .zhHant: return "已依即時 HAL 重設延遲：%.1f ms（HomePod %uf / %.1f ms，%@）"
            case .ja: return "最新 HAL で遅延を再設定: %.1f ms（HomePod %uf / %.1f ms・%@）"
            case .ko: return "실시간 HAL 지연 재설정 완료: %.1f ms (HomePod %uf / %.1f ms, %@)"
            }
        case .micCalibrateButton:
            switch lang {
            case .en: return "Mic Calibrate"
            case .zhHans: return "麦克风校准"
            case .zhHant: return "麥克風校準"
            case .ja: return "マイク校正"
            case .ko: return "마이크 보정"
            }
        case .cancelCalibrateButton:
            switch lang {
            case .en: return "Cancel"
            case .zhHans: return "取消校准"
            case .zhHant: return "取消校準"
            case .ja: return "校正中止"
            case .ko: return "보정 취소"
            }
        case .defaultAlignmentSummary:
            switch lang {
            case .en: return "Click Refresh to inspect audio devices"
            case .zhHans: return "点击“刷新”检测音频设备"
            case .zhHant: return "點擊「重新整理」偵測音訊裝置"
            case .ja: return "「更新」をクリックしてオーディオ機器を検出"
            case .ko: return "새로고침을 눌러 오디오 장치를 확인하세요"
            }
        case .bonjourDiscoveredSummaryFormat:
            switch lang {
            case .en: return "Discovered %@ on LAN — click Switch above or Start to connect."
            case .zhHans: return "局域网已发现 %@ — 点击上方切换按钮或“开始多设备同步”即可自动连接。"
            case .zhHant: return "區域網路已發現 %@ — 點擊上方切換按鈕或「開始多裝置同步」即可自動連線。"
            case .ja: return "LAN 上で %@ を検出しました。上の切替または開始ボタンで接続できます。"
            case .ko: return "네트워크에서 %@ 발견 — 위 전환 버튼 또는 시작 버튼으로 연결하세요."
            }
        case .noDeviceSummary:
            switch lang {
            case .en: return "No connected HomePod or local speaker detected"
            case .zhHans: return "未检测到已连接的 HomePod 或本机扬声器"
            case .zhHant: return "未偵測到已連線的 HomePod 或本機揚聲器"
            case .ja: return "接続済みの HomePod または本体スピーカーが検出されません"
            case .ko: return "연결된 HomePod 또는 내장 스피커가 감지되지 않았습니다"
            }
        case .savedCalibrationSummaryFormat:
            switch lang {
            case .en: return "Saved calibration applied: HAL %.1f ms %+.1f ms = %.1f ms"
            case .zhHans: return "已套用历史声学校准：HAL %.1f ms %+.1f ms = %.1f ms"
            case .zhHant: return "已套用歷史聲學校準：HAL %.1f ms %+.1f ms = %.1f ms"
            case .ja: return "保存済み校正を適用: HAL %.1f ms %+.1f ms = %.1f ms"
            case .ko: return "저장된 보정 적용됨: HAL %.1f ms %+.1f ms = %.1f ms"
            }
        case .baseDelayUpdatedSummaryFormat:
            switch lang {
            case .en: return "%@ — Base %.1f ms (Total %.1f ms)"
            case .zhHans: return "%@ — 基准 %.1f ms（总延迟 %.1f ms）"
            case .zhHant: return "%@ — 基準 %.1f ms（總延遲 %.1f ms）"
            case .ja: return "%@ — 基準 %.1f ms（合計 %.1f ms）"
            case .ko: return "%@ — 기준 %.1f ms (총 %.1f ms)"
            }
        case .calibrationCancelling:
            switch lang {
            case .en: return "Cancelling acoustic calibration…"
            case .zhHans: return "正在取消声学校准…"
            case .zhHant: return "正在取消聲學校準…"
            case .ja: return "キャリブレーションを中止中…"
            case .ko: return "음향 보정 취소 중…"
            }
        case .calibrationRequiresRunning:
            switch lang {
            case .en: return "Start sync before running microphone acoustic calibration."
            case .zhHans: return "请先开启多设备同步，再进行麦克风声学校准。"
            case .zhHant: return "請先開啟多裝置同步，再進行麥克風聲學校準。"
            case .ja: return "マイク音響校正を行う前に同期を開始してください。"
            case .ko: return "마이크 음향 보정 전에 먼저 동기화을 시작하세요."
            }
        case .calibrationReverseProgress:
            switch lang {
            case .en: return "Checking direct sound with reversed arrival order · burst %d"
            case .zhHans: return "正在反向调整延迟，复核直达声 · 第 %d 次"
            case .zhHant: return "正在反向調整延遲，複核直達聲 · 第 %d 次"
            case .ja: return "到達順を逆にして直接音を確認中 · %d 回目"
            case .ko: return "도착 순서를 바꾸어 직접음 확인 중 · %d회차"
            }
        case .calibrationProbeProgress:
            switch lang {
            case .en: return "Measuring delay · group %d of 3, burst %d"
            case .zhHans: return "正在测量延迟 · 第 %d/3 组，第 %d 次"
            case .zhHant: return "正在測量延遲 · 第 %d/3 組，第 %d 次"
            case .ja: return "遅延を測定中 · %d/3 組目、%d 回目"
            case .ko: return "지연 측정 중 · %d/3 그룹, %d회차"
            }
        case .calibrationProbeMissing:
            switch lang {
            case .en: return "At %+.0f ms, both speakers were distinguishable in %d of %d bursts. Pause other audio and check that both speakers are audible."
            case .zhHans: return "在 %+.0f 毫秒这组测量中，只有 %d/%d 次能分辨两台扬声器。请暂停其他声音，确认两台扬声器都能听见后重试。"
            case .zhHant: return "在 %+.0f 毫秒這組測量中，只有 %d/%d 次能分辨兩台揚聲器。請暫停其他聲音，確認兩台揚聲器都聽得到後再試。"
            case .ja: return "%+.0f ms の測定で両方の音を識別できたのは %d/%d 回でした。他の音を止め、両方のスピーカーを確認してください。"
            case .ko: return "%+.0f ms 측정에서 두 소리를 구분한 횟수는 %d/%d회입니다. 다른 소리를 멈추고 양쪽 스피커를 확인하세요."
            }
        case .calibrationAmbiguous:
            switch lang {
            case .en: return "More than one delay fits the test sounds. Move the microphone away from reflective surfaces and retry."
            case .zhHans: return "测试音对应多个可能的延迟，本次结果未保存。请让麦克风远离墙面等反射物后重试。"
            case .zhHant: return "測試音對應多個可能的延遲，本次結果未儲存。請讓麥克風遠離牆面等反射物後再試。"
            case .ja: return "複数の遅延が測定音と一致したため保存しませんでした。マイクを反射面から離して再試行してください。"
            case .ko: return "테스트 소리에 맞는 지연 값이 여러 개여서 저장하지 않았습니다. 마이크를 반사면에서 떨어뜨리고 다시 시도하세요."
            }
        case .calibrationProbeNotApplied:
            switch lang {
            case .en: return "The test delay did not take effect reliably. Wait for steady playback and retry."
            case .zhHans: return "测试用的延迟未能稳定生效。请等多设备同步播放平稳后重试。"
            case .zhHant: return "測試用的延遲未能穩定生效。請等多裝置同步播放平穩後再試。"
            case .ja: return "テスト用の遅延が安定しませんでした。再生が安定してから再試行してください。"
            case .ko: return "테스트 지연이 안정적으로 적용되지 않았습니다. 재생이 안정되면 다시 시도하세요."
            }
        case .calibrationRunning:
            switch lang {
            case .en: return "Checking that the output is quiet before playing test sounds…"
            case .zhHans: return "正在检查是否有其他声音播放，随后会播放测试音…"
            case .zhHant: return "正在檢查是否有其他聲音播放，稍後會播放測試音…"
            case .ja: return "テスト音を鳴らす前に、他の音が再生されていないか確認中…"
            case .ko: return "테스트 음을 재생하기 전에 다른 소리가 재생 중인지 확인하는 중…"
            }
        case .calibrationPreparationHint:
            switch lang {
            case .en: return "Pause music and videos. Set both speakers to a comfortable, audible level before calibrating."
            case .zhHans: return "请先暂停音乐和视频，将两台扬声器调到能清楚听见的舒适音量，再开始校准。"
            case .zhHant: return "請先暫停音樂和影片，將兩台揚聲器調到能清楚聽見的舒適音量，再開始校準。"
            case .ja: return "音楽や動画を一時停止し、両方のスピーカーが無理なく聞こえる音量にしてから校正してください。"
            case .ko: return "음악과 동영상을 일시 정지하고 양쪽 스피커가 편안하게 들리는 음량에서 보정을 시작하세요."
            }
        case .calibrationLowVolume:
            switch lang {
            case .en: return "%@ volume is too low for calibration. Raise it to at least %d%% and retry."
            case .zhHans: return "%@ 音量过低。请调到至少 %d%%，再点“麦克风校准”。"
            case .zhHant: return "%@ 音量過低。請調到至少 %d%%，再點「麥克風校準」。"
            case .ja: return "%@ の音量が小さすぎます。%d%% 以上に上げてから、もう一度校正してください。"
            case .ko: return "%@ 음량이 너무 낮습니다. %d%% 이상으로 올리고 다시 보정하세요."
            }
        case .calibrationOtherAudio:
            switch lang {
            case .en: return "Other audio was detected on this output. Pause music or video, wait for the sound to stop, then retry."
            case .zhHans: return "检测到此输出正在播放其他声音。请暂停音乐或视频，等声音停下后重新校准。"
            case .zhHant: return "偵測到此輸出正在播放其他聲音。請暫停音樂或影片，等聲音停止後重新校準。"
            case .ja: return "この出力で他の音を検出しました。音楽や動画を一時停止し、音が止まってから再試行してください。"
            case .ko: return "이 출력에서 다른 소리가 감지되었습니다. 음악이나 동영상을 일시 정지하고 소리가 멈추면 다시 시도하세요."
            }
        case .calibrationWeakTestSound:
            switch lang {
            case .en: return "The test sound was too faint at the microphone. Raise the quieter speaker slightly or move the microphone closer, then retry."
            case .zhHans: return "麦克风收到的测试音太弱。请稍微调高较轻一端的音量，或将麦克风移近，再试一次。"
            case .zhHant: return "麥克風收到的測試音太弱。請稍微調高較小聲那一端的音量，或將麥克風移近，再試一次。"
            case .ja: return "マイクに届くテスト音が弱すぎます。小さい方の音量を少し上げるか、マイクを近づけて再試行してください。"
            case .ko: return "마이크에 도달한 테스트 음이 너무 약합니다. 더 작은 쪽의 음량을 조금 올리거나 마이크를 가까이 옮긴 뒤 다시 시도하세요."
            }
        case .calibrationPipelineNoInput:
            switch lang {
            case .en: return "AirSync started a silent stream, but received no audio frames. Check the selected HomePod and AirSync’s system audio recording permission."
            case .zhHans: return "已尝试唤醒 AirPlay，但 AirSync 仍未收到音频帧。请检查控制中心选中的 HomePod，以及 AirSync 的系统音频录制权限。"
            case .zhHant: return "已嘗試喚醒 AirPlay，但 AirSync 仍未收到音訊框架。請檢查控制中心選用的 HomePod 以及 AirSync 的系統音訊錄製權限。"
            case .ja: return "無音ストリームを開始しましたが音声が届きません。コントロールセンターのHomePodとシステム音声収録の許可を確認してください。"
            case .ko: return "무음 스트림을 시작했으나 오디오가 수신되지 않았습니다. 제어 센터의 HomePod와 시스템 오디오 녹음 권한을 확인하세요."
            }
        case .calibrationPipelineNotReady:
            switch lang {
            case .en: return "AirSync received audio, but the Mac output did not stabilize. Restart sync and retry calibration."
            case .zhHans: return "AirSync 已收到音频，但 Mac 输出缓冲未稳定，尚未开始测量。请重新开启多设备同步，再点“麦克风校准”。"
            case .zhHant: return "AirSync 已收到音訊，但 Mac 輸出緩衝未穩定。請重新開啟多裝置同步，再點「麥克風校準」。"
            case .ja: return "音声の準備中です。両方のスピーカーで再生が安定してから、もう一度校正してください。"
            case .ko: return "오디오를 버퍼링하고 있습니다. 두 스피커의 재생이 안정되면 다시 보정하세요."
            }
        case .calibrationSystemAudioMissing:
            switch lang {
            case .en: return "AirSync received no system audio during the test tones. Check the selected HomePod and allow system audio recording in Privacy & Security."
            case .zhHans: return "播放测试音时，AirSync 没有收到系统音频。请确认选中的 HomePod，并在“隐私与安全性”中允许 AirSync 录制系统音频后重试。"
            case .zhHant: return "播放測試音時，AirSync 沒有收到系統音訊。請確認選用的 HomePod，並在「隱私權與安全性」中允許 AirSync 錄製系統音訊後再試。"
            case .ja: return "テスト音の再生中にシステム音声を取得できませんでした。HomePodの選択と「プライバシーとセキュリティ」のシステム音声収録の許可を確認してください。"
            case .ko: return "테스트 중 시스템 오디오가 수신되지 않았습니다. 선택한 HomePod와 개인정보 보호 및 보안의 시스템 오디오 녹음 권한을 확인하세요."
            }
        case .calibrationAudioInterrupted:
            switch lang {
            case .en: return "Audio dropped out during measurement. Wait for steady playback and retry."
            case .zhHans: return "测量中声音出现中断。等播放平稳后，再点“麦克风校准”。"
            case .zhHant: return "測量時聲音中斷了。等播放平穩後，再點「麥克風校準」。"
            case .ja: return "測定中に音が途切れました。再生が安定してから再試行してください。"
            case .ko: return "측정 중 소리가 끊겼습니다. 재생이 안정되면 다시 시도하세요."
            }
        case .calibrationDelayOutOfRange:
            switch lang {
            case .en: return "This output cannot apply the measured delay. Restore automatic delay and retry."
            case .zhHans: return "当前输出无法应用测得的延迟。请恢复自动延迟后重试。"
            case .zhHant: return "目前的輸出無法套用測得的延遲。請恢復自動延遲後再試。"
            case .ja: return "測定した遅延はこの出力に適用できません。自動遅延に戻して再試行してください。"
            case .ko: return "현재 출력에 측정된 지연을 적용할 수 없습니다. 자동 지연으로 복원한 뒤 다시 시도하세요."
            }
        case .calibrationRouteChanged:
            switch lang {
            case .en: return "The output or its delay changed during calibration. Confirm both speakers and retry."
            case .zhHans: return "测量期间输出设备或延迟发生了变化。请确认当前选用的两台扬声器后重试。"
            case .zhHant: return "測量期間輸出裝置或延遲發生變化。請確認目前選用的兩台揚聲器後再試。"
            case .ja: return "測定中に出力先または遅延が変わりました。両方のスピーカーを確認して再試行してください。"
            case .ko: return "측정 중 출력 장치 또는 지연이 변경되었습니다. 두 스피커를 확인한 뒤 다시 시도하세요."
            }
        case .calibrationMuted:
            switch lang {
            case .en: return "Unmute both speakers and set local gain to at least 5%, then retry."
            case .zhHans: return "请取消两台扬声器的静音，并把本地增益调到至少 5% 后重试。"
            case .zhHant: return "請取消兩台揚聲器的靜音，並將本機增益調到至少 5% 後再試。"
            case .ja: return "両方のスピーカーの消音を解除し、本体ゲインを5%以上にして再試行してください。"
            case .ko: return "두 스피커의 음소거를 해제하고 로컬 게인을 5% 이상으로 설정한 뒤 다시 시도하세요."
            }
        case .calibrationMicPermission:
            switch lang {
            case .en: return "Allow AirSync to use the microphone in System Settings, then retry."
            case .zhHans: return "请在“系统设置 → 隐私与安全性 → 麦克风”中允许 AirSync 使用麦克风，然后重试。"
            case .zhHant: return "請在「系統設定 → 隱私權與安全性 → 麥克風」中允許 AirSync 使用麥克風，然後再試。"
            case .ja: return "「システム設定 → プライバシーとセキュリティ → マイク」でAirSyncを許可し、再試行してください。"
            case .ko: return "시스템 설정 → 개인정보 보호 및 보안 → 마이크에서 AirSync를 허용한 뒤 다시 시도하세요."
            }
        case .calibrationMicMissing:
            switch lang {
            case .en: return "No microphone is available. Select an input in Sound settings and retry."
            case .zhHans: return "找不到可用的麦克风。请在“声音”设置中选择输入设备后重试。"
            case .zhHant: return "找不到可用的麥克風。請在「聲音」設定中選擇輸入裝置後再試。"
            case .ja: return "マイクが見つかりません。「サウンド」設定で入力を選び、再試行してください。"
            case .ko: return "사용할 마이크가 없습니다. 사운드 설정에서 입력 장치를 선택한 뒤 다시 시도하세요."
            }
        case .calibrationMicStartFailed:
            switch lang {
            case .en: return "The microphone could not start. Check the input in Sound settings and retry."
            case .zhHans: return "麦克风启动失败。请在“声音”设置中检查输入设备后重试。"
            case .zhHant: return "麥克風啟動失敗。請在「聲音」設定中檢查輸入裝置後再試。"
            case .ja: return "マイクを開始できません。「サウンド」設定で入力を確認して再試行してください。"
            case .ko: return "마이크를 시작할 수 없습니다. 사운드 설정에서 입력 장치를 확인한 뒤 다시 시도하세요."
            }
        case .calibrationMicStopFailed:
            switch lang {
            case .en: return "Microphone capture could not close cleanly. The result was discarded. Restart AirSync."
            case .zhHans: return "麦克风未正常关闭，本次结果已舍弃。请重新打开 AirSync。"
            case .zhHant: return "麥克風未正常關閉，本次結果已捨棄。請重新開啟 AirSync。"
            case .ja: return "マイクを正常に終了できず、結果を破棄しました。AirSyncを再起動してください。"
            case .ko: return "마이크를 정상적으로 종료하지 못해 결과를 폐기했습니다. AirSync를 다시 시작하세요."
            }
        case .calibrationPlaybackFailed:
            switch lang {
            case .en: return "AirSync could not prepare or run the test player. See the diagnostic log for the system error."
            case .zhHans: return "AirSync 未能准备或运行测试音播放器。系统返回的具体原因已记入诊断日志。"
            case .zhHant: return "AirSync 無法準備或執行測試音播放器。系統錯誤已寫入診斷記錄。"
            case .ja: return "テスト音の準備またはプレーヤーの実行に失敗しました。診断ログのシステムエラーを確認してください。"
            case .ko: return "테스트 소리를 준비하거나 플레이어를 실행하지 못했습니다. 진단 로그에서 시스템 오류를 확인하세요."
            }
        case .calibrationPlayerExited:
            switch lang {
            case .en: return "The test player exited unexpectedly (status %d). This measurement was discarded."
            case .zhHans: return "测试音播放器异常退出（状态码 %d），本次测量已舍弃。"
            case .zhHant: return "測試音播放器異常結束（狀態碼 %d），本次測量已捨棄。"
            case .ja: return "テストプレーヤーが異常終了しました（ステータス %d）。測定結果を破棄しました。"
            case .ko: return "테스트 플레이어가 비정상 종료되었습니다(상태 코드 %d). 측정값을 폐기했습니다."
            }
        case .calibrationPlayerTimedOut:
            switch lang {
            case .en: return "The test player did not finish and the recording contained insufficient timing evidence. Calibration was not saved."
            case .zhHans: return "测试音播放器超时，采集的数据也不足以确认两路声音的到达时间。本次未保存。"
            case .zhHant: return "測試音播放器逾時，擷取的資料也不足以確認兩路聲音的到達時間。本次未儲存。"
            case .ja: return "プレーヤーがタイムアウトし、到達時間を確認できなかったため保存しませんでした。"
            case .ko: return "재생 시간이 초과되었고 도착 시간을 확인할 데이터가 부족하여 저장하지 않았습니다."
            }
        case .calibrationPlayerCleanupFailed:
            switch lang {
            case .en: return "The previous test player could not be stopped. Calibration was cancelled to prevent overlapping sounds."
            case .zhHans: return "上一次测试音的播放器未能停止。为避免测试音重叠，本次校准已取消。"
            case .zhHant: return "上一次測試音的播放器未能停止。為避免測試音重疊，本次校準已取消。"
            case .ja: return "前のテスト音を停止できないため、音が重ならないよう校正を中止しました。"
            case .ko: return "이전 테스트 플레이어를 중지하지 못해 소리가 겹치지 않도록 보정을 취소했습니다."
            }
        case .calibrationMissingPeaks:
            switch lang {
            case .en: return "The microphone could not distinguish both speakers. Pause other audio and make sure both test sounds are audible."
            case .zhHans: return "麦克风未能分辨两台扬声器的测试音。请暂停其他声音，确认两台扬声器都能听见后重试。"
            case .zhHant: return "麥克風未能分辨兩台揚聲器的測試音。請暫停其他聲音，確認兩台揚聲器都聽得到後再試。"
            case .ja: return "両方のテスト音を識別できません。他の音を止め、両方のスピーカーから音が出ることを確認してください。"
            case .ko: return "두 스피커의 테스트 소리를 구분하지 못했습니다. 다른 소리를 멈추고 양쪽에서 소리가 나는지 확인하세요."
            }
        case .calibrationInconsistent:
            switch lang {
            case .en: return "The measured delays did not agree. Pause other audio and retry in a quiet room."
            case .zhHans: return "几次测得的延迟差异过大。请暂停其他声音，在安静的环境下重试。"
            case .zhHant: return "幾次測得的延遲差異過大。請暫停其他聲音，在安靜的環境下再試。"
            case .ja: return "測定した遅延にばらつきがあります。他の音を止め、静かな環境で再試行してください。"
            case .ko: return "측정한 지연 값의 차이가 큽니다. 다른 소리를 멈추고 조용한 환경에서 다시 시도하세요."
            }
        case .calibrationInvalidConfiguration:
            switch lang {
            case .en: return "Invalid calibration settings. Restore automatic delay and retry."
            case .zhHans: return "校准参数无效。请恢复自动延迟后重试。"
            case .zhHant: return "校準參數無效。請恢復自動延遲後再試。"
            case .ja: return "校正設定が無効です。自動遅延に戻して再試行してください。"
            case .ko: return "보정 설정이 유효하지 않습니다. 자동 지연으로 복원한 뒤 다시 시도하세요."
            }
        case .calibrationUnsupportedMic:
            switch lang {
            case .en: return "The microphone input format is unsupported. Select the built-in microphone and retry."
            case .zhHans: return "当前麦克风的输入格式不受支持。请选择内置麦克风后重试。"
            case .zhHant: return "目前麥克風的輸入格式不受支援。請選擇內建麥克風後再試。"
            case .ja: return "マイクの入力形式に対応していません。内蔵マイクを選んで再試行してください。"
            case .ko: return "지원되지 않는 마이크 입력 형식입니다. 내장 마이크를 선택한 뒤 다시 시도하세요."
            }
        case .calibrationCancelled:
            switch lang {
            case .en: return "Calibration was cancelled."
            case .zhHans: return "校准已取消。"
            case .zhHant: return "校準已取消。"
            case .ja: return "校正を中止しました。"
            case .ko: return "보정이 취소되었습니다."
            }
        case .calibrationCompleteFormat:
            switch lang {
            case .en: return "Saved. Before correction %+.2f ms · New base %.1f ms · Spread across probes %.2f ms"
            case .zhHans: return "已保存。校准前到达时间差 %+.2f 毫秒，新基准 %.1f 毫秒，各组估计相差最多 %.2f 毫秒。"
            case .zhHant: return "已儲存。校準前到達時間差 %+.2f 毫秒，新基準 %.1f 毫秒，各組估計最多相差 %.2f 毫秒。"
            case .ja: return "保存しました。校正前の到達差 %+.2f ms、新しい基準 %.1f ms、各組の推定差は最大 %.2f ms です。"
            case .ko: return "저장했습니다. 보정 전 도착 차이 %+.2f ms, 새 기준 %.1f ms, 추정값의 최대 차이 %.2f ms."
            }

        // Options & Telemetry & Footer
        case .launchAtLogin:
            switch lang {
            case .en: return "Launch at Login"
            case .zhHans: return "登录时自动启动"
            case .zhHant: return "登入時自動啟動"
            case .ja: return "ログイン時に起動"
            case .ko: return "로그인 시 자동 실행"
            }
        case .soundSettingsLink:
            switch lang {
            case .en: return "Sound Settings"
            case .zhHans: return "系统声音设置"
            case .zhHant: return "系統聲音設定"
            case .ja: return "サウンド設定"
            case .ko: return "사운드 설정"
            }
        case .telemetryEngineFormat:
            switch lang {
            case .en: return "Engine: %uf @ %.0f Hz | Peak: %.1f dBFS"
            case .zhHans: return "引擎: %uf @ %.0f Hz | 捕获峰值: %.1f dBFS"
            case .zhHant: return "引擎: %uf @ %.0f Hz | 擷取峰值: %.1f dBFS"
            case .ja: return "エンジン: %uf @ %.0f Hz | ピーク: %.1f dBFS"
            case .ko: return "엔진: %uf @ %.0f Hz | 피크: %.1f dBFS"
            }
        case .telemetryDelayFormat:
            switch lang {
            case .en: return "Local: %.1f ms | HP: %.1f ms | Ring: %.1f ms | Drift: %+.1f ppm"
            case .zhHans: return "本地: %.1f ms | HP: %.1f ms | Ring: %.1f ms | 漂移: %+.1f ppm"
            case .zhHant: return "本機: %.1f ms | HP: %.1f ms | Ring: %.1f ms | 漂移: %+.1f ppm"
            case .ja: return "本体: %.1f ms | HP: %.1f ms | Ring: %.1f ms | ドリフト: %+.1f ppm"
            case .ko: return "로컬: %.1f ms | HP: %.1f ms | Ring: %.1f ms | 드리프트: %+.1f ppm"
            }
        case .telemetryStatsFormat:
            switch lang {
            case .en: return "UR/OR: %llu/%llu | HP: %.0f%%%@ | Local: %.0f%%%@"
            case .zhHans: return "UR/OR: %llu/%llu | HP: %.0f%%%@ | Local: %.0f%%%@"
            case .zhHant: return "UR/OR: %llu/%llu | HP: %.0f%%%@ | Local: %.0f%%%@"
            case .ja: return "UR/OR: %llu/%llu | HP: %.0f%%%@ | Local: %.0f%%%@"
            case .ko: return "UR/OR: %llu/%llu | HP: %.0f%%%@ | Local: %.0f%%%@"
            }
        case .telemetryMutedSuffix:
            switch lang {
            case .en: return "(Muted)"
            case .zhHans: return "(静音)"
            case .zhHant: return "(靜音)"
            case .ja: return "(消音)"
            case .ko: return "(음소거)"
            }
        case .tccSilenceWarning:
            switch lang {
            case .en: return "No audio signal. If audio is playing, check system audio recording access."
            case .zhHans: return "暂未收到声音。如果正在播放，请检查系统音频录制权限。"
            case .zhHant: return "暫未收到聲音。如果正在播放，請檢查系統音訊錄製權限。"
            case .ja: return "音声が取得できません —「システム音声収録」を許可してください"
            case .ko: return "오디오 캡처 없음 — '시스템 오디오 녹음' 권한을 허용하세요"
            }
        case .openSettingsButton:
            switch lang {
            case .en: return "Open Settings"
            case .zhHans: return "打开设置"
            case .zhHant: return "開啟設定"
            case .ja: return "設定を開く"
            case .ko: return "설정 열기"
            }
        case .openMicSettingsButton:
            switch lang {
            case .en: return "Microphone Settings"
            case .zhHans: return "打开麦克风权限设置"
            case .zhHant: return "開啟麥克風權限設定"
            case .ja: return "マイク設定を開く"
            case .ko: return "마이크 권한 설정 열기"
            }
        case .startDualOutput:
            switch lang {
            case .en: return "Start Sync"
            case .zhHans: return "开始多设备同步"
            case .zhHant: return "開始多裝置同步"
            case .ja: return "同期を開始"
            case .ko: return "동기화 시작"
            }
        case .switchAndStartDualOutput:
            switch lang {
            case .en: return "Switch to HomePod & Start"
            case .zhHans: return "切到 HomePod 并同步"
            case .zhHant: return "切至 HomePod 並同步"
            case .ja: return "HomePod に切替して開始"
            case .ko: return "HomePod 전환 후 시작"
            }
        case .stopDualOutput:
            switch lang {
            case .en: return "Stop Sync"
            case .zhHans: return "停止多设备同步"
            case .zhHant: return "停止多裝置同步"
            case .ja: return "同期を停止"
            case .ko: return "동기화 중지"
            }
        case .cancelStart:
            switch lang {
            case .en: return "Cancel Start"
            case .zhHans: return "取消启动"
            case .zhHant: return "取消啟動"
            case .ja: return "起動中止"
            case .ko: return "시작 취소"
            }
        case .refreshButton:
            switch lang {
            case .en: return "Refresh"
            case .zhHans: return "刷新"
            case .zhHant: return "重新整理"
            case .ja: return "更新"
            case .ko: return "새로고침"
            }
        case .safeQuitButton:
            switch lang {
            case .en: return "Quit"
            case .zhHans: return "安全退出"
            case .zhHant: return "安全結束"
            case .ja: return "安全に終了"
            case .ko: return "안전 종료"
            }
        case .diagnostics:
            switch lang {
            case .en: return "Diagnostics"
            case .zhHans: return "诊断信息"
            case .zhHant: return "診斷資訊"
            case .ja: return "診断情報"
            case .ko: return "진단 정보"
            }
        case .showVirtualOutputs:
            switch lang {
            case .en: return "Show virtual and aggregate devices"
            case .zhHans: return "显示虚拟和聚合设备"
            case .zhHant: return "顯示虛擬和聚合裝置"
            case .ja: return "仮想・機器セットを表示"
            case .ko: return "가상 및 통합 기기 표시"
            }
        case .deviceTrimFormat:
            switch lang {
            case .en: return "%@ delay adjustment"
            case .zhHans: return "%@ 延迟微调"
            case .zhHant: return "%@ 延遲微調"
            case .ja: return "%@ の遅延調整"
            case .ko: return "%@ 지연 조정"
            }
        case .compensationFormat:
            switch lang {
            case .en: return "Delay %.1f ms"
            case .zhHans: return "补偿 %.1f ms"
            case .zhHant: return "補償 %.1f ms"
            case .ja: return "遅延 %.1f ms"
            case .ko: return "지연 %.1f ms"
            }
        case .diagnosticLogsFormat:
            switch lang {
            case .en: return "Diagnostic Logs (%d)"
            case .zhHans: return "诊断日志 (%d)"
            case .zhHant: return "診斷日誌 (%d)"
            case .ja: return "診断ログ (%d)"
            case .ko: return "진단 로그 (%d)"
            }

        // Route Switcher & Core Errors / Logs
        case .routeDeviceNotFoundFormat:
            switch lang {
            case .en: return "Audio output device not found: %@"
            case .zhHans: return "未找到音频输出设备：%@"
            case .zhHant: return "找不到音訊輸出裝置：%@"
            case .ja: return "オーディオ出力デバイスが見つかりません: %@"
            case .ko: return "오디오 출력 장치를 찾을 수 없습니다: %@"
            }
        case .routeHALSetDefaultFailedFormat:
            switch lang {
            case .en: return "Failed to switch default output device: %@"
            case .zhHans: return "切换系统默认输出失败：%@"
            case .zhHant: return "切換系統預設輸出失敗：%@"
            case .ja: return "既定の出力デバイスの切替に失敗しました: %@"
            case .ko: return "기본 출력 장치 전환 실패: %@"
            }
        case .routeNoLanHomePodFound:
            switch lang {
            case .en: return "No HomePod discovered on local network. Ensure HomePod is on the same Wi-Fi and click Refresh."
            case .zhHans: return "局域网暂未发现可连接的 HomePod，请确认 HomePod 与本机在同一 Wi-Fi 后点击“刷新”。"
            case .zhHant: return "區域網路暫未發現可連線的 HomePod，請確認 HomePod 與本機在同一 Wi-Fi 後點擊「重新整理」。"
            case .ja: return "LAN 上で HomePod が見つかりません。同じ Wi-Fi にあることを確認して「更新」を押してください。"
            case .ko: return "로컬 네트워크에서 HomePod를 찾지 못했습니다. 같은 Wi-Fi에 연결되어 있는지 확인 후 새로고침하세요."
            }
        case .routeAutoSwitchFailedFormat:
            switch lang {
            case .en: return "Could not confirm %@ as the current output. Check the receiver in Control Center → Sound and retry."
            case .zhHans: return "未能确认当前输出为“%@”。请在控制中心 → 声音中核对设备后重试。"
            case .zhHant: return "無法確認目前輸出為「%@」。請在控制中心 → 聲音中確認裝置後再試。"
            case .ja: return "現在の出力が %@ であることを確認できません。コントロールセンターのサウンドで確認して再試行してください。"
            case .ko: return "%@이 현재 출력인지 확인할 수 없습니다. 제어 센터의 사운드에서 확인하고 다시 시도하세요."
            }
        case .loginItemEnabledLog:
            switch lang {
            case .en: return "Enabled Launch at Login"
            case .zhHans: return "已开启登录时自动启动"
            case .zhHant: return "已開啟登入時自動啟動"
            case .ja: return "ログイン時自動起動を有効にしました"
            case .ko: return "로그인 시 자동 실행을 켰습니다"
            }
        case .loginItemDisabledLog:
            switch lang {
            case .en: return "Disabled Launch at Login"
            case .zhHans: return "已关闭登录时自动启动"
            case .zhHant: return "已關閉登入時自動啟動"
            case .ja: return "ログイン時自動起動を無効にしました"
            case .ko: return "로그인 시 자동 실행을 껐습니다"
            }
        case .loginItemFailedFormat:
            switch lang {
            case .en: return "Failed to update Launch at Login: %@"
            case .zhHans: return "设置开机启动失败：%@"
            case .zhHant: return "設定開機啟動失敗：%@"
            case .ja: return "ログイン時起動の設定に失敗: %@"
            case .ko: return "로그인 시 자동 실행 설정 실패: %@"
            }
        case .volumeModeSyncedLog:
            switch lang {
            case .en: return "Volume mode: Synced (preserving balance offset)"
            case .zhHans: return "音量模式：同步联动（保留音量差值）"
            case .zhHant: return "音量模式：同步聯動（保留音量差值）"
            case .ja: return "音量モード: 連動（バランス差を維持）"
            case .ko: return "음량 모드: 동기화 (밸런스 차이 유지)"
            }
        case .volumeModeIndependentLog:
            switch lang {
            case .en: return "Volume mode: Separate (Mac & HomePod independent)"
            case .zhHans: return "音量模式：Mac 与 HomePod 独立控制"
            case .zhHant: return "音量模式：Mac 與 HomePod 獨立控制"
            case .ja: return "音量モード: 個別制御（Mac と HomePod 独立）"
            case .ko: return "음량 모드: 개별 제어 (Mac 및 HomePod 독립)"
            }
        case .volumesAlignedLogFormat:
            switch lang {
            case .en: return "Matched active outputs to %.0f%%"
            case .zhHans: return "已将同步设备的音量对齐至 %.0f%%"
            case .zhHant: return "已將同步裝置的音量對齊至 %.0f%%"
            case .ja: return "同期中の音量を %.0f%% に揃えました"
            case .ko: return "동기화 중인 기기 음량을 %.0f%%로 맞췄습니다"
            }
        case .switchingSpeakerLogFormat:
            switch lang {
            case .en: return "Requesting system output switch to HomePod: %@"
            case .zhHans: return "请求切换系统输出至 HomePod：%@"
            case .zhHant: return "請求切換系統輸出至 HomePod：%@"
            case .ja: return "システム出力の HomePod 切替を要求: %@"
            case .ko: return "시스템 출력을 HomePod(%@)로 전환 요청"
            }
        case .switchedToLocalLogFormat:
            switch lang {
            case .en: return "Switched default output to local speaker: %@"
            case .zhHans: return "已切换系统默认输出至本机扬声器：%@"
            case .zhHant: return "已切換系統預設輸出至本機揚聲器：%@"
            case .ja: return "既定出力を本体スピーカーへ切替: %@"
            case .ko: return "기본 출력을 로컬 스피커(%@)로 전환함"
            }
        case .stopBeforeSwitchLocalLog:
            switch lang {
            case .en: return "Stopping sync before switching back to Mac speaker"
            case .zhHans: return "切换回本机扬声器前先停止多设备同步"
            case .zhHant: return "切換回本機揚聲器前先停止多裝置同步"
            case .ja: return "本体スピーカーへ戻す前に同期を停止"
            case .ko: return "로컬 스피커로 전환하기 전에 동기화을 중지합니다"
            }
        case .sleepPauseLog:
            switch lang {
            case .en: return "System entering sleep; pausing sync smoothly"
            case .zhHans: return "系统即将休眠，正在平滑暂停多设备同步"
            case .zhHant: return "系統即將休眠，正在平滑暫停多裝置同步"
            case .ja: return "スリープに入るため同期を一時停止します"
            case .ko: return "시스템 잠자기로 인해 동기화을 일시 중지합니다"
            }
        case .wakeReconnectLog:
            switch lang {
            case .en: return "System woke; waiting 2.5s for AirPlay recovery before reconnecting"
            case .zhHans: return "系统已唤醒，等待 2.5 秒恢复 AirPlay 后自动重连"
            case .zhHant: return "系統已喚醒，等待 2.5 秒恢復 AirPlay 後自動重連"
            case .ja: return "スリープ復帰を検出。2.5秒待機して AirPlay へ自動再接続します"
            case .ko: return "시스템이 깨어났습니다. 2.5초 후 AirPlay 자동 재연결을 시도합니다"
            }
        case .routeAlreadyHomePodLogFormat:
            switch lang {
            case .en: return "Default output is already HomePod (uid=%@)"
            case .zhHans: return "系统默认输出已是 HomePod (uid=%@)"
            case .zhHant: return "系統預設輸出已是 HomePod (uid=%@)"
            case .ja: return "既定出力はすでに HomePod です (uid=%@)"
            case .ko: return "기본 출력이 이미 HomePod입니다 (uid=%@)"
            }
        case .routeSwitchedHALLogFormat:
            switch lang {
            case .en: return "Switched default output to HomePod via CoreAudio HAL (uid=%@)"
            case .zhHans: return "已通过 CoreAudio HAL 切换系统默认输出到 HomePod (uid=%@)"
            case .zhHant: return "已透過 CoreAudio HAL 切換系統預設輸出至 HomePod (uid=%@)"
            case .ja: return "CoreAudio HAL 経由で HomePod へ切り替えました (uid=%@)"
            case .ko: return "CoreAudio HAL을 통해 HomePod로 전환했습니다 (uid=%@)"
            }
        case .routeHALFallbackLogFormat:
            switch lang {
            case .en: return "CoreAudio HAL switch returned %@; activating via system UI…"
            case .zhHans: return "CoreAudio HAL 直接切换 AirPlay 返回 %@，尝试通过系统界面激活…"
            case .zhHant: return "CoreAudio HAL 直接切換 AirPlay 返回 %@，嘗試透過系統介面啟用…"
            case .ja: return "CoreAudio HAL 切替が %@ を返したためシステム UI 経由で試行します…"
            case .ko: return "CoreAudio HAL 전환 결과 %@ — 시스템 UI로 활성화를 시도합니다…"
            }
        case .routeNoAccessibilityLogFormat:
            switch lang {
            case .en: return "Accessibility permission not granted; cannot click Control Center for %@"
            case .zhHans: return "尚未授予辅助功能权限，无法自动点击控制中心切换到 %@"
            case .zhHant: return "尚未授予輔助使用權限，無法自動點擊控制中心切換至 %@"
            case .ja: return "アクセシビリティ権限がないため %@ をコントロールセンターから自動選択できません"
            case .ko: return "손쉬운 사용 권한이 없어 제어 센터에서 %@를 자동 선택할 수 없습니다"
            }
        case .routeActivatingViaCCLogFormat:
            switch lang {
            case .en: return "HomePod (%@) is dormant in HAL; activating via Control Center…"
            case .zhHans: return "HomePod (%@) 当前处于休眠未挂载状态，正在通过系统控制中心自动切换…"
            case .zhHant: return "HomePod (%@) 目前處於休眠未掛載狀態，正在透過系統控制中心自動切換…"
            case .ja: return "HomePod (%@) は HAL 未接続のためコントロールセンター経由で切り替えています…"
            case .ko: return "HomePod(%@)가 HAL에 미연결 상태입니다. 제어 센터로 자동 전환합니다…"
            }
        case .routeFallbackToSettingsLogFormat:
            switch lang {
            case .en: return "Control Center did not match %@; trying System Settings > Sound…"
            case .zhHans: return "控制中心未匹配到 %@，尝试通过“系统设置 > 声音”自动切换…"
            case .zhHant: return "控制中心未匹配到 %@，嘗試透過「系統設定 > 聲音」自動切換…"
            case .ja: return "コントロールセンターで %@ が見つからないため、システム設定 > サウンドを試行します…"
            case .ko: return "제어 센터에서 %@를 찾지 못해 시스템 설정 > 사운드로 시도합니다…"
            }
        case .routeExpandedCCSoundLog:
            switch lang {
            case .en: return "Expanded Control Center Sound output list"
            case .zhHans: return "已展开控制中心声音输出列表"
            case .zhHant: return "已展開控制中心聲音輸出列表"
            case .ja: return "コントロールセンターのサウンド出力一覧を展開しました"
            case .ko: return "제어 센터의 사운드 출력 목록을 열었습니다"
            }
        case .routeSelectedCCItemLogFormat:
            switch lang {
            case .en: return "Selected HomePod \"%@\" in Control Center; waiting for AirPlay HAL…"
            case .zhHans: return "已在控制中心点选 HomePod “%@”，等待 AirPlay 音频通道就绪…"
            case .zhHant: return "已在控制中心點選 HomePod「%@」，等待 AirPlay 音訊通道就緒…"
            case .ja: return "コントロールセンターで HomePod「%@」を選択しました。AirPlay 準備待ち…"
            case .ko: return "제어 센터에서 HomePod \"%@\" 선택 완료. AirPlay 준비 대기 중…"
            }
        case .routeSelectedSettingsRowLogFormat:
            switch lang {
            case .en: return "Selected HomePod \"%@\" in Sound Settings; waiting for AirPlay HAL…"
            case .zhHans: return "已在“系统设置 > 声音”选中 HomePod “%@”，等待 AirPlay 就绪…"
            case .zhHant: return "已在「系統設定 > 聲音」選中 HomePod「%@」，等待 AirPlay 就緒…"
            case .ja: return "システム設定 > サウンドで HomePod「%@」を選択しました。AirPlay 準備待ち…"
            case .ko: return "시스템 설정 > 사운드에서 HomePod \"%@\" 선택 완료. AirPlay 대기 중…"
            }
        }
    }
}
