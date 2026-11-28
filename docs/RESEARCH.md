# Research Log & Architecture Decisions (`docs/RESEARCH.md`)

> Historical research record from before the PR #1 safety review. Device measurements below have not been rerun for the repaired revision. See [PR1_AUDIT.md](PR1_AUDIT.md) for current behavior and [VALIDATION.md](VALIDATION.md#pr-1-revision-boundary) for the limitations found in the original single-offset soak method. The native HomePod path and P1-B architecture remain unchanged.

**Date:** 2026-11-28  
**Host Environment:** MacBook Pro (`Mac16,7`, Apple M4 Pro, 48 GB RAM), macOS `27.2` (`26B118`), Xcode `26.4.1` (`17E202`), Swift `6.3.1`  
**HomePod Hardware:** `HomePod-2` (`AudioAccessory6,1` — HomePod 2nd generation), HomePod OS `27.2.1`, AirPlay `srcvers=1005.13.2`

---

## 1. Upstream Reference Audit (Verified Commits & Licenses)

All upstream repositories were inspected read-only on 2026-11-28. **No GPL code was copied or linked into AirSync**; all source code in `Sources/` is clean-room original Swift.

| Repository | Inspected Commit SHA | Verified License | Key Technical Takeaways |
|---|---|---|---|
| `ksha23/preroll` | `9e4a039cf6eb27a9486264f21c6ff870dc6eb537` | **MIT** | `NOTES.md`: AirPlay reports buffer depth in `kAudioStreamPropertyLatency` (stream scope), while `deviceLatency`/`safetyOffset` are 0. macOS 27 introduced `AudioEngineType_Buffered` (48 kHz, `bufferFrames=128`, often over Wi-Fi Aware `nan0`/`llw1`) alongside legacy `AudioEngineType_RTAudio` (`HLA`, 44.1 kHz, `88200f = 2000 ms`). Feature bit 96 in Bonjour `fex` correlates with new engine eligibility. Recommends **not** tampering with `com.apple.airplay` preferences on macOS 27. |
| `mauriciomorkun/AudioRouterNow` | `f7cb494fa095c58ec64ef7fc76944d6458c69a8e` | **GPL-3.0** (root / `legacy-v3`) / **Apache-2.0** (`v4/LICENSE`) | `v4` Swift/Process Tap lessons: (1) Swift 6 `@MainActor` IOProc closure crashes CoreAudio RT thread via `swift_task_checkIsolatedSwift` — always use `nonisolated`/C-convention IOProcs; (2) CASE-004 volume double-application (`vol²`) if software gain is applied on top of hardware volume on default device; (3) `safetyOffset` on MacBook speakers can represent pre-scheduling rather than acoustic latency; (4) `AirPlay` as IOProc target was still unverified in v4 Phase 1 (`PROTOTYPE_RESULTS.md`). |
| `firedanceio/macos-audio-tap` | `9ab6f5045ef6fa9e10138d796ebb2a0ac1dfb8a3` | **Apache-2.0** | Minimal `CATapDescription` + private aggregate boilerplate. Warns that missing TCC System Audio Recording permission yields `noErr` + silent buffers (requires non-silence heuristic + `NSAudioCaptureUsageDescription`). |
| `vcxzvfe/syncast` | `2361040c6f03ee5d39971b88fb17f5a2937b6863` | Inspected via remote HEAD | Confirmed AirPlay path relies on OwnTone (third-party sender), not native Apple engine; useful only as ring-fill control reference. |
| `techjuicelab/homesounds-sync` | `873d605bbcf48a926d48b694cb374865e8e835fd` | Inspected via remote HEAD | Process Tap + OwnTone + local delay architecture; third-party sender rejected under project's native-only principle. |

---

## 2. M0 Real-Device Discovery on macOS 27.2 + HomePod 2 (`REAL_DEVICE`)

### 2.1 Wireless & Bonjour / `fex` Bit-96 Verification

- **Mac Wi-Fi (`en0`):** Broadcom 802.11ax with full **Wi-Fi 6E (6 GHz channels 1–233)** support, `awdl0`, `llw0`, and **`nan0`** (Wi-Fi Aware / NAN interface index 23) present. Connected to 5 GHz Ch 36 (80 MHz, WPA3, `-29 dBm / -89 dBm`).
- **HomePod (`HomePod._airplay._tcp.local.`):**
  - `model=AudioAccessory6,1` (HomePod 2nd generation), `osvers=27.2.1`, `srcvers=1005.13.2`, `protovers=1.1`
  - `features=0x4A7FCA00,0x3C354BD0`
  - `fex=AMp/StBLNTwQ4a7YDw` (13 bytes little-endian: `00ca7f4ad04b353c10e1aed80f`)
  - Decoded extended bits: `[..., 91, 92, 94, 95, 96, 97, 98, 99]` → **Feature bit 96 is confirmed PRESENT (`True`)**.
