# Validation Report (`docs/VALIDATION.md`)

## Local Mac checks

Run macOS verification only on the local Mac. Do not trigger GitHub Actions or other remote runners. Use a clean checkout with the full Git history, Xcode and Swift 6, Python 3 and codesign. From the repository root run

```sh
./tools/check-macos.sh
```

The command exports HEAD and baseline `f04cb8c` into temporary directories and removes them on exit. It checks the Release build and tests, Python tooling, nine CLI rejection paths, help output and read-only HAL enumeration. Thread Sanitizer skips the long single-threaded drift test covered by Release. Seven interleaved performance runs compare the same benchmark harness on both revisions. The final step builds and verifies a signed bundle without installing it.

A nonzero exit stops validation. Inspect the printed `build/local-macos.*` directory for logs and JSON. Only a complete run writes `PASS` with the tested commit. Keep raw evidence local because HAL output can identify devices. Report the SHA and summarize `LOCAL_MACOS`, `SIMULATED` and `REAL_DEVICE` separately. Physical HomePod behavior needs separate hardware testing.

## PR #1 revision boundary

The measurements below belong to baseline `f04cb8cb53035995ec64c7791c2d2a0699d41c4a`. The PR #1 review ran on Linux and GitHub macOS CI without a physical Mac/HomePod execution channel. [PR1_AUDIT.md](PR1_AUDIT.md) records the changes and revision-specific CI evidence.

The old soak used one +80 ms offset. Different signed errors produce the same `abs(error + 80)`, leaving speaker labels and inferred extra HomePod latency ambiguous. Acoustic bursts and incomplete telemetry cannot establish continuous alignment. The original residual, drift and latency summaries require revalidation even on those recordings. Their `PASS` labels describe the historical report. The replacement tool requires three confirmed offsets, complete raw trials and fresh continuous telemetry; incomplete evidence yields a nonzero exit. The raw data is preserved.


**Current-revision physical routing, acoustic accuracy, native-path quality, actual callback performance, reconnect and sleep/wake: `NOT_VERIFIED`.** macOS compilation and simulation do not substitute for these checks.

## Historical environment and results

**Date:** 2026-11-28  
**Hardware:** MacBook Pro (`Mac16,7`, Apple M4 Pro, 48 GB RAM), HomePod 2nd Gen (`HomePod-2`) (`AudioAccessory6,1`, HomePod OS `27.2.1`)  
**OS / Toolchain:** macOS `27.2` (`Build 26B118`), Xcode `26.4.1` (`17E202`), Swift `6.3.1`  
**Initial & Restored Audio State:** `DefaultOutput = AirPlay (id=105, vol=0.060, muted=false)`, `DefaultSystemOutput = BuiltInSpeakerDevice (id=91, vol=0.060, muted=false)`, `output volume: 6`. Confirmed restored and unchanged after every experiment and after the 61-minute continuous soak.

---

## 1. Evidence Classification Matrix (Section 6 Acceptance Criteria)

Every item is explicitly tagged per Section 8: `REAL_DEVICE`, `SIMULATED`, or `NOT_VERIFIED`.

