# AGENTS.md — AirSync Handoff & Experimental Reproduction Guide

## Local Mac checks only

Run all macOS builds and checks on the local Mac. Never enable hosted macOS jobs or dispatch remote checks. From a clean committed checkout run `./tools/check-macos.sh` before merge. See [local validation](docs/VALIDATION.md) for prerequisites and evidence. Keep logs and HAL device identifiers local. Reserve `MACOS_CI` for historical results.

## PR #1 review handoff (2026-11-28)

Read [docs/PR1_AUDIT.md](docs/PR1_AUDIT.md) for the current identity, lifecycle, calibration and DSP changes and revision-specific evidence. The hardware milestones below were already recorded at `f04cb8cb53035995ec64c7791c2d2a0699d41c4a`; they are historical, not proof for the repaired revision. The original single-offset soak acceptance is insufficient to disambiguate signed arrival error, so its acoustic conclusions require revalidation using the current three-offset tool. Preserve the original raw files.

Current-review physical HomePod routing, audio quality, acoustic synchronization, CPU/RSS, physical reconnect and sleep/wake remain `NOT_VERIFIED` until executed on a real Mac and HomePod. Report `LOCAL_MACOS`, `SIMULATED` and `REAL_DEVICE` separately. Never substitute the first AirPlay device or a generic UID for confirmation of the selected physical receiver. Unknown pending AX actions block further automatic route writes until native-picker confirmation.

## Historical R&D Status (2026-11-28)

- **Repository:** `<repo-root>` (Swift 6 SPM package, macOS 27.2 Build `26B118`, Apple M4 Pro `Mac16,7`, HomePod 2 (`HomePod-2`) `AudioAccessory6,1` / OS `27.2.1`)
- **Milestones Completed:**
  - **M0 (HAL/mDNS/Clock Baseline):** Complete on real hardware (`REAL_DEVICE`). Confirmed stock macOS 27.2 engine reports `48 kHz`, `bufferFrames = 128`, adaptive `streamLatency = 15,600f (325 ms) ↔ 17,760f (370 ms)`, `fex` bit 96 = `True`, `nan0` interface present, real relative clock drift = **`+9.18 ppm`**, exact non-overlapping `mOutputTime - inNow` semantics (`2.68 ms` AirPlay, `11.66 ms` BuiltIn).
  - **M1 (Route Verification):** Complete on real hardware (`REAL_DEVICE`). P0 6-case matrix evaluated and rejected (breaks master volume keys, no acoustic delay trim). P1-A (`p1SingleAggregate`), P1-B (`p1DecoupledRing`), and P2 (`p2MutedFanOut`) verified live. Proved Process Tap is **pre-volume, pre-mute** (`peak=0.250–0.257` across `vol=6/15/muted`) and switched `CATapDescription` to **HomePod device-scoped stream (`deviceUID = homepodUID, stream = 0`)**, eliminating the `+353.4 ms` system alert double-echo on `BuiltInSpeakerDevice` (`docs/evidence/real-m3-alert-device-scoped-tap.json`).
  - **M2 (Sync Engine & Acoustic Calibration):** Complete & verified on real hardware (`REAL_DEVICE`) + **26/26 unit/regression tests**:
    - Built-in optional on-demand two-offset acoustic calibrator (`AcousticCalibrator`, `/usr/bin/afplay` external PID so self-excluding tap captures chirp + temporary mic closed immediately on exit, `0.02–0.08 ms` step consistency live).
    - 3-min head-to-head live compare (`n=10` each): P1-A `|res| P50=0.85 ms, P95=1.68 ms`; P1-B **`|res| P50=0.73 ms, P95=0.77 ms, Max=0.77 ms`**.
    - **Full 61-minute (`3,660.63 s`) uninterrupted real-device P1-B soak (`docs/evidence/real-soak-60m-p1-ring.json`):** **`0` underruns**, **`0` overruns**, `344,243` tap callbacks (`98.92%` live music), `ringFillMs = 24.992 ± 0.217 ms`, `n=40` real dual-peak acoustic trials across 8 checkpoints: **`|res| P50 = 0.439 ms, P95 = 2.569 ms` (`≤ 5 ms` PASS), `Max = 2.704 ms`**, drift slope **`-0.076 ms/hr`** (`>430×` suppression vs `+33.0 ms/hr`), HomePod extra latency delta **`+0.007 ms` P50 / `+0.29 ms` P95**.
  - **M3 (CLI, MenuBarExtra, Resilience & Tooling):** Complete. `AirSyncMenuBar` includes optional `"Mic Calibrate"` flow wired via `SyncEvent.calibrationRequested`, live `baseDelayMs` sync via `onBaseDelayChanged`, and reused `ISO8601DateFormatter`. `DualOutputEngine` / `SyncStateMachine` enforce live-output device checks (`isAlive && outputChannels > 0`), transient reconnect failure recovery into `.fallbackLocalOnly` with bounded retry backoff, `nowHT > prevHT` guard, and `p1RingConsumerIOProc` startup gate (`tapCallbacks >= 2`). Live volume/mute sweep + restore and `build/AirSync.app` strict codesign/launch/clean-exit verified (`docs/evidence/real-m3-volume-alerts-app.json`).