- **Preferences check:** `/Library/Preferences/com.apple.airplay` does not exist; user domain contains no `audioLatencyMs` override. All measurements below are 100% stock macOS 27.2.

### 2.2 CoreAudio HAL Baseline Signature (`docs/evidence/m0-hal-baseline.json`)

| Property | `AirPlay` (HomePod 2 (`HomePod-2`), `id=105`) | `MacBook Pro扬声器` (`id=91`) |
|---|---|---|
| `DeviceUID` | `00000000-0000-0000-0000-000000000001-Audio` | `BuiltInSpeakerDevice` |
| `TransportType` | `airp` (`0x61697270`) | `bltn` (`0x626C746E`) |
| Default Role | **`DefaultOutputDevice`** (`running=true`, `com.tencent.QQMusicMac`) | **`DefaultSystemOutputDevice`** |
| `NominalSampleRate` | **`48000 Hz`** (`available=[48000]`) | **`48000 Hz`** (`[44100, 48000, 88200, 96000]`) |
| `BufferFrameSize` | **`128` frames (`2.67 ms`)** | `512` frames (`10.67 ms`) |
| `DeviceLatency` (out) | `0` frames (`0.00 ms`) | `60` frames (`1.25 ms`) |
| `SafetyOffset` (out) | `0` frames (`0.00 ms`) | `48` frames (`1.00 ms`) |
| `StreamLatency` (out) | **`15,600` frames (`325.00 ms`)** | **`690` frames (`14.38 ms`)** |
| `ClockDomain` | **`0x00000000`** (independent) | **`0x6D61696E`** (`'main'`, shared with BuiltIn Mic) |
| `VolumeScalar(main)` | `0.062` (**RW**), `Mute`: **RW** | `0.062` (**RW**), `Mute`: **RW** |
| Output Virtual / Physical Format | `lpcm 48kHz 2ch 32f interleaved` / `16b` | `lpcm 48kHz 2ch 32f interleaved` / `32b` |

**Key Finding #1 (macOS 27.2 Adaptive New Engine Latency):**  
Unlike Preroll's observation on macOS 27.0.1 (`9,600` frames = `200 ms`), stock macOS `27.2` (`26B118`) + HomePod OS `27.2.1` runs the 48 kHz buffered-realtime engine (`bufferFrames = 128 = 2.67 ms`) and **adaptively shifts `kAudioStreamPropertyLatency` at runtime** on the output stream (`streamID=106`): observed at both **`15,600f` (`325.00 ms`)** and **`17,760f` (`370.00 ms`, `+45.00 ms`)**. Real acoustic measurements (`acoustic-bench`) proved that the physical speaker arrival shifts by the exact same `+45 ms` (`380.74 ms -> 426.56 ms`), while the constant residual offset beyond HAL (`HomePod DSP + air + mic`) stayed invariant (`~53.5 ms`). Consequently, `HALMonitor` now listens directly to `kAudioStreamPropertyLatency` on HomePod's output stream and `DualOutputEngine` automatically shifts local delay by the exact frame delta via click-free raised-cosine crossfade while preserving the user's calibrated `manualTrimMs`. Note that `/usr/bin/log` was blocked by shell execution policy in this environment, so engine classification relies on the `48 kHz / 128f / 15600–17760f` HAL signature + `fex` bit 96 + `nan0` interface + real acoustic verification (`~380–426 ms`, vs `~2000 ms` legacy HLA).

**Key Finding #2 (Process Tap Pre-Volume / Pre-Mute Semantics, `REAL_DEVICE`):**  
Empirically verified on macOS 27.2 with a `0.25` amplitude chirp sent to `AirPlay` across three system volume levels:
- `vol = 6` (`muted=false`): tap `peak = 0.25026`, `rms = -27.8 dBFS`
- `vol = 15` (`muted=false`): tap `peak = 0.25356`, `rms = -27.8 dBFS`
- `vol = 0` (`muted=true`): tap `peak = 0.25650`, `rms = -27.8 dBFS`

This proves macOS 27.2 `CATapDescription` delivers **100% pre-volume, pre-mute PCM**. Therefore `VolumeFollower` mirroring HomePod's hardware volume/mute onto `BuiltInSpeakerDevice` introduces **zero `vol²` double-attenuation** and is strictly required to silence local speakers when the user presses Mute.