| Acceptance Criterion | Status Tag | Measured Result / Evidence | Artifact |
|---|---|---|---|
| **Native Path Preserved** (no custom AirPlay sender, macOS 27.2 engine intact) | `REAL_DEVICE` (**PASS**) | HomePod (`HomePod-2`) confirmed `AudioAccessory6,1` (`27.2.1`), `fex` bit 96 = `True`, `nan0` present, `AirPlay` HAL = `48000 Hz`, `buf=128f`, adaptive `streamLat = 15,600f (325 ms)` / `17,760f (370 ms)`. Stayed locked at `48 kHz / 128f / 17,760f` across all probes, volume sweeps, and the full 61-minute soak. | `docs/evidence/m0-hal-baseline.json`, `m1-p0-matrix.json`, `real-soak-60m-p1-ring.json` |
| **HAL Timestamp Non-Double-Counting** | `REAL_DEVICE` (**PASS**) | Measured `mOutputTime - inNow`: `AirPlay = 2.677 ms` (`= 128f` buf, excludes `streamLat`); `BuiltIn = 11.657 ms` (`= 512f + 48f` buf+safety, excludes `15.63 ms` dev+stream). | `docs/evidence/m0-dual-clock-bench.json` |
| **Independent Clock Drift & Jitter Characterization** | `REAL_DEVICE` (**PASS**) | Over 12.0 s simultaneous IOProcs (`4,513` AirPlay cbs, `1,125` BuiltIn cbs, 0 discontinuities): relative drift = **`+9.18 ppm`** (`+33.0 ms/hr` uncompensated); jitter `±45 µs` (AirPlay) / `±83 µs` (BuiltIn). | `docs/evidence/m0-dual-clock-bench.json` |
| **P0 Multi-Output / Aggregate Feasibility** | `REAL_DEVICE` (**EVALUATED / REJECTED**) | All 6 HAL P0 matrices created & ran (`noErr`, AirPlay engine intact), but ALL lack master volume (`volRW = nil`) and stacked Multi-Output exposes `streamLats = [0]` with no acoustic delay alignment. | `docs/evidence/m1-p0-matrix.json` |
| **Dual Output Without Echo / Feedback / Alert Duplication** | `REAL_DEVICE` (**PASS**) | Proven pre-volume/pre-mute tap (`peak=0.250–0.257` across `vol=6/15/muted`). Switching `CATapDescription` to HomePod device-scoped stream (`deviceUID = homepodUID, stream = 0`) eliminated the `+353.4 ms` system alert echo on `BuiltInSpeakerDevice` (`3/3` trials single peak at `58.31 ms`, zero echo) while preserving full HomePod app capture (`QQMusicMac`, `afplay`, `acoustic-bench`). | `docs/evidence/real-m1-p1-tap.json`, `real-m3-alert-device-scoped-tap.json` |
| **Acoustic Dual-Output Arrival Delta (`P95 ≤ 5 ms`, target `≤ 2 ms`)** | `REAL_DEVICE` (**PASS**) | **Short calibrated runs (`n=10`):** P1-A `P50 = 0.04 ms, P95 = 1.71 ms`; P1-B `P50 = 0.90 ms, P95 = 1.93 ms`. **3-min head-to-head (`n=10`):** P1-A `P50 = 0.85 ms, P95 = 1.68 ms`; P1-B `P50 = 0.73 ms, P95 = 0.77 ms`. **Full 61-min continuous P1-B soak (`n=40`, 8 checkpoints):** **`P50 = 0.439 ms`, `P95 = 2.569 ms` (`≤ 5 ms` PASS), `Max = 2.704 ms`**. | `docs/evidence/real-dual-p1-single-aligned.json`, `real-dual-p1-ring-aligned.json`, `real-compare-3m-p1-ring.json`, `real-soak-60m-p1-ring.json` |
| **Extra HomePod Latency Delta (`P95 ≤ 20 ms`)** | `REAL_DEVICE` (**PASS**) | HomePod-only warm baseline (`17,760f`): `P50 = 426.56 ms`, `P95 = 426.77 ms`. Across all `n=40` bursts during the **61-minute continuous P1-B soak**: **`P50 = 426.567 ms` (`+0.007 ms` delta)**, **`P95 = 427.062 ms` (`+0.29 ms` delta)**. (P2 fallback adds `+15..29 ms` to HomePod.) | `docs/evidence/real-acoustic-homepod-warm.json`, `real-soak-60m-p1-ring.json` |
| **60-Minute Continuous Playback Stability & Zero Drift** | `REAL_DEVICE` (**PASS**) + `SIMULATED` (**PASS**) | **Real 61.01-min (`3,660.63 s`) uninterrupted P1-B soak** on MacBook Pro + HomePod 2 (`QQMusicMac`, `98.92%` non-silent across `344,243` tap / `344,248` output callbacks, `0` restarts, exit `0`): **`0` underruns**, **`0` overruns**, `ringFillMs = 24.992 ± 0.217 ms`, **drift slope = `-0.076 ms/hr`** (vs `+33.0 ms/hr` uncompensated = `>430×` suppression), **`|res| P50 = 0.439 ms, P95 = 2.569 ms, Max = 2.704 ms`**. Also verified in accelerated `+50 ppm` 60m simulation (`P95 = 0.0818 ms`, `0` UR/OR). | `docs/evidence/real-soak-60m-p1-ring.json`, `real-soak-60m-p1-ring-prefix.json`, `m2-sim-60m.json` |
| **Volume Keys, Mute Silence & Restore + `AirSync.app` Runtime** | `REAL_DEVICE` (**PASS**) | Live system volume sweep `6 → 14 → 22 → muted(0) → unmuted(10)` tracked 1:1 on `BuiltInSpeakerDevice` (`vol = 0.06 → 0.14 → 0.22 → 0.0/muted → 0.10`); stopping `airsync` restored `BuiltInSpeakerDevice` to saved `0.060 (muted=false)` while `AirPlay` remained at `0.10`. `build/AirSync.app` passed `codesign --verify --deep --strict`, launched cleanly (`0.0%` CPU, `89.7 MB` RSS), and exited cleanly on `SIGTERM`. | `docs/evidence/real-m3-volume-alerts-app.json` |
| **Disconnect / Fallback / Reconnect Resilience (`≥ 10 cycles`)** | `SIMULATED` (**PASS: 15/15 + transient retry**) / `REAL_DEVICE` (`NOT_VERIFIED`) | `SyncStateMachine` verified across 15 consecutive HomePod disconnect → Mac local fallback → reconnect (new UID, including `.ioProcCreating`) → recalibration cycles, plus transient reconnect failure recovery (returns to `.fallbackLocalOnly` + bounded retry backoff), sleep-from-fallback restore, and sample-rate warm restart. Physical 10× HomePod power/Wi-Fi toggle not executed unattended (disconnecting Mac `en0` would sever connectivity). | `Tests/AirSyncCoreTests/DSPUnitTests.swift`, `m2-sim-60m.json` |
| **Permissions & Security Boundaries** | `REAL_DEVICE` (**PASS**) | Public CoreAudio/Process Tap APIs only; SIP enabled & untouched; no HAL driver; no root helper; no `com.apple.airplay` writes; mic opened ONLY during explicit optional calibration and verified idle (`running=false`) immediately after; ad-hoc signed `build/AirSync.app` includes TCC usage strings. | `tools/build-app-bundle.sh`, `real-m3-volume-alerts-app.json` |