- **Remaining Hardware-Manual / Interactive Checks (`NOT_VERIFIED`):**
  1. 10× physical HomePod disconnect/reconnect cycles (toggling physical HomePod power/Wi-Fi; not automated to avoid severing Mac `en0` or losing default HomePod route without private `AVOutputContext` entitlement; `15/15` + transient retry verified `SIMULATED`).
  2. Interactive `build/AirSync.app` popover click-through & physical lid sleep/wake test.
  3. FairPlay DRM (Apple TV+) silence confirmation, interactive browser/video lip-sync, and non-default `AirPlay` HAL enumerability.

## Quick Commands

```bash
# 1. Build & run the complete unit/regression suite (release)
swift test -c release

# 2. Read-only environment + HAL + 12s dual-clock probe (no TCC needed)
./tools/probe-env.sh

# 3. Accelerated 60-minute DSP & state-machine simulation (no TCC needed)
.build/release/airsync --simulate-60m --json-out /tmp/airsync-current-simulation.json

# 4. Build & install signed MenuBarExtra app bundle to /Applications/AirSync.app
./tools/build-app-bundle.sh --install

# 5. Live dual-output with optional one-shot acoustic calibration
.build/release/airsync --list-homepods
export AIRSYNC_HOMEPOD_ID="AA:BB:CC:DD:EE:FF" # replace with the selected device ID
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-ring --delay-ms auto --calibrate

# 6. Reproducible continuous real-device soak with periodic acoustic checks
caffeinate -i python3 tools/soak-driver.py --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --mode p1-ring --duration-sec 3660 \
    --probe-interval-sec 600 --calibrate \
    --out-json /tmp/airsync-current-soak.json \
    --telemetry-jsonl /tmp/soak-60m.jsonl
```

## Critical Guardrails for Next Session

1. **Never put CoreAudio IOProc or `DispatchSourceSignal` closures inside `@MainActor` (including Swift 6 top-level `main.swift`)** — always use C-convention functions or explicit `nonisolated` factories (Swift 6 runtime asserts `DispatchMainExecutor` and traps with `SIGTRAP` on background/RT threads).
2. **Always run `AudioDeviceCreateIOProcID` / `AudioDeviceStart` off `@MainActor`** — macOS 27.2 blocks synchronously inside `AudioDeviceCreateIOProcID` while awaiting TCC approval.
3. **Never double-apply drift compensation** — when `kAudioSubTapDriftCompensationKey` is `true` (`p1SingleAggregate`), software ASRC must remain bypassed (`halDriftCorrectionActive = true`).
4. **Always scope `CATapDescription` to `homepodUID` (`stream = 0`, `isMixdown = false`)** when targeting HomePod — global taps capture `DefaultSystemOutputDevice` (`BuiltInSpeakerDevice`) and cause a `+350 ms` echo on macOS alert sounds.
5. **Never switch `DefaultOutputDevice` away from `AirPlay` without a verified return path** — `AVOutputContext` system re-routing requires a private Apple entitlement; preserve the user's live HomePod connection. Restore volume only for the still-owned verified UID; never restore a captured value to whichever receiver happens to be default at exit.
6. **Respect low-volume testing & TCC boundaries** — keep calibration chirp amplitude low (`0.20–0.30`), never open the microphone during normal playback, never bypass TCC/DRM, and never modify `com.apple.airplay` root preferences in production.