**Key Finding #3 (Empirical P1-A vs P1-B vs P2 Pipeline Overheads & 3-Min Head-to-Head, `REAL_DEVICE`):**  
- `p1SingleAggregate`: real tap+aggregate overhead beyond Built-in alone (`58.33 ms`) is **`16.49 ms`** (`BuiltIn 10.67 ms + AirPlay 2.67 ms + tap mixdown ~3.15 ms`), with **`+0.07 ms`** HomePod extra latency delta. 3-minute live drift compare (`n=10`): `|res| P50 = 0.85 ms, P95 = 1.68 ms, Max = 2.16 ms`.
- `p1DecoupledRing`: real non-ring overhead is **`4.18 ms`** (the `25.00 ms` ring buffer is accounted for once inside `RTContext`, never double-subtracted). 3-minute live drift compare (`n=10`): **`|res| P50 = 0.73 ms, P95 = 0.77 ms, Max = 0.77 ms`** (`2.2×` tighter P95 than HAL drift SRC), `ring = 24.99 ± 0.02 ms`, `0` UR/OR. Full 61-minute continuous soak (`n=40` across 8 checkpoints): **`|res| P50 = 0.439 ms, P95 = 2.569 ms, Max = 2.704 ms`**, drift slope **`-0.076 ms/hr`**, **`0` underruns, `0` overruns**, HomePod extra latency delta **`+0.007 ms` P50**.
- `p2MutedFanOut`: adds **`+15 to +29 ms`** extra latency to HomePod (secondary sub-device inside `512f` BuiltIn aggregate with HAL drift resampling), proving P1 is strictly superior when `L_homepod > L_local`, while P2 (with full negative signed delay support delaying `delayLineHomePod`) is retained specifically for `L_local > L_homepod`.

**Key Finding #4 (HomePod Device-Scoped Process Tap Eliminates System Alert Double-Echo, `REAL_DEVICE`):**  
Live testing of `CATapDescription(stereoGlobalTapButExcludeProcesses: [self])` with `acoustic-bench --target builtin` revealed that a global tap captures audio sent to `DefaultSystemOutputDevice` (`BuiltInSpeakerDevice`) as well as `DefaultOutputDevice` (`AirPlay`), replaying macOS system alert sounds as a **`+353.4 ms` delayed full-amplitude echo** (`58.32 ms | 411.72 ms`). Scoping `CATapDescription` to `deviceUID = config.homepodUID, stream = 0, isMixdown = false` (with automatic fallback to global stereo mixdown if unsupported) eliminated the alert echo completely (`3/3` trials: single peak at `58.31 ms`, zero echo, `docs/evidence/real-m3-alert-device-scoped-tap.json`) while capturing all HomePod-routed app audio at 48 kHz pre-volume/pre-mute.

**Key Finding #5 (macOS 27.2 Tap-Only Aggregate ~180–200 ms Startup Spin-Up Race, `REAL_DEVICE`):**  
The first 61-minute `p1-ring` soak (`docs/evidence/real-soak-60m-p1-ring-prefix.json`) uncovered that CoreAudio's tap-only aggregate takes `~180–200 ms` after `AudioDeviceStart` to fire its first producer callback while `BuiltInSpeakerDevice` starts in `~10 ms`, draining the pre-filled 25 ms ring (`18` startup underruns) and winding up the PI loop (`-378 ppm`) during immediate startup calibration. Adding a lock-free startup gate in `p1RingConsumerIOProc` (output silence until `tapCallbacks >= 2`) plus a brief ring-settled wait inside `runInteractiveAcousticCalibration` dropped startup underruns to **`0`** and held `0` underruns / `0` overruns across a clean 61-minute soak (`docs/evidence/real-soak-60m-p1-ring.json`).

### 2.3 Real-Device `AudioTimeStamp` & Independent Clock Drift (`docs/evidence/m0-dual-clock-bench.json`)

Simultaneous silent HAL IOProcs were run for **12.0 seconds** on `AirPlay` (`4,513` callbacks, `577,024` frames, 0 discontinuities) and `BuiltInSpeakerDevice` (`1,125` callbacks, `573,440` frames, 0 discontinuities):

