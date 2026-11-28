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

    // Output Switcher Card & Tri-Mode (Scheme A + Scheme B + Optional Accessibility)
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
    case cancelWaitingButton
    case autoTakeoverCompletedFormat
    case accessibilityQuickSwitchButton
    case accessibilityAutoSwitchToggle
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
    case localOutputLabel
    case syncRouteLabel
    case notConnected
    case bonjourDisconnectedFormat
    case routeP1Ring
    case routeP1Single
    case routeP2Muted

    // Delay & Calibration
    case localDelayFormat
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
            case .en: return "AirSync Dual-Speaker Sync"
            case .zhHans: return "AirSync 双扬声器同步"
            case .zhHant: return "AirSync 雙揚聲器同步"
            case .ja: return "AirSync デュアルスピーカー同期"
            case .ko: return "AirSync 듀얼 스피커 동기화"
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
            case .en: return "Audio Permission Needed"
            case .zhHans: return "需要音频录制权限"
            case .zhHant: return "需要音訊錄製權限"
            case .ja: return "音声収録の権限が必要"
            case .ko: return "시스템 오디오 녹음 권한 필요"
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
            case .en: return "Dual Sync"
            case .zhHans: return "双扬声器"
            case .zhHant: return "雙揚聲器"
            case .ja: return "デュアル同期"
            case .ko: return "듀얼 동기화"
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
            case .en: return "Zero-disconnect Mac passthrough: HomePod stays mounted & muted for instant switching back."
            case .zhHans: return "零断连直通：HomePod 保持挂载静音，切回双扬声器或 HomePod 毫秒级生效。"
            case .zhHant: return "零斷線直通：HomePod 保持掛載靜音，切回雙揚聲器或 HomePod 毫秒級生效。"
            case .ja: return "無切断 Mac 直通：HomePod は接続維持のまま消音し、即時切替できます。"
            case .ko: return "무중단 Mac 직통: HomePod를 연결 유지 상태로 음소거하여 즉시 전환할 수 있습니다."
            }
        case .triModeDualHint:
            switch lang {
            case .en: return "Mac and HomePod playing in acoustic sync — switch modes anytime with zero reconnect."
            case .zhHans: return "Mac 与 HomePod 声学同步播放中，可随时无感瞬切到仅 Mac 或仅 HomePod。"
            case .zhHant: return "Mac 與 HomePod 聲學同步播放中，可隨時無感瞬切至僅 Mac 或僅 HomePod。"
            case .ja: return "Mac と HomePod が音響同期再生中。再接続なしでいつでも切替できます。"
            case .ko: return "Mac과 HomePod가 음향 동기화 재생 중입니다. 재연결 없이 즉시 모드를 전환하세요."
            }
        case .triModeHomePodHint:
            switch lang {
            case .en: return "Pure Apple native HomePod output (local bridge stopped, zero CPU overhead)."
            case .zhHans: return "纯 Apple 原生 HomePod 播放（本机桥接已停，零 CPU 占用）。"
            case .zhHant: return "純 Apple 原生 HomePod 播放（本機橋接已停，零 CPU 佔用）。"
            case .ja: return "Apple ネイティブの HomePod 単独出力（ローカルブリッジ停止・CPU 消費ゼロ）。"
            case .ko: return "Apple 네이티브 HomePod 단독 출력 (로컬 브리지 중지, CPU 사용 없음)."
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
            case .en: return "Switch macOS Default Output completely back to Mac speakers (for gaming or leaving HomePod)"
            case .zhHans: return "彻底将 macOS 系统默认输出切回 Mac 扬声器（适合打游戏或离开 HomePod 时使用）"
            case .zhHant: return "徹底將 macOS 系統預設輸出切回 Mac 揚聲器（適合玩遊戲或離開 HomePod 時使用）"
            case .ja: return "macOS の既定出力を完全に Mac スピーカーへ戻します（ゲーム時などに推奨）"
            case .ko: return "macOS 기본 출력을 완전히 Mac 스피커로 되돌립니다 (저지연 게임 등에 권장)"
            }
        case .connectHomePodAutoTakeoverFormat:
            switch lang {
            case .en: return "Connect %@ (Auto-Takeover)"
            case .zhHans: return "连接 %@（自动接管）"
            case .zhHant: return "連線 %@（自動接管）"
            case .ja: return "%@ に接続（自動引き継ぎ）"
            case .ko: return "%@ 연결 (자동 전환)"
            }
        case .waitingForHomePodTakeoverFormat:
            switch lang {
            case .en: return "Waiting for %@… Pick it once in Sound Settings or Control Center; AirSync will take over automatically."
            case .zhHans: return "正在等待 %@ 连接… 在声音设置或控制中心点选一次即可，AirSync 检测到后会自动接管。"
            case .zhHant: return "正在等待 %@ 連線… 於聲音設定或控制中心點選一次即可，AirSync 偵測後會自動接管。"
            case .ja: return "%@ の接続待機中… サウンド設定またはコントロールセンターで選択すると自動で引き継ぎます。"
            case .ko: return "%@ 연결 대기 중… 사운드 설정이나 제어 센터에서 한 번 선택하면 AirSync가 자동으로 이어받습니다."
            }
        case .cancelWaitingButton:
            switch lang {
            case .en: return "Cancel Wait"
            case .zhHans: return "取消等待"
            case .zhHant: return "取消等待"
            case .ja: return "待機中止"
            case .ko: return "대기 취소"
            }
        case .autoTakeoverCompletedFormat:
            switch lang {
            case .en: return "Detected %@ — automatically switched to %@."
            case .zhHans: return "已检测到 %@ 连接，已自动进入%@。"
            case .zhHant: return "已偵測到 %@ 連線，已自動進入%@。"
            case .ja: return "%@ の接続を検出 — %@ へ自動切替しました。"
            case .ko: return "%@ 연결 감지됨 — %@ 모드로 자동 전환했습니다."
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
            case .en: return "Prefer Accessibility auto-switch for dormant HomePod"
            case .zhHans: return "休眠时优先使用辅助功能自动切换"
            case .zhHant: return "休眠時優先使用輔助使用自動切換"
            case .ja: return "スリープ中の HomePod にアクセシビリティ自動切替を優先"
            case .ko: return "비활성 HomePod에 손쉬운 사용 자동 전환 우선 사용"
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
            case .en: return "Switched back to Mac speaker (%@)"
            case .zhHans: return "已切回 Mac 本机扬声器（%@）"
            case .zhHant: return "已切回 Mac 本機揚聲器（%@）"
            case .ja: return "Mac 内蔵スピーカー（%@）に戻しました"
            case .ko: return "Mac 내장 스피커(%@)로 전환했습니다"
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
            case .zhHans: return "未检测到已连接的 HomePod 或 Mac 扬声器，请先点击“切到 HomePod”。"
            case .zhHant: return "未偵測到已連線的 HomePod 或 Mac 揚聲器，請先點擊「切至 HomePod」。"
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
            case .en: return "Match Mac volume to HomePod level"
            case .zhHans: return "将 Mac 音量对齐至与 HomePod 一致"
            case .zhHant: return "將 Mac 音量對齊至與 HomePod 一致"
            case .ja: return "Mac の音量を HomePod と同じレベルに揃えます"
            case .ko: return "Mac 음량을 HomePod와 동일하게 맞춥니다"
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
            case .en: return "Synced: volume keys and Master adjust both speakers while preserving individual balance offset."
            case .zhHans: return "同步联动中：系统音量键与总滑块会同步调节两侧，拖动单项滑块可独立微调音量差。"
            case .zhHant: return "同步聯動中：系統音量鍵與總滑桿會同步調節兩側，拖曳單項滑桿可獨立微調音量差。"
            case .ja: return "連動中：音量キーと全体スライダーで両方を同時調整（個別バランス差を維持）。"
            case .ko: return "동기화 중: 음량 키와 전체 슬라이더로 양쪽을 함께 조절하며 개별 밸런스 차이를 유지합니다."
            }
        case .volumeIndependentHint:
            switch lang {
            case .en: return "Separate: volume keys affect only the default device; adjust Mac and HomePod volume or mute independently."
            case .zhHans: return "独立控制中：系统音量键仅调节当前默认设备，可分别设置 Mac 与 HomePod 的音量和静音。"
            case .zhHant: return "獨立控制中：系統音量鍵僅調節目前預設裝置，可分別設定 Mac 與 HomePod 的音量與靜音。"
            case .ja: return "個別制御中：音量キーは既定デバイスのみ操作し、Mac と HomePod を個別に音量・消音できます。"
            case .ko: return "개별 제어 중: 음량 키는 기본 장치만 조절하며, Mac과 HomePod의 음량·음소거를 따로 설정할 수 있습니다."
            }

        // Devices & Route Pickers
        case .homepodLabel:
            switch lang {
            case .en: return "HomePod:"
            case .zhHans: return "HomePod:"
            case .zhHant: return "HomePod:"
            case .ja: return "HomePod:"
            case .ko: return "HomePod:"
            }
        case .localOutputLabel:
            switch lang {
            case .en: return "Local:"
            case .zhHans: return "本机输出:"
            case .zhHant: return "本機輸出:"
            case .ja: return "本体出力:"
            case .ko: return "로컬 출력:"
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
        case .autoHALButton:
            switch lang {
            case .en: return "Auto HAL"
            case .zhHans: return "自动 HAL"
            case .zhHant: return "自動 HAL"
            case .ja: return "自動 HAL"
            case .ko: return "자동 HAL"
            }
        case .resetHALButton:
            switch lang {
            case .en: return "Reset HAL"
            case .zhHans: return "重置 HAL"
            case .zhHant: return "重設 HAL"
            case .ja: return "HAL リセット"
            case .ko: return "HAL 초기화"
            }
        case .autoHALTooltip:
            switch lang {
            case .en: return "Re-probe live CoreAudio HAL latency, reset trim & saved calibration, and apply auto delay"
            case .zhHans: return "重新读取实时 CoreAudio HAL 延迟，重置微调与历史校准，并自动重设本地延迟"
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
            case .zhHans: return "局域网已发现 %@ — 点击上方切换按钮或“开始双输出”即可自动连接。"
            case .zhHant: return "區域網路已發現 %@ — 點擊上方切換按鈕或「開始雙輸出」即可自動連線。"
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
            case .en: return "Start dual output before running microphone acoustic calibration."
            case .zhHans: return "请先开启双输出，再进行麦克风声学校准。"
            case .zhHant: return "請先開啟雙輸出，再進行麥克風聲學校準。"
            case .ja: return "マイク音響校正を行う前にデュアル出力を開始してください。"
            case .ko: return "마이크 음향 보정 전에 먼저 듀얼 출력을 시작하세요."
            }
        case .calibrationRunning:
            switch lang {
            case .en: return "Playing low-volume calibration chirps (~5s)…"
            case .zhHans: return "正在播放低音量校准扫频并测距（约 5 秒）…"
            case .zhHant: return "正在播放低音量校準掃頻並測距（約 5 秒）…"
            case .ja: return "小音量の校正チャープを再生して計測中（約 5 秒）…"
            case .ko: return "저음량 보정 신호를 재생하여 측정 중(약 5초)…"
            }
        case .calibrationCompleteFormat:
            switch lang {
            case .en: return "Calibrated & saved: residual %+.2f ms -> base %.1f ms (step err %.2f ms)"
            case .zhHans: return "校准完成并已记住：残差 %+.2f ms → 基准 %.1f ms（步进误差 %.2f ms）"
            case .zhHant: return "校準完成並已記住：殘差 %+.2f ms → 基準 %.1f ms（步進誤差 %.2f ms）"
            case .ja: return "校正完了・保存済: 残差 %+.2f ms → 基準 %.1f ms（誤差 %.2f ms）"
            case .ko: return "보정 완료 및 저장됨: 잔차 %+.2f ms → 기준 %.1f ms (오차 %.2f ms)"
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
            case .en: return "UR/OR: %llu/%llu | HP: %.0f%%%@ | Mac: %.0f%%%@"
            case .zhHans: return "UR/OR: %llu/%llu | HP: %.0f%%%@ | Mac: %.0f%%%@"
            case .zhHant: return "UR/OR: %llu/%llu | HP: %.0f%%%@ | Mac: %.0f%%%@"
            case .ja: return "UR/OR: %llu/%llu | HP: %.0f%%%@ | Mac: %.0f%%%@"
            case .ko: return "UR/OR: %llu/%llu | HP: %.0f%%%@ | Mac: %.0f%%%@"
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
            case .en: return "No audio captured — allow System Audio Recording"
            case .zhHans: return "未捕获到音频 — 请授予“系统音频录制”权限"
            case .zhHant: return "未擷取到音訊 — 請授予「系統音訊錄製」權限"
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
            case .en: return "Start Dual Output"
            case .zhHans: return "开始双输出"
            case .zhHant: return "開始雙輸出"
            case .ja: return "デュアル出力を開始"
            case .ko: return "듀얼 출력 시작"
            }
        case .switchAndStartDualOutput:
            switch lang {
            case .en: return "Switch to HomePod & Start"
            case .zhHans: return "切到 HomePod 并双输出"
            case .zhHant: return "切至 HomePod 並雙輸出"
            case .ja: return "HomePod に切替して開始"
            case .ko: return "HomePod 전환 후 시작"
            }
        case .stopDualOutput:
            switch lang {
            case .en: return "Stop Dual Output"
            case .zhHans: return "停止双输出"
            case .zhHant: return "停止雙輸出"
            case .ja: return "デュアル出力を停止"
            case .ko: return "듀얼 출력 중지"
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
            case .en: return "Could not automatically switch to HomePod \"%@\". Verify it is online or select it manually in Sound Settings."
            case .zhHans: return "未能自动切换到 HomePod “%@”。请确认它在同一局域网在线，或在系统“声音”设置中手动选择。"
            case .zhHant: return "未能自動切換至 HomePod「%@」。請確認其在同一區域網路在線，或於系統「聲音」設定中手動選擇。"
            case .ja: return "HomePod「%@」への自動切替に失敗しました。オンラインか確認するか、サウンド設定から選択してください。"
            case .ko: return "HomePod \"%@\"(으)로 자동 전환하지 못했습니다. 온라인 상태를 확인하거나 사운드 설정에서 직접 선택하세요."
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
            case .en: return "Matched Mac and HomePod volumes to %.0f%%"
            case .zhHans: return "已将 Mac 与 HomePod 音量对齐至 %.0f%%"
            case .zhHant: return "已將 Mac 與 HomePod 音量對齊至 %.0f%%"
            case .ja: return "Mac と HomePod の音量を %.0f%% に揃えました"
            case .ko: return "Mac과 HomePod 음량을 %.0f%%로 맞췄습니다"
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
            case .en: return "Stopping dual-output sync before switching back to Mac speaker"
            case .zhHans: return "切换回本机扬声器前先停止双输出同步"
            case .zhHant: return "切換回本機揚聲器前先停止雙輸出同步"
            case .ja: return "本体スピーカーへ戻す前にデュアル出力を停止"
            case .ko: return "로컬 스피커로 전환하기 전에 듀얼 출력을 중지합니다"
            }
        case .sleepPauseLog:
            switch lang {
            case .en: return "System entering sleep; pausing dual output smoothly"
            case .zhHans: return "系统即将休眠，正在平滑暂停双输出"
            case .zhHant: return "系統即將休眠，正在平滑暫停雙輸出"
            case .ja: return "スリープに入るためデュアル出力を一時停止します"
            case .ko: return "시스템 잠자기로 인해 듀얼 출력을 일시 중지합니다"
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
