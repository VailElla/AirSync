<p align="center">
  <strong>English</strong> &nbsp;·&nbsp; <a href="./README.zh-CN.md">简体中文</a> &nbsp;·&nbsp; <a href="./README.zh-TW.md">繁體中文</a> &nbsp;·&nbsp; <a href="./README.ja.md">日本語</a> &nbsp;·&nbsp; <a href="./README.ko.md">한국어</a><br>
  <a href="./README.es.md">Español</a> &nbsp;·&nbsp; <a href="./README.fr.md">Français</a> &nbsp;·&nbsp; <a href="./README.de.md">Deutsch</a> &nbsp;·&nbsp; <a href="./README.ru.md">Русский</a> &nbsp;·&nbsp; <a href="./README.pt-BR.md">Português</a>
</p>

[![AirSync for Mac and HomePod](docs/images/airsync.jpg)](https://github.com/VailElla/AirSync/releases/tag/v1.3.0)

# AirSync

Play the same song through **your Mac speakers and HomePod together**. AirSync lives in the macOS menu bar and uses your existing AirPlay connection. Adjust both speakers with the volume keys or turn down just the one closest to you.

**[Download for Mac](https://github.com/VailElla/AirSync/releases/download/v1.3.0/AirSync-1.3.0-macOS-universal.zip)** · [24-second demo in Chinese (MP4)](https://github.com/VailElla/AirSync/releases/download/v1.3.0/AirSync-24s-zh-CN.mp4) · [Release notes and checksums](https://github.com/VailElla/AirSync/releases/tag/v1.3.0) · [Build from source](#build--installation)

[![macOS](https://img.shields.io/badge/macOS-15%2B-blue.svg)](#requirements)
[![Swift](https://img.shields.io/badge/Swift-6.0%2B-orange.svg)](#build--installation)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

## First playback

1. Unzip the download, move **AirSync** to Applications and open it. Look for the laptop and speaker icon in your Mac’s menu bar.
2. Select your HomePod in **Control Center → Sound**. By default, AirSync starts when you switch to AirPlay. You can also choose **Sync** in the menu bar. Allow System Audio Recording when prompted.
3. Choose **Synced** to control both speakers with the volume keys or **Separate** to adjust each speaker independently.

If the beats sound slightly apart, pause music and video, then choose **Mic Calibrate**. Normal playback leaves the microphone off. AirSync delays local playback to match AirPlay, so AirPlay’s own latency remains.

> The universal download supports Apple silicon and Intel Macs. It is ad hoc signed and has not been notarized by Apple. macOS may block it. You can also build from source below. The demo uses animated controls and waveforms. See the [validation summary](#validation-summary) for the status of physical device testing.

## Key Features

- **Automatic playback and multiple outputs (menu bar)**
  - **Sync automatically when AirPlay is the default** is enabled by default. AirSync checks the default media output at launch and when it changes. Stopping manually suppresses automatic restart for that connection. Select AirPlay again or cycle the toggle to rearm it. Enable launch at login to keep the listener available.
  - In **Sync to**, check any combination of compatible speakers and wired, USB or Bluetooth outputs. Clear all to leave only AirPlay. Choices are remembered by device UID. Disconnected devices stay checked until you remove them. Bluetooth latency may vary by profile.
  - Both P1 modes support multiple outputs. Each active output has its own volume and delay sliders. Adjust delay in 0.5 ms steps. **Auto** recalculates only that device’s delay and clears its trim and saved calibration. Select only one local output for microphone calibration or P2.
  - The filter next to **Sync to** reveals virtual and aggregate devices. Selected devices stay visible. Hover over section titles for help. Expand **Diagnostics** for routing options, live statistics and logs.
  - Other AirPlay receivers also trigger automatic playback. Unidentified routes use session-only delay settings and leave named HomePod profiles untouched.

- **Acoustically Time-Aligned Dual Playback (`P1-B` / `P1-A` / `P2`)**
  - Keeps HomePod on Apple's native output path; the historical macOS 27.2 setup reported a 48 kHz buffered realtime engine (`128f` / `2.67 ms`).
  - Bridges audio to Mac speakers via a **HomePod device-scoped Core Audio Process Tap** (`stream = 0`, excluding own PID) to avoid duplicating system alerts from other outputs.
  - A nonblocking SPSC ring buffer, protected callback reservations, slow PI control and cubic Hermite ASRC compensate independent clock drift. Current simulated and physical evidence have separate acceptance gates.
  - Tracks macOS 27.2 adaptive `kAudioStreamPropertyLatency` shifts (`15,600f ↔ 17,760f`) automatically with click-free raised-cosine crossfades.
- **Synchronized & Independent System Volume Control**
  - During sync, Master and master mute control AirPlay and all active local outputs. Each output also has individual controls. **Match** sets adjustable outputs to the AirPlay volume.
  - In **Synced** mode, system volume keys adjust active outputs together while preserving their relative levels. In **Separate** mode, volume keys adjust the default output only.
- **Three listening modes on one AirPlay connection**
  - After connecting a HomePod, choose **Mac Only**, **Sync**, or **HomePod**. Mac Only confirms hardware mute on HomePod and bypasses the alignment delay. P1-B retains its approximately 25 ms ring buffer plus normal device latency. HomePod mode stops the local bridge and restores the previous mute while the same route is still active.
  - Start Sync follows an already-connected system AirPlay output in one click. AirSync optionally reads the undocumented AVFoundation system audio context to match a physical receiver ID with Bonjour. When that query is unavailable and HAL reports only “AirPlay”, it starts with automatic HAL delay. Acoustic calibration and trim on an unidentified connection apply to that session only. Named device profiles are kept separately.
  - **Disconnect HomePod** returns system output to the selected local speakers.
- **Optional One-Click Acoustic Mic Calibration**
  - Pause music and video before calibrating. AirSync checks the selected output for playback before opening the microphone. If either speaker reports a volume below 10%, it names the speaker to adjust. During measurement it checks for extra playback between chirps and for more signal than a chirp can account for. Repeatedly faint microphone measurements prompt you to raise the quieter speaker slightly or move the microphone closer. A rejected measurement keeps your previous delay.
  - On request, AirSync plays two quiet chirps at each of three verified delay offsets (+75, +125 and +170 ms). It retries a group once if the repeated arrivals disagree or are missing, and saves a correction only when the results identify a consistent delay. If parallel arrivals fit all three offsets with the same speaker first, AirSync can reverse the arrival order at a realizable fourth offset and repeat the measurement to distinguish direct sound from a later reflection. The microphone closes after measurement. Calibration and manual trim are scoped to the physical HomePod, both device UIDs, mode and audio format, expire after 30 days, and are invalidated on disconnect, sleep or format change. Unknown legacy global values are not reused.
  - Menu bar diagnostics are appended to `~/Library/Logs/AirSync/AirSync-YYYY-MM-DD.log` using the Mac’s local date, time and UTC offset. Calibration diagnostics contain timings and signal statistics. Microphone samples stay in memory.
  - **Auto HAL** probes the current outputs and resets the saved acoustic offset and manual trim when the resulting alignment is supported.
- **Automatic System Language Detection (i18n)**
  - Automatically detects your macOS system language across **English**, **简体中文**, **繁體中文**, **日本語**, and **한국어** (including localized macOS system TCC permission dialogs via `.lproj/InfoPlist.strings`), with an in-app language switcher (`Follow System` default).

---

## Architecture Overview

AirSync uses a Core Audio Process Tap for local playback. macOS handles AirPlay. There is no virtual audio driver to install, and System Integrity Protection stays enabled.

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

Fallback route **P2** (`--mode p2`, muted tap + non-stacked `BuiltIn + AirPlay` aggregate) is also included for environments where the local path is slower than HomePod (`L_local > L_homepod`), where P1 physically cannot apply negative delay.

---

## Requirements

- **macOS 15.0+** (historical device measurements used macOS 27.2 Build `26B118`, Apple Silicon M4 Pro; see the validation summary below)
- **Xcode 16+ / Swift 6.0+** for source builds only
- **HomePod / HomePod mini** on the same Wi-Fi network
- **macOS Permissions** (requested transparently via standard macOS prompts — AirSync never bypasses TCC):
  - **System Audio Recording** *(required for dual-output sync)*: captures local system audio for the Mac bridge.
  - **Local Network**: discovers HomePod identities via Bonjour `_airplay._tcp`.
  - For a generic AirPlay output, verify the actual receiver in Control Center and explicitly pass `--confirm-current-homepod` to the live CLI or soak driver.
  - **Microphone** *(optional)*: used strictly during explicit **Mic Calibrate** or acoustic test commands and never during normal playback. Permission prompts can extend calibration time.

---

## Build & Installation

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

> **Tip:** Passing `--sign "<Your Apple Development Identity>"` keeps macOS TCC permissions stable across rebuilds instead of ad-hoc re-prompting.

---

## CLI Usage

### 1. Read-Only HAL & Clock Baseline Probe

```bash
.build/release/route-probe --outputs-only --processes
.build/release/route-probe --watch 15
```

### 2. Dual-Output CLI (`airsync`)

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

### 3. Acoustic Calibration & Soak Tooling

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

## Validation Summary

[GitHub Actions](https://github.com/VailElla/AirSync/actions/workflows/ci.yml) reports builds and regression tests by commit. Historical single-offset measurements cannot establish the sign of the arrival error. The current tooling checks three offsets.

Revision-specific evidence and reproduction steps are maintained in [docs/PR1_AUDIT.md](docs/PR1_AUDIT.md). Historical device measurements and architecture research remain in [docs/VALIDATION.md](docs/VALIDATION.md) and [docs/RESEARCH.md](docs/RESEARCH.md).

| Evidence class | Scope |
|---|---|
| `MACOS_CI` | Release build/tests, Thread Sanitizer, bundle signature, interleaved simulation timing; see the exact commit and Actions run in the review report. |
| `SIMULATED` | Routing identity/cancellation models, lifecycle and concurrent DSP regression tests, deterministic drift/jitter workloads, evidence-gate negative cases. |
| `REAL_DEVICE` | Historical recordings only; current-revision routing, acoustic alignment, CPU/RSS, reconnect and sleep/wake remain `NOT_VERIFIED`. |

The soak tool now requires fresh continuous telemetry, advancing input/output callbacks, all requested trials, confirmed 80/120/160 ms probe offsets, and consistent signed residuals across the three offsets. Each capture retains up to six peaks with 5 ms separation. When multiple paths fit, the tool requests a reverse step of up to 80 ms, checks its rendered delay, and includes the reverse trials in the residual distribution. Unresolved echoes fail verification. Missing or failed evidence returns a nonzero status. Historical single-offset summaries cannot substitute for this validation.

---

## Known Limitations

- **AirPlay baseline latency is inherent to AirPlay:** AirSync aligns Mac speakers to match HomePod's native buffered latency (`~325–370 ms` on macOS 27.2 + HomePod 2). Great for music and latency-compensated video, not intended for twitch gaming or live instrument monitoring.
- **FairPlay DRM streams:** Protected DRM playback (e.g., Apple TV+) may yield silence to Core Audio Process Taps by macOS design.
- **Dormant HomePod:** Select it in Control Center → Sound.

---

## License

Released under the [MIT License](LICENSE). All source code in `Sources/` is clean-room Swift.