1. **Exact `mOutputTime.mHostTime - inNow.mHostTime` Semantics (Eliminates Double-Counting!):**
   - `AirPlay`: `mean = 2.677 ms` = exactly `bufferFrames (128f = 2.667 ms) + safetyOffset (0f)`. **Excludes `streamLatency` (`325.00 ms`).**
   - `BuiltInSpeakerDevice`: `mean = 11.657 ms` = exactly `bufferFrames (512f = 10.667 ms) + safetyOffset (48f = 1.000 ms) = 560f (11.667 ms)`. **Excludes `deviceLatency (1.25 ms) + streamLatency (14.38 ms)`.**
   - **Proven non-overlapping HAL total presentation latency formula:**
     $$L_{\text{HAL}} = (mOutputTime - inNow) + \frac{\text{deviceLatency} + \text{streamLatency}}{f_s}$$
     - `AirPlay`: `2.68 + 325.00 = 327.68 ms`
     - `BuiltInSpeakerDevice`: `11.66 + 1.25 + 14.38 = 27.28 ms`
     - Predicted P1 local compensation delay (for 10.67 ms single-aggregate IO overhead): `327.68 - 27.28 - 10.67 = 289.73 ms`.
2. **Real Independent Clock Drift:**
   - `AirPlay` measured sample rate: `48,000.4519 Hz` (`+9.41 ppm`, `mRateScalar = 0.999992`).
   - `BuiltInSpeakerDevice` measured sample rate: `48,000.0112 Hz` (`+0.23 ppm`, `mRateScalar = 1.000000`).
   - **Measured relative drift: `+9.18 ppm`** → without drift compensation, the two outputs would diverge by **`33.0 ms` in 60 minutes** (breaching the 5 ms P95 budget in under 9 minutes).
3. **Real Callback Jitter:**
   - `AirPlay` (`128f`): period `P50 = 2.667 ms`, `P95 = 2.673 ms`, `P99 = 2.677 ms`, `max = 2.712 ms` (`±45 µs` max jitter).
   - `BuiltIn` (`512f`): period `P50 = 10.667 ms`, `P95 = 10.684 ms`, `P99 = 10.694 ms`, `max = 10.750 ms` (`±83 µs` max jitter).

---

## 3. M1 Route Evaluation & Failed / Rejected Route Evidence

### 3.1 P0 — System Multi-Output / Aggregate Device (`docs/evidence/m1-p0-matrix.json`, `REAL_DEVICE`)

All 6 combinations (`isStacked: true` and `false`, BuiltIn vs AirPlay clock master, drift correction on/off) were created and started via public `AudioHardwareCreateAggregateDevice` + `AudioDeviceStart`:

| Case | Create / Start | Output Channels & Buffers | Aggregate Stream Latencies | `VolumeScalar` | AirPlay During Run |
|---|---|---|---|---|---|
| `P0-A` Stacked, primary=BuiltIn, drift=AirPlay(on) | `noErr` / `noErr` (114 cbs) | `2 ch`, `[2]` | `[0]` (`schedAhead=11.65 ms`) | **`nil` (disabled)** | `15600f @ 48000 Hz` (intact) |
| `P0-B` Stacked, primary=BuiltIn, drift=AirPlay(off) | `noErr` / `noErr` (113 cbs) | `2 ch`, `[2]` | `[0]` (`schedAhead=11.66 ms`) | **`nil` (disabled)** | `15600f @ 48000 Hz` (intact) |
| `P0-C` Stacked, primary=AirPlay, drift=BuiltIn(on) | `noErr` / `noErr` (456 cbs) | `2 ch`, `[2]` | `[0]` (`schedAhead=4.92 ms`) | **`nil` (disabled)** | `15600f @ 48000 Hz` (intact) |
| `P0-D` Stacked, primary=AirPlay, drift=BuiltIn(off) | `noErr` / `noErr` (452 cbs) | `2 ch`, `[2]` | `[0]` (`schedAhead=4.92 ms`) | **`nil` (disabled)** | `15600f @ 48000 Hz` (intact) |
| `P0-E` Non-Stacked, primary=BuiltIn, drift=AirPlay(on) | `noErr` / `noErr` (113 cbs) | `4 ch`, `[2, 2]` | `[690, 15600]` | **`nil` (disabled)** | `15600f @ 48000 Hz` (intact) |
| `P0-F` Non-Stacked, primary=AirPlay, drift=BuiltIn(on) | `noErr` / `noErr` (452 cbs) | `4 ch`, `[2, 2]` | `[15600, 690]` | **`nil` (disabled)** | `15600f @ 48000 Hz` (intact) |

**Why P0 is REJECTED as primary architecture (despite HAL creation succeeding without engine degradation):**
1. **Breaks macOS system volume keys:** Every Multi-Output and Aggregate device reports `VolumeScalar(main) = missing/nil`. Setting it as system default disables hardware media volume keys.
2. **No adjustable acoustic latency compensation:** Stacked Multi-Output collapses `streamLatency` to `[0]` and exposes no delay trim for room propagation or the `300 ms` `streamLatency` gap (`15600f` vs `690f`). Non-stacked aggregate exposes 4 discrete channels (`[2, 2]`), so standard stereo apps only play on channels 1–2 (no automatic channel duplication).
3. **Weak disconnect resilience:** If HomePod drops out of a system-default Multi-Output Device, macOS route recovery is unmanaged unless monitored externally.

