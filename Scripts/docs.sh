#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Builds the DocC documentation of a product with warnings as errors, from the
# toolchain's docc (no plugin dependency).
#
# Usage: Scripts/docs.sh [target] [output-dir]
#   target      default: MCPAsyncHTTPClientTransport
#   output-dir  default: .build/docs/<target>.doccarchive
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
target=${1:-MCPAsyncHTTPClientTransport}
output=${2:-$root/.build/docs/$target.doccarchive}
symbols=$root/.build/docs/symbol-graphs/$target
cd "$root"

rm -rf "$symbols" && mkdir -p "$symbols"
swift build --target "$target" \
  -Xswiftc -emit-symbol-graph -Xswiftc -emit-symbol-graph-dir -Xswiftc "$symbols" \
  -Xswiftc -symbol-graph-minimum-access-level -Xswiftc public
# Keep only this target's graphs: dependencies' symbols are documented upstream.
find "$symbols" -name '*.symbols.json' ! -name "$target.symbols.json" ! -name "$target@*.symbols.json" -delete

docc=$(command -v docc || echo "$(dirname "$(command -v swift)")/docc")
"$docc" convert "Sources/$target/$target.docc" \
  --fallback-display-name "$target" --fallback-bundle-identifier "com.github.thorfuchs.$target" \
  --additional-symbol-graph-dir "$symbols" \
  --output-path "$output" \
  --warnings-as-errors
echo "Documentation: $output"
