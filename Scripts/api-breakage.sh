#!/usr/bin/env bash
# Reports public API changes that would break callers, compared with a
# baseline tag (default: the newest tag reachable from HEAD).
#
#   Scripts/api-breakage.sh [baseline] [-- extra swift package options]
#
# Exits non-zero when it finds a breaking change. Before 1.0 the CI job only
# reports; from 1.0 on it blocks.
set -euo pipefail

cd "$(dirname "$0")/.."

baseline="${1:-}"
if [ "$#" -gt 0 ]; then shift; fi
if [ "${1:-}" = "--" ]; then shift; fi
if [ -z "$baseline" ] || [ "$baseline" = "--" ]; then
    baseline="$(git describe --tags --abbrev=0)"
fi

options=("$@")
version="$(swift --version 2>&1 | sed -nE 's/.*Swift version ([0-9]+\.[0-9]+).*/\1/p' | head -1)"

echo "Checking the public API against $baseline (Swift $version, options: ${options[*]:-none})"
swift package "${options[@]}" diagnose-api-breaking-changes "$baseline"
