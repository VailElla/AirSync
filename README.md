# AirSync — Native Mac + HomePod Dual-Output Audio Synchronizer

[English](README.md) | [简体中文](README_ZH.md)

[![macOS](https://img.shields.io/badge/macOS-15%2B%20%7C%2027.2%20Verified-blue.svg)](#requirements)
[![Swift](https://img.shields.io/badge/Swift-6.0%2B-orange.svg)](#build--installation)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

**AirSync** is a lightweight, native macOS menu bar app and CLI that lets you play audio **simultaneously and in acoustic sync** on your **Mac built-in speakers** and **Apple HomePod** — while preserving Apple's native HomePod AirPlay audio engine, system volume keys, and clean disconnect fallback.

> **Purely Native Design:** No custom AirPlay sender, no kernel/HAL audio driver installation, no SIP disabling, and no private AirPlay preference tampering. Built strictly with public Apple frameworks (`CoreAudio`, Core Audio Process Tap `CATapDescription`, `Network`, `SwiftUI`, `ServiceManagement`, and optional `AXUIElement`).

---

## Key Features

- **Acoustically Time-Aligned Dual Playback (`P1-B` / `P1-A` / `P2`)**
  - Keeps HomePod on Apple's native macOS 27.2 48 kHz buffered realtime engine (`128f` / `2.67 ms`) with near-zero added HomePod latency (`+0.007 ms` P50 verified in a 61-minute live soak).
  - Bridges audio to Mac speakers via a **HomePod device-scoped Core Audio Process Tap** (`stream = 0`, excluding own PID) so macOS system alert sounds play once with **zero delayed echo**.
  - Lock-free seqlock SPSC ring buffer + slow PI + cubic Hermite ASRC eliminates independent clock drift (`-0.076 ms/hr` measured over 61 minutes, `0` underruns, `0` overruns, `|res| P50 = 0.44 ms`, `P95 = 2.57 ms`).
  - Tracks macOS 27.2 adaptive `kAudioStreamPropertyLatency` shifts (`15,600f ↔ 17,760f`) automatically with click-free raised-cosine crossfades.
- **Synchronized & Independent System Volume Control**
  - Live **Master (Synced)**, **HomePod**, and **Mac** hardware volume sliders and independent mute controls (works both while syncing and while idle).
  - Switch live between **Synced** (volume keys & Master move both speakers while preserving individual balance offset) and **Separate** (control Mac and HomePod completely independently — because Process Tap is pre-mute, muting HomePod alone lets Mac continue playing cleanly).
  - One-click **Match** button aligns Mac and HomePod volumes instantly.
- **Zero-Disconnect Tri-Mode Switching & Graceful Cold-Start Takeover**
  - Once HomePod is mounted, switch instantaneously between **Mac Only** (keeps HomePod mounted & muted via pre-mute Process Tap while bypassing local delay to `0 ms` and forwarding keyboard volume keys to Mac), **Dual Sync** (acoustically aligned Mac + HomePod), and **HomePod** (stops local bridge for zero CPU) with **zero reconnect lag and zero Accessibility prompts**.
  - Includes a secondary **Disconnect HomePod** button to switch macOS Default Output completely back to Mac speakers whenever desired (e.g., low-latency gaming).
  - Automatically discovers nearby HomePods via Bonjour (`_airplay._tcp`, `NWBrowser`). For dormant HomePods not yet mounted in CoreAudio HAL, defaults to **Graceful Auto-Takeover** (opens Sound Settings with zero Accessibility prompts and automatically takes over the instant HomePod mounts), while retaining optional **Accessibility one-click auto-switch** (`AXUIElement`) for power users who opt in.
- **Optional One-Click Acoustic Mic Calibration**
  - Built-in two-offset chirp correlator measures exact physical speaker-to-mic arrival offset in ~5 seconds, persists your calibrated offset per mode, and closes the microphone immediately afterward (never opens the mic during normal playback).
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

- **macOS 15.0+** (extensively verified on macOS 27.2 Build `26B118`, Apple Silicon M4 Pro)
- **Xcode 16+ / Swift 6.0+**
- **HomePod / HomePod mini** on the same Wi-Fi network
- **macOS Permissions** (requested transparently via standard macOS prompts — AirSync never bypasses TCC):
  - **System Audio Recording** *(required for dual-output sync)*: captures local system audio for the Mac bridge.
  - **Local Network** *(recommended)*: discovers nearby HomePod names via Bonjour `_airplay._tcp`.
  - **Accessibility** *(optional)*: enables one-click waking/switching to dormant HomePods not yet mounted in CoreAudio HAL.
  - **Microphone** *(optional)*: used strictly during manual **Mic Calibrate** (~5 s) and never during normal playback.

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
# Recommended P1-B (decoupled lock-free SPSC ring + slow PI + cubic Hermite ASRC)
.build/release/airsync --mode p1-ring --delay-ms auto --calibrate

# Alternative P1-A (single-aggregate with HAL drift correction; software ASRC disabled)
.build/release/airsync --mode p1-single --delay-ms auto

# Fine acoustic trim (ms), custom local gain & JSONL telemetry
.build/release/airsync --mode p1-ring --delay-ms auto --trim-ms -0.5 --gain 0.85 --telemetry-jsonl /tmp/airsync.jsonl

# Fallback P2 (muted tap + dual-slot aggregate; supports delaying HomePod if L_local > L_homepod)
.build/release/airsync --mode p2 --delay-ms auto

# Accelerated 60-minute DSP drift / jitter / reconnect simulation
.build/release/airsync --simulate-60m --json-out /tmp/m2-sim-60m.json
```

### 3. Acoustic Calibration & Soak Tooling

```bash
# Single-device acoustic baselines
.build/release/acoustic-bench --target builtin --reps 5 --amplitude 0.25
.build/release/acoustic-bench --target airplay --reps 5 --amplitude 0.30

# Reproducible continuous real-device soak with periodic non-restarting acoustic checks
caffeinate -i python3 tools/soak-driver.py --mode p1-ring --duration-sec 3660 \
    --probe-interval-sec 600 --calibrate \
    --out-json /tmp/soak-60m.json --telemetry-jsonl /tmp/soak-60m.jsonl
```

---

## Validation Summary

Full real-hardware evidence and architecture research are documented in [docs/RESEARCH.md](docs/RESEARCH.md) and [docs/VALIDATION.md](docs/VALIDATION.md):

| Metric | Verified Result (`REAL_DEVICE`) |
|---|---|
| 61-Minute Uninterrupted P1-B Soak (`3,660.6 s`) | **`0` underruns**, **`0` overruns**, `344,243` callbacks |
| Acoustic Arrival Error (`n = 40`, 8 checkpoints) | **`\|res\| P50 = 0.439 ms`**, **`P95 = 2.569 ms`** (`≤ 5 ms`), `Max = 2.704 ms` |
| Long-Term Drift Slope | **`-0.076 ms/hr`** (`>430×` suppression vs `+33.0 ms/hr` uncompensated) |
| Extra HomePod Latency Delta | **`+0.007 ms` P50** / **`+0.29 ms` P95** |
| System Alert Double-Echo | **Eliminated** (`3/3` single peak at `58.31 ms` via device-scoped tap) |
| Unit & Regression Tests (`swift test -c release`) | **All passing** (`DSP`, `ClockDrift`, `SyncStateMachine`, `VolumeSyncMath`, `Bonjour`/`L10n`) |

---

## Known Limitations

- **AirPlay baseline latency is inherent to AirPlay:** AirSync aligns Mac speakers to match HomePod's native buffered latency (`~325–370 ms` on macOS 27.2 + HomePod 2). Great for music and latency-compensated video, not intended for twitch gaming or live instrument monitoring.
- **FairPlay DRM streams:** Protected DRM playback (e.g., Apple TV+) may yield silence to Core Audio Process Taps by macOS design.
- **Dormant HomePod switching:** macOS restricts system-wide `AVOutputContext` AirPlay routing to private Apple entitlements; waking a dormant HomePod not yet present in CoreAudio HAL therefore relies on standard user-authorized Accessibility (`AXUIElement`) automation of Control Center / Sound Settings.

---

## License

Released under the [MIT License](LICENSE). All source code in `Sources/` is clean-room Swift.
