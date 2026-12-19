#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Runs the tests with code coverage and reports line coverage per
# product (sources under Sources/<Product>/ only). Fails when a product is
# below the threshold.
#
# Usage: Scripts/coverage.sh [threshold-percent] [-- extra swift test arguments]
#   threshold-percent  default: 90 (line coverage)
#
# On Swift 6.4 or later the SQLite and JSONSchema traits are enabled, so every
# product is measured; on 6.2 MCPTaskStoreSQLite and SwiftJSONSchemaValidator
# are not built and are left out.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
threshold=${1:-90}
shift || true
[ "${1:-}" = "--" ] && shift

swift_minor=$(swift --version 2>/dev/null | sed -nE 's/.*Swift version ([0-9]+)\.([0-9]+).*/\1\2/p' | head -1)
traits=()
if [ "${swift_minor:-0}" -ge 64 ]; then
  traits=(--traits SQLite,JSONSchema)
fi

swift test --enable-code-coverage ${traits[@]+"${traits[@]}"} "$@"
# SwiftPM exports the merged profile of every test binary as JSON.
codecov=$(swift test --show-codecov-path ${traits[@]+"${traits[@]}"} "$@")
cp "$codecov" "$root/.build/coverage.json"

python3 - "$root" "$threshold" <<'PY'
import json, sys, collections
root, threshold = sys.argv[1], float(sys.argv[2])
data = json.load(open(f"{root}/.build/coverage.json"))
prefix = f"{root}/Sources/"
totals = collections.defaultdict(lambda: [0, 0])
for f in data["data"][0]["files"]:
    name = f["filename"]
    if not name.startswith(prefix):
        continue  # dependencies and tests
    product = name[len(prefix):].split("/", 1)[0]
    lines = f["summary"]["lines"]
    totals[product][0] += lines["covered"]
    totals[product][1] += lines["count"]
failed = not totals
print(f"{'Product':32} {'Lines covered':>22}")
for product in sorted(totals):
    covered, count = totals[product]
    percent = 100.0 * covered / count if count else 100.0
    flag = "" if percent >= threshold else f"  below {threshold:g}%"
    failed = failed or percent < threshold
    print(f"{product:32} {covered:>7}/{count:<7} {percent:5.1f}%{flag}")
sys.exit(1 if failed else 0)
PY
