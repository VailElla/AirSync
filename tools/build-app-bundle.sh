#!/usr/bin/env zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

INSTALL_TO_APPS=false
SIGN_IDENTITY="${AIRSYNC_SIGN_IDENTITY:--}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --install)
            INSTALL_TO_APPS=true
            shift
            ;;
        --sign)
            SIGN_IDENTITY="$2"
            shift 2
            ;;
        *)
            echo "Unknown option: $1" >&2
            echo "Usage: $0 [--install] [--sign <codesign-identity>]" >&2
            exit 1
            ;;
    esac
done

echo "Building AirSyncMenuBar (release)..."
swift build -c release --product AirSyncMenuBar

APP_DIR="$ROOT/build/AirSync.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

cp "$ROOT/.build/release/AirSyncMenuBar" "$APP_DIR/Contents/MacOS/AirSync"
cp "$ROOT/LICENSE" "$APP_DIR/Contents/Resources/LICENSE"
test -f "$APP_DIR/Contents/Resources/LICENSE"

# Generate native macOS AppIcon.icns
TMP_ICON_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_ICON_DIR"' EXIT
ICONSET="$TMP_ICON_DIR/AppIcon.iconset"
swift "$ROOT/tools/generate-icon.swift" "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP_DIR/Contents/Resources/AppIcon.icns"

# Generate localized InfoPlist.strings so macOS system TCC dialogs automatically match system language
for loc in en zh-Hans zh-Hant ja ko; do
    mkdir -p "$APP_DIR/Contents/Resources/${loc}.lproj"
done

cat > "$APP_DIR/Contents/Resources/en.lproj/InfoPlist.strings" <<'STR'
"NSAudioCaptureUsageDescription" = "AirSync captures system audio locally to play it synchronously on the selected speakers or headphones alongside Apple's native HomePod path. No audio is recorded or uploaded.";
"NSMicrophoneUsageDescription" = "AirSync briefly uses the microphone only when you click Mic Calibrate to measure arrival offset between HomePod and Mac speakers; the microphone is never active during playback.";
"NSLocalNetworkUsageDescription" = "AirSync discovers nearby HomePod and AirPlay speakers on your local network for display and one-click speaker switching.";
STR

cat > "$APP_DIR/Contents/Resources/zh-Hans.lproj/InfoPlist.strings" <<'STR'
"NSAudioCaptureUsageDescription" = "AirSync 需要本地捕获系统音频，以在所选扬声器或耳机上与 Apple 原生 HomePod 同步播放。不会录制或上传任何音频。";
"NSMicrophoneUsageDescription" = "AirSync 仅在你主动点击“麦克风校准”时短暂使用麦克风测量 HomePod 与 Mac 扬声器的到达时间差；正常播放期间绝不启用麦克风。";
"NSLocalNetworkUsageDescription" = "AirSync 需要访问局域网以发现附近的 HomePod / AirPlay 扬声器名称并支持一键切换输出。";
STR

cat > "$APP_DIR/Contents/Resources/zh-Hant.lproj/InfoPlist.strings" <<'STR'
"NSAudioCaptureUsageDescription" = "AirSync 需要於本機擷取系統音訊，以便在所選揚聲器或耳機上與 Apple 原生 HomePod 同步播放。不會錄製或上傳任何音訊。";
"NSMicrophoneUsageDescription" = "AirSync 僅在你主動點擊「麥克風校準」時短暫使用麥克風測量 HomePod 與 Mac 揚聲器的到達時間差；正常播放期間絕不啟用麥克風。";
"NSLocalNetworkUsageDescription" = "AirSync 需要存取區域網路以發現附近的 HomePod / AirPlay 揚聲器名稱並支援一鍵切換輸出。";
STR

cat > "$APP_DIR/Contents/Resources/ja.lproj/InfoPlist.strings" <<'STR'
"NSAudioCaptureUsageDescription" = "AirSync は Apple ネイティブの HomePod 再生と 選択したスピーカーまたはヘッドフォンを同期させるため、ローカルでシステム音声を取得します。録音や送信は一切行いません。";
"NSMicrophoneUsageDescription" = "AirSync は「マイク校正」を押した時のみ短時間マイクを使用して HomePod と Mac スピーカーの時間差を計測します。通常の再生中にマイクは使用しません。";
"NSLocalNetworkUsageDescription" = "AirSync はローカルネットワーク上の HomePod / AirPlay スピーカーを検出し、ワンクリックで出力を切り替えるために使用します。";
STR

cat > "$APP_DIR/Contents/Resources/ko.lproj/InfoPlist.strings" <<'STR'
"NSAudioCaptureUsageDescription" = "AirSync는 Apple 네이티브 HomePod 경로와 선택한 스피커 또는 헤드폰을 동기화하기 위해 로컬에서 시스템 오디오를 캡처합니다. 오디오를 녹음하거나 업로드하지 않습니다.";
"NSMicrophoneUsageDescription" = "AirSync는 '마이크 보정'을 클릭한 경우에만 잠시 마이크를 사용하여 HomePod와 Mac 스피커 간의 지연 차이를 측정합니다. 일반 재생 중에는 마이크를 사용하지 않습니다.";
"NSLocalNetworkUsageDescription" = "AirSync는 로컬 네트워크의 HomePod 및 AirPlay 스피커를 검색하고 원클릭으로 출력을 전환하기 위해 사용합니다.";
STR

cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>zh-Hans</string>
        <string>zh-Hant</string>
        <string>ja</string>
        <string>ko</string>
    </array>
    <key>CFBundleExecutable</key>
    <string>AirSync</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.airsync.native.menubar</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>AirSync</string>
    <key>CFBundleDisplayName</key>
    <string>AirSync</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.3.0</string>
    <key>CFBundleVersion</key>
    <string>17</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAudioCaptureUsageDescription</key>
    <string>AirSync captures system audio locally to play it synchronously on the selected speakers or headphones alongside Apple's native HomePod path. No audio is recorded or uploaded.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>AirSync briefly uses the microphone only when you click Mic Calibrate to measure arrival offset between HomePod and Mac speakers; the microphone is never active during playback.</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>AirSync discovers nearby HomePod and AirPlay speakers on your local network for display and one-click speaker switching.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_airplay._tcp</string>
    </array>
</dict>
</plist>
PLIST

echo "Signing bundle with identity: $SIGN_IDENTITY"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    codesign --force --deep --sign - --timestamp=none "$APP_DIR"
else
    codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_DIR"
fi
codesign --verify --deep --strict "$APP_DIR"
echo "Built signed bundle at: $APP_DIR"

if [[ "$INSTALL_TO_APPS" == "true" ]]; then
    DEST="/Applications/AirSync.app"
    # Stop existing AirSync instance gently if running before replacing bundle
    if pgrep -x AirSync >/dev/null 2>&1; then
        pkill -TERM -x AirSync || true
        sleep 0.5
    fi
    rm -rf "$DEST"
    ditto "$APP_DIR" "$DEST"
    codesign --verify --deep --strict "$DEST"
    echo "Installed signed app bundle to: $DEST"
fi