### 3.2 P1 (Primary Chosen Architecture) & P2 (Fallback) (`docs/evidence/m1-tap-layouts.json`, `REAL_DEVICE`)

All 5 Process Tap + Aggregate topologies were verified to create cleanly (`AudioHardwareCreateProcessTap == noErr`, `AudioHardwareCreateAggregateDevice == noErr`) on macOS 27.2 while leaving `AirPlay` completely intact at `15600f @ 48000 Hz`:

- **`P1-i` (`p1SingleAggregate`, Default):** HomePod device-scoped unmuted Process Tap (`deviceUID = homepodUID, stream = 0, isMixdown = false`, excluding own PID, with automatic fallback to global stereo mixdown) + `BuiltInSpeakerDevice` (`inCh=2, outCh=2, 48000 Hz, 512f, clockDomain='main'`, `kAudioSubTapDriftCompensationKey: true`).
  - **Rationale:** Zero modification to Apple's HomePod Default Output path; system media volume keys keep controlling HomePod natively (mirrored cleanly to `BuiltInSpeakerDevice` hardware volume via `VolumeFollower` to prevent `vol²` attenuation and preserve silent mute); single RT IOProc eliminates cross-thread queueing delay; HAL handles clock-domain drift while our software ASRC is explicitly **disabled** (zero double-compensation); `FractionalDelayLine` applies smooth slew/raised-cosine crossfade delay alignment.
- **`P1-ii` (`p1DecoupledRing`, Secondary P1):** Tap-only aggregate (`inCh=2, outCh=0`) feeding lock-free `SPSCRingBuffer` -> independent `BuiltInSpeakerDevice` IOProc with `ClockDriftController` (slow PI + cubic Hermite ASRC).
  - **Key Engineering Discovery during M2 Simulation:** Measuring raw integer ring fill `w - r` between a 128-frame producer (`AirPlay`) and 512-frame consumer (`BuiltIn`) creates an unavoidable `2.67 ms` (`128f`) block-quantization sawtooth with a 53–290 s period that causes naive PI loops to oscillate. Adding a **lock-free seqlock `(writePos, writeHostTime)`** to `SPSCRingBuffer` (`continuousFillFrames`) completely eliminates the sawtooth, reducing 60-minute P95 fill error under `+50 ppm` drift + `±0.15 ms` jitter to **`0.0818 ms`**.
- **`P2` (`p2MutedFanOut`, Fallback):** Muted tap + non-stacked `BuiltIn (master) + AirPlay (drift)` aggregate (`inCh=2, outCh=4, outBufs=[2, 2], streamLats=[690, 15600]`). Retained specifically for the `L_local > L_homepod` case where P1 cannot apply negative local delay.

### 3.3 Critical macOS 27.2 Discovery: `AudioDeviceCreateIOProcID` Blocks Synchronously on TCC

Sampling a blocked `route-probe --probe-p1` process (`sample` stack trace) proved that on macOS 27.2:
```text
AudioDeviceCreateIOProcID_mac_imp
 -> HALC_ShellDevice::CreateIOProcID
  -> HALC_ProxyIOContext::_TellServerAboutStreamUsage
   -> HALC_ProxyObject::SetPropertyData -> mach_msg2_trap (coreaudiod -> tccd -> UserNotificationCenter)
```
Unlike macOS 14.4–26 (where blocking occurred at `AudioDeviceStart`), macOS 27.2 synchronously awaits `kTCCServiceAudioCapture` authorization inside `AudioDeviceCreateIOProcID`. Consequently, `DualOutputEngine.startAsync` executes both `AudioDeviceCreateIOProcID` and `AudioDeviceStart` on a background serial queue so SwiftUI `@MainActor` never freezes.

### 3.4 Non-Default AirPlay Persistence Constraint

Because `AVOutputContext` system routing requires a private Apple entitlement (`preroll/NOTES.md`) and `AirPlay` was actively connected to the user's live HomePod session (`QQMusicMac`), we deliberately did **not** destructively switch `DefaultOutputDevice` away from `AirPlay` during unattended runs (to honor the requirement to restore initial output/volume). Whether `AirPlay (id=105)` remains enumerable after deselecting it as Default Output is therefore marked `NOT_VERIFIED`.
