#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Builds the DocC documentation of a product with warnings as errors, from the
# toolchain's docc (no plugin dependency), and fails when a public symbol has
# no documentation comment (Scripts/doc-coverage.py).
#
# Usage: Scripts/docs.sh [target | --all] [output-dir]
#   target      default: --all
#   --all       every product; MCPTaskStoreSQLite and SwiftJSONSchemaValidator
#               need Swift 6.4 and are built with the SQLite and JSONSchema traits
#               when the toolchain is 6.4 or later, and skipped otherwise
#   output-dir  default: .build/docs/<target>.doccarchive (one target only)
#
# Set DOCS_HOSTING_BASE_PATH to build archives for static hosting
# (for example "Swift-MCP-Extensions/MCPHummingbird" on GitHub Pages).
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
all_targets=(MCPHTTPEndpoint MCPHummingbird MCPAsyncHTTPClientTransport MCPSchemaValidation
  MCPObservability MCPServiceLifecycle MCPTaskStoreSQLite)

swift_minor=$(swift --version 2>/dev/null | sed -nE 's/.*Swift version ([0-9]+)\.([0-9]+).*/\1\2/p' | head -1)
traits=()
if [ "${swift_minor:-0}" -ge 64 ]; then
  traits=(--traits SQLite,JSONSchema)
fi

build_one() {
  local target=$1 output=$2
  if [ "$target" = MCPTaskStoreSQLite ] && [ ${#traits[@]} -eq 0 ]; then
    echo "Skipping $target: needs Swift 6.4 and the SQLite trait."
    return 0
  fi
  local symbols=$root/.build/docs/symbol-graphs/$target
  rm -rf "$symbols" && mkdir -p "$symbols" || return 1
  # The compiler writes symbol graphs only when it compiles the module, so make
  # sure an up-to-date build recompiles it.
  touch "Sources/$target"/*.swift || return 1
  swift build --target "$target" ${traits[@]+"${traits[@]}"} \
    -Xswiftc -emit-symbol-graph -Xswiftc -emit-symbol-graph-dir -Xswiftc "$symbols" \
    -Xswiftc -symbol-graph-minimum-access-level -Xswiftc public -Xswiftc -emit-extension-block-symbols || return 1
  # Functions run under `||` ignore `set -e`, so each step returns on failure.
  # Keep only this target's graphs: dependencies' symbols are documented upstream.
  find "$symbols" -name '*.symbols.json' ! -name "$target.symbols.json" ! -name "$target@*.symbols.json" -delete || return 1

  python3 "$root/Scripts/doc-coverage.py" "$symbols" "$target" || return 1

  local docc
  docc=$(command -v docc || echo "$(dirname "$(command -v swift)")/docc")
  local hosting=()
  if [ -n "${DOCS_HOSTING_BASE_PATH:-}" ]; then
    hosting=(--transform-for-static-hosting --hosting-base-path "$DOCS_HOSTING_BASE_PATH")
  fi
  "$docc" convert "Sources/$target/$target.docc" \
    --fallback-display-name "$target" --fallback-bundle-identifier "com.github.thorfuchs.$target" \
    --additional-symbol-graph-dir "$symbols" \
    --output-path "$output" \
    --warnings-as-errors ${hosting[@]+"${hosting[@]}"} || return 1
  echo "Documentation: $output"
}

target=${1:---all}
if [ "$target" = --all ]; then
  failed=()
  for t in "${all_targets[@]}"; do
    build_one "$t" "$root/.build/docs/$t.doccarchive" || failed+=("$t")
  done
  if [ ${#failed[@]} -gt 0 ]; then
    echo "Documentation failed for: ${failed[*]}" >&2
    exit 1
  fi
else
  build_one "$target" "${2:-$root/.build/docs/$target.doccarchive}"
fi
