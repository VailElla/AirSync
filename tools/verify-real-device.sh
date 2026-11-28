#!/usr/bin/env zsh
set -euo pipefail

# Interactive real-device verification harness for M0/M1/M2 acoustic & Process Tap validation.
# Requires running in an interactive terminal session where the user can approve:
#   1. System Settings > Privacy & Security > Microphone (for acoustic-bench)
#   2. System Settings > Privacy & Security > System Audio Recording (for Process Tap / airsync)

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "=== Saving initial system volume state ==="
INIT_VOL="$(osascript -e 'output volume of (get volume settings)')"
INIT_MUTE="$(osascript -e 'output muted of (get volume settings)')"
echo "Initial volume=${INIT_VOL}, muted=${INIT_MUTE}"

cleanup() {
    echo "=== Restoring initial system volume state (${INIT_VOL}, muted=${INIT_MUTE}) ==="
    if [[ "${INIT_MUTE}" == "false" ]]; then
        osascript -e "set volume output muted false" >/dev/null 2>&1 || true
        sleep 0.15
        osascript -e "set volume output volume ${INIT_VOL}" >/dev/null 2>&1 || true
    else
        osascript -e "set volume output volume ${INIT_VOL}" >/dev/null 2>&1 || true
        sleep 0.15
        osascript -e "set volume output muted true" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

swift build -c release

echo ""
echo "=== Step 1: Acoustic Baseline — MacBook Pro Built-in Speakers (Warm) ==="
.build/release/acoustic-bench --target builtin --reps 5 --gap 1.0 --record-sec 0.8 --amplitude 0.25 \
    --json-out docs/evidence/real-acoustic-builtin-warm.json

echo ""
echo "=== Step 2: Acoustic Baseline — HomePod AirPlay Default Output (Warm) ==="
.build/release/acoustic-bench --target airplay --reps 5 --gap 1.5 --record-sec 1.2 --amplitude 0.30 \
    --json-out docs/evidence/real-acoustic-homepod-warm.json

echo ""
echo "=== Step 3: Acoustic Baseline — HomePod AirPlay Cold-Start (6s idle gap) ==="
.build/release/acoustic-bench --target airplay --cold --reps 3 --gap 6.0 --record-sec 1.5 --amplitude 0.30 \
    --json-out docs/evidence/real-acoustic-homepod-cold.json

echo ""
echo "=== Step 4: P1 Process Tap Probe (verifies TCC + non-silent capture + AirPlay engine intact) ==="
.build/release/route-probe --probe-p1 --json-out docs/evidence/real-m1-p1-tap.json

echo ""
echo "=== Step 5: Dual-Output Live P1 Alignment Check (+80ms probe-offset method) ==="
echo "To measure live dual-output residual error with zero acoustic comb-filtering:"
echo "  Terminal 1: .build/release/airsync --mode p1-single --delay-ms auto --trim-ms +80"
echo "  Terminal 2: .build/release/acoustic-bench --target default --max-peaks 2 --reps 10 --amplitude 0.30"
echo "  True residual error = (peak2_ms - peak1_ms) - 80.0 ms; then apply --trim-ms (-error) and re-verify!"