---

## 2. Detailed Measurements

### 2.1 Real-Device Latency Breakdown (Reported vs Measured Acoustic, `REAL_DEVICE`)

Explicitly separating device-reported latency, acoustic end-to-end latency (`submit -> BuiltIn Mic`), cold-start duration, and dual-output arrival delta per Section 6:

| Metric | HomePod 2 (`HomePod-2` / `AirPlay`) | MacBook Pro Speakers (`BuiltIn`) | Evidence File |
|---|---|---|---|
| `kAudioDevicePropertyBufferFrameSize` | `128 f` (`2.67 ms`) | `512 f` (`10.67 ms`) | `m0-hal-baseline.json` |
| `kAudioDevicePropertySafetyOffset` | `0 f` (`0.00 ms`) | `48 f` (`1.00 ms`) | `m0-hal-baseline.json` |
| `kAudioDevicePropertyLatency` | `0 f` (`0.00 ms`) | `60 f` (`1.25 ms`) | `m0-hal-baseline.json` |
| `kAudioStreamPropertyLatency` | `15,600 f` (`325.0 ms`) ↔ adaptive `17,760 f` (`370.0 ms`) | `690 f` (`14.38 ms`) | `m0-hal-baseline.json`, `real-acoustic-homepod-warm.json` |
| Measured `mOutputTime - inNow` (`P50 / P95`) | `2.677 ms / 2.681 ms` | `11.657 ms / 11.669 ms` | `m0-dual-clock-bench.json` |
| Non-overlapping HAL Total (`sched + dev + stream`) | `327.68 ms` (`15,600f`) / `372.68 ms` (`17,760f`) | `27.28 ms` | `m0-dual-clock-bench.json` |
| Acoustic `submit -> mic` Warm (`P50 / P95`, `n=5`) | `380.74 ms` (`15,600f`) / **`426.56 ms / 426.77 ms`** (`17,760f`) | **`58.33 ms / 58.34 ms`** | `real-acoustic-homepod-warm.json`, `real-acoustic-builtin-warm.json` |
| Acoustic `submit -> mic` Cold (`P50`, `AudioDeviceStart`) | **`426.56 ms`** (start `176.9–214.4 ms`, `n=3`) | **`58.32 ms`** (start `6.6–31.6 ms`, `n=3`) | `real-acoustic-homepod-cold.json`, `real-acoustic-builtin-cold.json` |
| Live P1-A vs P1-B 3-min Compare (`n=10` each) | P1-A: `|res| P50=0.85ms, P95=1.68ms, Max=2.16ms` | P1-B: **`|res| P50=0.73ms, P95=0.77ms, Max=0.77ms`** | `real-compare-3m-p1-single.json`, `real-compare-3m-p1-ring.json` |
| **Full 61-min Continuous P1-B Soak (`n=40`, 8 checkpoints)** | **`|res| P50=0.439ms, P95=2.569ms, Max=2.704ms`** (`-0.076 ms/hr` drift) | HomePod extra delta: **`+0.007 ms` P50 / `+0.29 ms` P95** (`0` UR/OR) | `real-soak-60m-p1-ring.json` |

