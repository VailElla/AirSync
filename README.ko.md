<p align="center">
  <a href="./README.md">English</a> &nbsp;·&nbsp; <a href="./README.zh-CN.md">简体中文</a> &nbsp;·&nbsp; <a href="./README.zh-TW.md">繁體中文</a> &nbsp;·&nbsp; <a href="./README.ja.md">日本語</a> &nbsp;·&nbsp; <strong>한국어</strong><br>
  <a href="./README.es.md">Español</a> &nbsp;·&nbsp; <a href="./README.fr.md">Français</a> &nbsp;·&nbsp; <a href="./README.de.md">Deutsch</a> &nbsp;·&nbsp; <a href="./README.ru.md">Русский</a> &nbsp;·&nbsp; <a href="./README.pt-BR.md">Português</a>
</p>

[![AirSync for Mac and HomePod](docs/images/airsync.jpg)](https://github.com/VailElla/AirSync/releases/tag/v1.3.0)

# AirSync

**당신의 Mac 스피커와 HomePod를 함께 사용해 같은 곡을 재생하세요**. AirSync는 macOS 메뉴 표시줄에 있으며 기존 AirPlay 연결을 사용합니다. 볼륨 키로 두 스피커 모두를 조절하거나, 가장 가까이 있는 스피커만 음량을 줄이세요.

**[Mac용 다운로드](https://github.com/VailElla/AirSync/releases/download/v1.3.0/AirSync-1.3.0-macOS-universal.zip)** · [24초 중국어 데모 (MP4)](https://github.com/VailElla/AirSync/releases/download/v1.3.0/AirSync-24s-zh-CN.mp4) · [출시 노트 및 체크섬](https://github.com/VailElla/AirSync/releases/tag/v1.3.0) · [소스 빌드](#빌드-및-설치)

[![macOS](https://img.shields.io/badge/macOS-15%2B-blue.svg)](#요구-사항)
[![Swift](https://img.shields.io/badge/Swift-6.0%2B-orange.svg)](#빌드-및-설치)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

## 첫 재생

1. 다운로드 파일을 압축 해제한 뒤 **AirSync**을 Applications로 이동하고 열어 보세요. Mac의 메뉴 표시줄에서 노트북 및 스피커 아이콘을 찾아보세요.
2. **Control Center → Sound**에서 HomePod를 선택하세요. 기본적으로 AirSync는 AirPlay로 전환할 때 시작됩니다. 메뉴 표시줄에서 **Sync**을 선택할 수도 있습니다. 안내가 나오면 System Audio Recording을 허용하세요.
3. 볼륨 키로 두 스피커를 모두 제어하려면 **Synced**을 선택하거나, 각 스피커를 개별적으로 조정하려면 **Separate**을 선택하세요.

비트가 약간 떨어져 들린다면 음악과 영상을 일시 중지한 다음 **마이크 캘리브레이션**을 선택하세요. 일반 재생은 마이크를 끈 상태로 유지합니다. AirSync는 AirPlay와 일치하도록 로컬 재생을 지연시켜, AirPlay 자체의 지연 시간은 그대로 유지됩니다.

> 유니버설 버전는 Apple Silicon 및 Intel Mac을 지원합니다. 이는 임시 서명된 것이며 Apple에 의해 공증되지 않았습니다. macOS는 이를 차단할 수 있습니다. 아래에서 소스로 빌드할 수도 있습니다. 데모는 애니메이션 컨트롤과 파형을 사용합니다. 물리적 장치 테스트의 상태는 [검증 요약](#검증-요약)를 참조하십시오.

## 주요 특징

- **자동 재생 및 다중 출력 (메뉴 바)**
  - **AirPlay가 기본값일 때 자동 동기화**는 기본적으로 활성화되어 있습니다. AirSync는 시작 시와 출력이 변경될 때 기본 미디어 출력을 확인합니다. 수동으로 중지하면 해당 연결의 자동 재시작을 차단합니다. AirPlay를 다시 선택하거나 토글을 전환하여 재활성화하세요. 로그인 시 시작을 활성화하면 청취자가 항상 사용 가능하게 유지됩니다.
  - **동기화 대상**에서 호환되는 스피커와 유선, USB 또는 블루투스 출력의 임의 조합을 선택하세요. 모두 지우면 AirPlay만 남깁니다. 선택 항목은 장치 UID에 기억됩니다. 연결이 끊어진 장치는 제거할 때까지 선택 상태로 유지됩니다. 블루투스 지연 시간은 프로필에 따라 달라질 수 있습니다.
  - 두 P1 모드 모두 다중 출력을 지원합니다. 활성화된 각 출력에는 자체 볼륨 및 지연 슬라이더가 있습니다. 지연은 0.5ms 단위로 조정하세요. **Auto**는 해당 장치의 지연만 다시 계산하고 그 트림 및 저장된 보정을 지웁니다. 마이크 보정 또는 P2에는 로컬 출력 중 하나만 선택하세요.
  - **Sync to** 옆의 필터는 가상 및 집계 장치를 표시합니다. 선택된 장치는 계속 표시됩니다. 도움말을 보려면 섹션 제목 위로 가져가세요. 라우팅 옵션, 실시간 통계 및 로그를 보려면 **Diagnostics**를 확장하세요.
  - 다른 AirPlay 수신기도 자동 재생을 트리거합니다. 식별되지 않은 라우트는 세션 전용 지연 설정을 사용하고 이름이 지정된 HomePod 프로필은 건드리지 않은 채로 둡니다.

- **음향적으로 시간 정렬된 듀얼 재생 (`P1-B` / `P1-A` / `P2`)**
  - HomePod를 Apple의 네이티브 출력 경로에 유지함; 과거 macOS 27.2 설정에서는 48 kHz 버퍼링 실시간 엔진이 보고되었음 (`128f` / `2.67 ms`).
  - **HomePod 장치별 Core Audio Process Tap**을 통해 오디오를 Mac 스피커로 연결함 (`stream = 0`, 자신의 PID 제외)하여 다른 출력에서 시스템 알림이 중복되는 것을 방지함.
  - 비블록형 SPSC 링 버퍼, 보호된 콜백 예약, 느린 PI 제어 및 삼차 헤르미트 ASRC가 독립 클럭 왜곡을 보상함. 현재 시뮬레이션 및 물리적 증거에는 별도의 수용 게이트가 있음.
  - macOS 27.2의 적응형 `kAudioStreamPropertyLatency` 이동(`15,600f ↔ 17,760f`)을 클릭 없이 올린 코사인 크로스페이드로 자동으로 추적합니다.
- **동기화된 & 독립적인 시스템 볼륨 제어**
  - 동기화 중 Master 및 master mute는 AirPlay와 모든 활성 로컬 출력을 제어합니다. 각 출력에는 개별 제어도 있습니다. **Match**는 조정 가능한 출력을 AirPlay 볼륨에 맞춥니다.
  - **Synced** 모드에서는 시스템 볼륨 키가 활성 출력을 함께 조절하면서 그 상대 레벨을 유지합니다. **Separate** 모드에서는 볼륨 키가 기본 출력만 조절합니다.
- **하나의 AirPlay 연결에서 세 가지 청취 모드**
  - HomePod를 연결한 후 **Mac Only**, **Sync**, 또는 **HomePod**을 선택하세요. Mac Only는 HomePod의 하드웨어 음소거를 확인하고 정렬 지연을 우회합니다. P1-B는 약 25ms의 링 버퍼와 일반 장치 지연 시간을 그대로 유지합니다. HomePod 모드는 로컬 브리지를 중지하고, 동일한 경로가 여전히 활성인 동안 이전의 음소거 상태를 복원합니다.
  - Start Sync는 한 번의 클릭으로 이미 연결된 AirPlay 출력을 따라갑니다. AirSync는 선택적으로 문서화되지 않은 AVFoundation 시스템 오디오 컨텍스트를 읽어 물리적 수신기 ID를 Bonjour와 일치시킵니다. 그 쿼리가 사용할 수 없고 HAL이 단지 "AirPlay"만 보고할 경우, 자동 HAL 지연으로 시작합니다. 식별되지 않은 연결에서의 음향 보정 및 트림은 해당 세션에만 적용됩니다. 이름이 지정된 장치 프로필은 별도로 유지됩니다.
  - **Disconnect HomePod**는 시스템 출력을 선택된 로컬 스피커로 반환합니다.
- **선택적 한 번의 클릭 음향 마이크 보정**
  - 캘리브레이션 전 음악과 비디오를 일시 정지합니다. AirSync는 마이크를 열기 전에 선택된 출력을 재생 가능 여부를 확인합니다. 스피커 중 어느 하나가 볼륨이 10% 미만이라고 보고하면 해당 스피커를 지정하여 조정합니다. 측정 중에는 치프 간의 추가 재생과 치프가 감당할 수 있는 것보다 더 많은 신호가 있는지 확인합니다. 반복적으로 약한 마이크 측정 결과는 더 조용한 스피커를 약간 높이거나 마이크를 더 가까이 옮기도록 유도합니다. 거부된 측정은 이전 지연값을 유지합니다.
  - 요청 시 AirSync는 세 개의 검증된 지연 오프셋(+75, +125, +170 ms) 각각에서 두 번의 조용한 소리를 재생합니다. 반복되는 도착 시간이 일치하지 않거나 누락될 경우 그룹을 한 번 다시 시도하고, 결과가 일관된 지연을 확인할 때만 보정을 저장합니다. 병렬 도착이 세 오프셋 모두에서 동일한 소스로 먼저 일치할 경우, AirSync는 실현 가능한 네 번째 오프셋에서 도착 순서를 뒤집고 측정을 반복하여 직접 소리와 이후 반사 소리를 구별할 수 있습니다. 마이크는 측정 후 닫힙니다. 교정 및 수동 조정은 물리적 HomePod에 맞춰 이루어지며, 두 기기의 UID, 모드 및 오디오 포맷 모두 30일 후 만료되고, 연결 해제, 수면 또는 포맷 변경 시 무효화됩니다. 알 수 없는 레거시 전역 값은 재사용되지 않습니다.
  - 메뉴 표시줄 진단 정보는 Mac의 로컬 날짜, 시간 및 UTC 시차를 사용하여 `~/Library/Logs/AirSync/AirSync-YYYY-MM-DD.log`에 추가됩니다. 교정 진단 정보에는 시간 및 신호 통계가 포함됩니다. 마이크 샘플은 메모리에 유지됩니다.
  - **Auto HAL**은 현재 출력을 검사하고, 결과로 얻은 정렬이 지원될 경우 저장된 음향 시프트 및 수동 트림을 리셋합니다.
- **자동 시스템 언어 감지 (i18n)**
  - **영어**, **간체 중국어**, **繁體 중국어**, **일본어**, **한국어** 전반에서 macOS 시스템 언어를 자동으로 감지하며, `.lproj/InfoPlist.strings`를 통해 지역화된 macOS 시스템 TCC 허가 대화 상자도 포함됩니다. 앱 내 언어 전환기(`Follow System` 기본값)가 있습니다.

---

## 아키텍처 개요

AirSync는 로컬 재생을 위해 Core Audio Process Tap을 사용합니다. macOS가 AirPlay를 처리합니다. 설치할 가상 오디오 드라이버는 없으며 System Integrity Protection은 계속 활성화되어 있습니다.

```text
                        macOS System Audio
                                │
                 ┌──────────────┴──────────────┐
                 │ (untouched Default Output)  │ (HomePod device-scoped tap,
                 ▼                              │  stream=0, excluding own PID)
    Apple Native HomePod Path                  ▼
  (48 kHz, 128f, macOS 27.2          AirSync Local Bridge (P1)
   buffered realtime engine)         ├─ P1-B (Default): Tap-only -> Lock-Free SPSC Ring
                 │                   │     + Seqlock Timestamp Fill + Slow PI + Cubic ASRC
                 │                   │     + FractionalDelayLine + GainSmoother
                 │                   └─ P1-A: Single-Aggregate (HAL drift)
                 │                         + FractionalDelayLine + GainSmoother
                 ▼                             ▼
              HomePod                 MacBook Pro Speakers
                 └──── Acoustic Time Alignment ────┘
```

대체 경로 **P2** (`--mode p2`, 음소거 탭 + 비스택된 `BuiltIn + AirPlay` 집계)도 로컬 경로가 HomePod(`L_local > L_homepod`)보다 느린 환경에서 포함되어 있으며, 여기서는 P1이 물리적으로 음의 지연을 적용할 수 없습니다.

---

## 요구 사항

- **macOS 15.0+** (역사적 기기 측정값은 macOS 27.2 빌드 `26B118`, Apple Silicon M4 Pro를 사용했으며, 아래 검증 요약을 참조)
- **Xcode 16+ / Swift 6.0+** — 소스 빌드에만 적용
- **HomePod / HomePod mini** — 동일 Wi-Fi 네트워크에서
- **macOS 권한** (표준 macOS 프롬프트를 통해 투명하게 요청됨 — AirSync는 TCC를 절대 우회하지 않음):
  - **시스템 오디오 녹음** *(이중 출력 동기화에 필요): Mac 브리지용 로컬 시스템 오디오를 캡처)
  - **로컬 네트워크**: Bonjour `_airplay._tcp`를 통해 HomePod 인식을 탐지
  - 일반 AirPlay 출력을 위해서는 Control Center의 실제 수신기를 확인하고, 실시간 CLI 또는 soak 드라이버에 `--confirm-current-homepod`를 명시적으로 전달해야 함
  - **마이크** *(선택 사항)*: 명시적인 **마이크 캘리브레이션** 또는 음향 테스트 명령 시에만 엄격히 사용되며, 일반 재생 중에는 절대 사용되지 않습니다. 허가 프롬프트는 캘리브레이션 시간을 연장할 수 있습니다.

---

## 빌드 및 설치

```bash
# 1. Clone repository
git clone https://github.com/VailElla/AirSync.git
cd AirSync

# 2. Build all targets & run the full test suite (release)
swift build -c release
swift test -c release

# 3. Build & install AirSync.app into /Applications (optional: pass --sign "<Apple Development Identity>")
./tools/build-app-bundle.sh --install
open /Applications/AirSync.app
```

> **팁:** `--sign "<Your Apple Development Identity>"`을 전달하면 macOS TCC 권한이 재구축마다 일시적으로 다시 요청하는 대신 안정적으로 유지됩니다.

---

## CLI 사용법

### 1. 읽기 전용 HAL 및 클럭 기준선 탐침

```bash
.build/release/route-probe --outputs-only --processes
.build/release/route-probe --watch 15
```

### 2. 듀얼 출력 CLI (`airsync`)

```bash
# List physical HomePod IDs, then select the intended device explicitly
.build/release/airsync --list-homepods
export AIRSYNC_HOMEPOD_ID="AA:BB:CC:DD:EE:FF" # replace with the selected device ID

# Recommended P1-B (decoupled lock-free SPSC ring + slow PI + cubic Hermite ASRC)
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-ring --delay-ms auto --calibrate

# Alternative P1-A (single-aggregate with HAL drift correction; software ASRC disabled)
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-single --delay-ms auto

# Fine acoustic trim (ms), custom local gain & JSONL telemetry
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-ring --delay-ms auto --trim-ms -0.5 --gain 0.85 --telemetry-jsonl /tmp/airsync.jsonl

# Fallback P2 (muted tap + dual-slot aggregate; supports delaying HomePod if L_local > L_homepod)
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p2 --delay-ms auto

# Accelerated 60-minute DSP drift / jitter / reconnect simulation
.build/release/airsync --simulate-60m --json-out /tmp/m2-sim-60m.json
```

### 3. 음향 보정 및 장시간 연속 테스트 도구

```bash
# Single-device acoustic baselines
.build/release/acoustic-bench --target builtin --reps 5 --amplitude 0.25
.build/release/acoustic-bench --target airplay --reps 5 --amplitude 0.30

# Reproducible continuous real-device soak with periodic non-restarting acoustic checks
caffeinate -i python3 tools/soak-driver.py --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-ring --duration-sec 3660 \
    --probe-interval-sec 600 --calibrate \
    --out-json /tmp/soak-60m.json --telemetry-jsonl /tmp/soak-60m.jsonl
```

---

## 검증 요약

[GitHub Actions](https://github.com/VailElla/AirSync/actions/workflows/ci.yml)는 커밋별로 빌드와 회귀 테스트를 보고합니다. 과거 단일 오프셋 측정값은 도착 오차의 부호를 확인할 수 없습니다. 현재 도구는 세 가지 오프셋을 확인합니다.

Revision별 증거와 재현 단계는 [docs/PR1_AUDIT.md](docs/PR1_AUDIT.md)에 유지되어 있습니다. 역사적 장치 측정값과 아키텍처 연구는 [docs/VALIDATION.md](docs/VALIDATION.md) 및 [docs/RESEARCH.md](docs/RESEARCH.md)에 남아 있습니다.

| 증거 등급 | 범위 |
|---|---|
| `MACOS_CI` | 릴리스 빌드/테스트, Thread Sanitizer, 번들 서명, 인터리브된 시뮬레이션 타이밍; 정확한 커밋과 리뷰 보고서에서 실행되는 Actions을 참조하십시오. |
| `SIMULATED` | 라우팅 정체/취소 모델, 라이프사이클 및 동시 DSP 회귀 테스트, 결정론적 드리프트/지터 워크로드, 증거 게이트 부정 사례. |
| `REAL_DEVICE` | 역사적 녹음 데이터만; 현재 리비전 라우팅, 음향 정렬, CPU/RSS, 재연결 및 수면/깨어남은 `NOT_VERIFIED` 상태로 유지됩니다. |

이제 장시간 연속 테스트 도구는 신선한 연속적인 텔레메트리를 필요로 하며, 입력/출력 콜백을 발전시키고, 요청된 모든 테스트를 수행하며, 80/120/160 ms 프로브 오프셋이 확인되었고, 세 오프셋 전반에 걸쳐 일관된 부호화된 잔차를 보여줍니다. 각 캡처에서는 최대 6개의 피크를 5 ms 간격으로 유지합니다. 여러 경로가 일치할 경우, 도구는 최대 80 ms의 역 단계를 요청하고, 렌더링된 지연을 확인하며, 역 테스트를 잔차 분포에 포함합니다. 해결되지 않은 에코는 검증에 실패합니다. 누락되었거나 실패한 증거는 0이 아닌 상태를 반환합니다. 과거 단일 오프셋 요약은 이 검증을 대체할 수 없습니다.

---

## 알려진 한계

- **AirPlay 기본 지연 시간은 AirPlay에 내재적입니다:** AirSync는 Mac 스피커를 HomePod의 네이티브 버퍼링 지연 시간과 일치하도록 맞춥니다 (`~325–370 ms`). 음악 및 지연 시간 보정된 비디오에 적합하며, 트위치 게임이나 라이브 악기 모니터링에는 적합하지 않습니다.
- **FairPlay DRM 스트림:** 보호된 DRM 재생(예: Apple TV+)은 macOS의 설계상 Core Audio Process Taps에 의해 침묵 상태가 될 수 있습니다.
- **비활성화된 HomePod:** Control Center → Sound에서 선택하세요.

---

## 라이선스

[MIT 라이선스](LICENSE)에 따라 배포됨. `Sources/` 내의 모든 소스 코드는 클린룸 스위프트입니다.
