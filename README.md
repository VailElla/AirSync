# AirSync — Native Mac + HomePod Dual-Output Audio Synchronizer

[English](README.md) | [简体中文](README_ZH.md)

[![macOS](https://img.shields.io/badge/macOS-15%2B%20%7C%2027.2%20Verified-blue.svg)](#requirements)
[![Swift](https://img.shields.io/badge/Swift-6.0%2B-orange.svg)](#build--installation)
[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-red.svg)](https://github.com/the-shop/mitnc/blob/main/LICENSE)

**AirSync** is a lightweight, native macOS menu bar app and CLI that lets you play audio **simultaneously and in acoustic sync** on your **Mac built-in speakers** and **Apple HomePod** — while preserving Apple's native HomePod AirPlay audio engine, system volume keys, and clean disconnect fallback.

> **Purely Native Design:** No custom AirPlay sender, no kernel/HAL audio driver installation, no SIP disabling, and no private AirPlay preference tampering. Audio uses public Apple frameworks (`CoreAudio`, Core Audio Process Tap `CATapDescription`, `Network`, `SwiftUI`, `ServiceManagement`).

> **PR #1 verification status:** The current identity, cancellation, calibration, HAL and DSP changes are documented in [the review report](docs/PR1_AUDIT.md). macOS CI and simulated results are reported separately from physical HomePod measurements. Existing `real-*.json` files describe the historical revision; the repaired revision still needs current-device acceptance. The old single-offset soak method cannot by itself establish signed alignment and has been replaced with three-offset checks.

---

## Key Features

- **Acoustically Time-Aligned Dual Playback (`P1-B` / `P1-A` / `P2`)**
  - Keeps HomePod on Apple's native output path; the historical macOS 27.2 setup reported a 48 kHz buffered realtime engine (`128f` / `2.67 ms`).
  - Bridges audio to Mac speakers via a **HomePod device-scoped Core Audio Process Tap** (`stream = 0`, excluding own PID) so macOS system alert sounds play once with **zero delayed echo**.
  - A nonblocking SPSC ring buffer, protected callback reservations, slow PI control and cubic Hermite ASRC compensate independent clock drift. Current simulated and physical evidence have separate acceptance gates.
  - Tracks macOS 27.2 adaptive `kAudioStreamPropertyLatency` shifts (`15,600f ↔ 17,760f`) automatically with click-free raised-cosine crossfades.
- **Synchronized & Independent System Volume Control**
  - Live **Master (Synced)**, **HomePod**, and **Mac** hardware volume sliders and independent mute controls (works both while syncing and while idle).
  - Switch live between **Synced** (volume keys & Master move both speakers while preserving individual balance offset) and **Separate** (control Mac and HomePod completely independently — because Process Tap is pre-mute, muting HomePod alone lets Mac continue playing cleanly).
  - One-click **Match** button aligns Mac and HomePod volumes instantly.
- **Three listening modes on one AirPlay connection**
  - After connecting a HomePod, choose **Mac Only**, **Dual Sync**, or **HomePod**. Mac Only confirms hardware mute on HomePod and bypasses the alignment delay. P1-B retains its approximately 25 ms ring buffer plus normal device latency. HomePod mode stops the local bridge and restores the previous mute while the same route is still active.
  - Start Dual Output follows an already-connected system AirPlay output in one click. AirSync optionally reads the undocumented AVFoundation system audio context to match a physical receiver ID with Bonjour. When that query is unavailable and HAL reports only “AirPlay”, it starts with automatic HAL delay. Acoustic calibration and trim on an unidentified connection apply to that session only. Named device profiles are kept separately.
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

- **macOS 15.0+** (historical device measurements used macOS 27.2 Build `26B118`, Apple Silicon M4 Pro; see the revision-specific verification status above)
- **Xcode 16+ / Swift 6.0+**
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

Released under the [MITNC-1.0 License](LICENSE). All source code in `Sources/` is clean-room Swift.