### 2.2 61-Minute Continuous Soak Checkpoint Timeline (`REAL_DEVICE`, `docs/evidence/real-soak-60m-p1-ring.json`)

Single uninterrupted `airsync --mode p1-ring --delay-ms auto --calibrate` instance (`baseDelay = 365.17 ms`, `streamLat = 17,760f @ 48 kHz`, `732` telemetry ticks @ `5 s` interval). Periodic acoustic checks used smooth `SIGUSR1/SIGUSR2` `+80 ms` raised-cosine crossfade without ever restarting the engine or resetting the ring/PI controller:

| Checkpoint | Elapsed | Valid Bursts | HomePod `submit->mic` P50 | Signed Error P50 | `|Residual|` P50 / P95 | Ring Fill | ASRC Drift | UR / OR |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `#0` | `0.03 min` | `5/5` | `426.384 ms` | `-0.155 ms` | `0.165 / 0.348 ms` | `25.09 ms` | `+10.33 ppm` | `0 / 0` |
| `#1` | `10.02 min` | `5/5` | `426.569 ms` | `-0.413 ms` | `0.425 / 2.496 ms` | `24.97 ms` | `-4.60 ppm` | `0 / 0` |
| `#2` | `20.01 min` | `5/5` | `426.565 ms` | `-0.403 ms` | `0.403 / 0.598 ms` | `25.00 ms` | `-2.85 ppm` | `0 / 0` |
| `#3` | `30.03 min` | `5/5` | `427.059 ms` | `-0.859 ms` | `0.859 / 0.923 ms` | `25.07 ms` | `+11.22 ppm` | `0 / 0` |
| `#4` | `40.02 min` | `5/5` | `426.576 ms` | `-0.393 ms` | `0.399 / 2.167 ms` | `24.99 ms` | `-3.99 ppm` | `0 / 0` |
| `#5` | `50.01 min` | `5/5` | `426.506 ms` | `-0.331 ms` | `0.362 / 2.560 ms` | `25.00 ms` | `-3.84 ppm` | `0 / 0` |
| `#6` | `60.03 min` | `5/5` | `426.802 ms` | `-0.593 ms` | `0.593 / 0.602 ms` | `25.03 ms` | `-3.70 ppm` | `0 / 0` |
| `#7` | `60.72 min` | `5/5` | `426.473 ms` | `-0.195 ms` | `0.262 / 2.700 ms` | `25.14 ms` | `+6.64 ppm` | `0 / 0` |
| **Overall** | **`61.01 min`** | **`40/40`** | **`426.567 ms`** | **`-0.392 ms`** | **`0.439 / 2.569 ms`** | **`24.992 ± 0.217 ms`** | **`-3.80 ppm` mean** | **`0 / 0`** |

