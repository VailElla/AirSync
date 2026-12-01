#!/usr/bin/env zsh
set -euo pipefail

# Interactive real-device verification harness for M0/M1/M2 acoustic & Process Tap validation.
# Requires running in an interactive terminal session where the user can approve:
#   1. System Settings > Privacy & Security > Microphone (for acoustic-bench)
#   2. System Settings > Privacy & Security > System Audio Recording (for Process Tap / airsync)
#   For a generic AirPlay endpoint select the intended HomePod in Control Center first,
#   then invoke this script with --confirm-current-homepod.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

if [[ -z "${AIRSYNC_HOMEPOD_ID:-}" ]]; then
    echo 'Set AIRSYNC_HOMEPOD_ID to the intended ID shown by airsync --list-homepods.' >&2
    exit 2
fi
if (( $# > 1 )) || [[ $# -eq 1 && "$1" != "--confirm-current-homepod" ]]; then
    echo "Usage: $0 [--confirm-current-homepod]" >&2
    exit 2
fi
swift build -c release
.build/release/airsync --homepod-device-id "$AIRSYNC_HOMEPOD_ID" --verify-homepod "$@"
OUT_DIR="${AIRSYNC_EVIDENCE_DIR:-$ROOT/build/real-device-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$OUT_DIR"
.build/release/route-probe --json --outputs-only > "$OUT_DIR/hal-before.json"

# These probes do not change master volume. Never restore through the current default
# receiver, which may have changed since the test began. Keep before/after evidence.
cleanup() {
    .build/release/route-probe --json --outputs-only > "$OUT_DIR/hal-after.json" || true
}
trap cleanup EXIT

echo ""
echo "=== Step 1: Acoustic Baseline — MacBook Pro Built-in Speakers (Warm) ==="
.build/release/acoustic-bench --target builtin --reps 5 --gap 1.0 --record-sec 0.8 --amplitude 0.25 \
    --json-out "$OUT_DIR/acoustic-builtin-warm.json"

# Standalone endpoint probes cannot continuously prove physical receiver identity
# after --verify-homepod has exited. Keep them available as explicit diagnostics,
# but exclude them from selected-HomePod acceptance.
if [[ "${AIRSYNC_ENDPOINT_DIAGNOSTICS:-0}" == "1" ]]; then
    echo ""
    echo "=== Optional current AirPlay endpoint diagnostics (physical target NOT_VERIFIED) ==="
    .build/release/acoustic-bench --target airplay --reps 5 --gap 1.5 --record-sec 1.2 --amplitude 0.30 \
        --json-out "$OUT_DIR/endpoint-warm-NOT_VERIFIED.json"
    .build/release/acoustic-bench --target airplay --cold --reps 3 --gap 6.0 --record-sec 1.5 --amplitude 0.30 \
        --json-out "$OUT_DIR/endpoint-cold-NOT_VERIFIED.json"
fi

echo ""
echo "=== Step 2: P1 Process Tap Diagnostic (current endpoint; play music for non-silence) ==="
.build/release/route-probe --probe-p1 --json-out "$OUT_DIR/p1-tap.json"

echo ""
echo "=== Step 3: Selected HomePod Continuous P1 Alignment Check (80/120/160ms cross-check) ==="
caffeinate -i python3 tools/soak-driver.py "$@" --homepod-device-id "$AIRSYNC_HOMEPOD_ID" \
    --mode p1-ring --duration-sec "${AIRSYNC_SOAK_DURATION_SEC:-3660}" --calibrate \
    --out-json "$OUT_DIR/soak.json" --telemetry-jsonl "$OUT_DIR/telemetry.jsonl"
echo "Evidence directory: $OUT_DIR"
