#!/bin/bash
set -euo pipefail
if [[ $(uname -s) != Darwin || -n ${CI:-} || -n ${GITHUB_ACTIONS:-} ]]; then
    echo "Run only on the local Mac outside CI." >&2
    exit 1
fi
cd "$(dirname "$0")/.."
if [[ -n $(git status --porcelain) ]]; then
    echo "Commit changes first. This check validates HEAD." >&2
    exit 1
fi
candidate=$(git rev-parse HEAD)
baseline=f04cb8cb53035995ec64c7791c2d2a0699d41c4a
mkdir -p build
out=$(mktemp -d "$PWD/build/local-macos.XXXXXXXX")
echo "Local evidence: $out"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/airsync.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/current" "$tmp/reference"
git archive "$candidate" | tar -x -C "$tmp/current"
git archive "$baseline" | tar -x -C "$tmp/reference"
cd "$tmp/current"
echo "$candidate" > "$out/commit.txt"
swift --version | tee "$out/swift.txt"
swift build -c release 2>&1 | tee "$out/release-build.log"
swift test -c release 2>&1 | tee "$out/release-tests.log"
python3 -m unittest discover -s Tests/ToolingTests -v 2>&1 | tee "$out"/tooling-tests.log
if .build/release/airsync --gain nan; then exit 1; fi
if .build/release/airsync --duration -1; then exit 1; fi
if .build/release/airsync --mode; then exit 1; fi
if .build/release/acoustic-bench --amplitude abc; then exit 1; fi
if .build/release/acoustic-bench --min-sep-ms 1e300; then exit 1; fi
if .build/release/acoustic-bench --reps 0; then exit 1; fi
if .build/release/route-probe --probe-clocks --duration nan; then exit 1; fi
if .build/release/route-probe --watch inf; then exit 1; fi
if .build/release/route-probe --json-out /nonexistent-directory/report.json; then exit 1; fi
.build/release/airsync --help > "$out"/airsync-help.txt
.build/release/route-probe --help > "$out"/route-probe-help.txt
.build/release/route-probe --outputs-only --json > "$out"/hal-readonly.json

swift test --sanitize=thread --skip DSPUnitTests.testClockDrift60MinPositiveAndNegativeDrift 2>&1 | tee "$out"/thread-sanitizer.log

swift build -c release --package-path "$tmp/reference" --product airsync
# Only the measurement harness is shared; historical production code is unchanged.
cp Tests/AirSyncCoreTests/RTCallbackBenchmarkTests.swift "$tmp/reference/Tests/AirSyncCoreTests/"
swift test -c release --package-path "$tmp/reference" --filter RTCallbackBenchmarkTests

python3 tools/compare-dsp-performance.py \
  --baseline "$tmp/reference/.build/release/airsync" \
  --candidate .build/release/airsync --runs 7 \
  --baseline-sha "$baseline" \
  --candidate-sha "$candidate" \
  --output "$out"/dsp-performance.json

./tools/build-app-bundle.sh
codesign --verify --deep --strict build/AirSync.app

echo "$candidate" | tee "$out/PASS"
