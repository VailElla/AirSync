#!/usr/bin/env zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo "=== 1. System & Toolchain ==="
sw_vers
xcodebuild -version
swift --version

echo ""
echo "=== 2. Build release CLI tools ==="
swift build -c release --product route-probe
swift build -c release --product airsync
swift build -c release --product acoustic-bench

echo ""
echo "=== 3. mDNS HomePod Discovery & fex Bit-96 Check ==="
python3 - <<'PY'
import base64, re, subprocess, time

p = subprocess.Popen(["dns-sd", "-Z", "_airplay._tcp", "local"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
time.sleep(3.0)
p.terminate()
out, _ = p.communicate(timeout=2)
text = out.decode("utf-8", "replace")
for line in text.splitlines():
    if "._airplay._tcp" in line and "TXT" in line:
        name = line.split("._airplay._tcp")[0].strip()
        kv = dict(re.findall(r'"(\w+)=([^"]*)"', line))
        fex = kv.get("fex", "")
        bit96 = "missing"
        if fex:
            raw = base64.b64decode(fex + "=" * (-len(fex) % 4))
            val = int.from_bytes(raw, "little")
            bit96 = "YES" if ((val >> 96) & 1) else "NO"
        print(f"  {name}: model={kv.get('model','?')} osvers={kv.get('osvers','?')} srcvers={kv.get('srcvers','?')} bit96={bit96}")
PY

echo ""
echo "=== 4. CoreAudio HAL Snapshot ==="
mkdir -p docs/evidence
.build/release/route-probe --outputs-only --processes
.build/release/route-probe --json > docs/evidence/m0-hal-baseline.json

echo ""
echo "=== 5. Dual-Device Clock Drift & Timestamp Bench (12s silent) ==="
.build/release/route-probe --probe-clocks --duration 12 --json-out docs/evidence/m0-dual-clock-bench.json

echo ""
echo "=== Done. Saved JSON evidence under docs/evidence/ ==="