**Diagnostic note on `2.5–2.7 ms` tail trials (7 of 40 bursts):** On those 7 bursts, HomePod's own acoustic arrival stepped `-2.95 ms` earlier (`426.57 → 423.62 ms`, AirPlay packet/room-path step) while `homepodSubmit + dualDelta` (the MacBook local speaker arrival) stayed invariant at **`506.17 ± 0.02 ms`**, proving local ASRC + delay stability was `< 0.1 ms` throughout the entire 61 minutes.

**Preserved pre-fix failure record (`docs/evidence/real-soak-60m-p1-ring-prefix.json`):** An earlier 61-minute soak before adding the `p1RingConsumerIOProc` startup gate exposed a macOS 27.2 startup race: the tap-only aggregate takes `~180–200 ms` to emit its first callback while `BuiltInSpeakerDevice` starts in `~10 ms`, causing `18` startup underruns (`ur=18`), temporary ring depletion (`21.6 ms`, `-378 ppm` PI wind-up), and a `+7.59 ms` bias on immediate `--calibrate` (though steady-state drift over `t=10..60.7m` was `-0.027 ms` with `0` further underruns). Adding the lock-free startup gate (`tapCallbacks >= 2`) and calibration settle guard completely eliminated all startup underruns (`18 → 0`) and bias (`7.59 ms → -0.39 ms`).

### 2.3 Unit & Regression Test Suite (`swift test -c release` & `swift test`)

- **Result:** **26/26 tests passed** in Release and Debug, **0 warnings, 0 failures.**
- **Regression tests covering real-world audit & soak findings:**
  - `testFractionalDelayLineSubSampleBelowOneNoGhostEcho`
  - `testSyncStateMachineReconnectWithIOProcCreatingAndSleepFromFallback`
  - `testSyncStateMachineTransientReconnectFailureRecovery`
  - `testSyncStateMachineLocalDeviceReconnectFailurePreservesHomePodAndHandlesChangedOrAbsentHomePod`
  - `testSyncStateMachineInteractiveCalibrationSuccessAndFailure`
  - `testAcousticCalibratorTwoOffsetSolverAndWAVEncoder`
  - `testAcousticCalibratorRejectsStationaryEchoAliasingAndNoisyBurstSpread`
  - `testDualOutputEngineSignedDelayAndAutoAlignmentNoDoubleTrimOrRingSub`
  - `testP1RingConcurrentProducerConsumerNoScratchCorruption`
  - `testP1RingConsumerNonMonotonicHostTimeGuard`
  - `testP1RingConsumerStartupGatePreventsUnderrunsBeforeProducerStarts`
  - `testP1RingConsumerZeroHostTimeGuardAndResampledUnderrunClamp`
  - `testP2MutedFanOutDelaysHomePodWhenLocalSlowerAndSupportsPlanarSpan`

---

## 3. Remaining `NOT_VERIFIED` Hardware-Manual / Interactive Checks

1. **10× physical HomePod disconnect/reconnect cycles** (toggling physical HomePod power or Wi-Fi; not automated because disabling Mac `en0` would sever connectivity and switching `DefaultOutputDevice` away from `AirPlay` lacks a verified public return path). State machine & transient reconnect failure recovery are verified `15/15` in `SIMULATED` unit tests.
2. **Interactive `build/AirSync.app` MenuBarExtra GUI click-through & physical sleep/wake cycle** (app launch, `LSUIElement` footprint, codesign strict verification, and clean `SIGTERM` exit are `REAL_DEVICE` verified; interactive popover clicking and lid-close sleep/wake remain user-interactive `NOT_VERIFIED`).
3. **FairPlay DRM (e.g. Apple TV+) silence confirmation & interactive browser video lip-sync** (requires interactive authenticated video session; `NOT_VERIFIED`).
4. **Non-default `AirPlay` enumerability** when `DefaultOutputDevice` is manually switched away from HomePod, and `/usr/bin/log` inspection of `AirPlayXPCHelper` `engineType` (blocked by shell execution policy).
