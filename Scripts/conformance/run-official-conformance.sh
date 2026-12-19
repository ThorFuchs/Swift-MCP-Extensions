#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Runs the official SDK's server conformance legs with its everything-server
# keeping tasks in SQLiteTaskStore instead of InMemoryTaskStore.
#
# Usage: Scripts/conformance/run-official-conformance.sh [official-ref] [work-dir]
#   official-ref  tag, branch or commit of modelcontextprotocol/swift-sdk (default: 1.0.0)
#   work-dir      where to clone it (default: .build/official-conformance)
#
# Needs Swift 6.4 (Swift-SQLite), Node 24 and npm on PATH. Results land in
# <work-dir>/.build/conformance/; each fixture writes its task database to
# $TMPDIR/conformance-tasks-<pid>.sqlite unless MCP_TASK_DB is set.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
ref=${1:-1.0.0}
work=${2:-$root/.build/official-conformance}

if [ ! -d "$work/.git" ]; then
  git clone --quiet https://github.com/modelcontextprotocol/swift-sdk.git "$work"
fi
git -C "$work" fetch --quiet --tags origin
git -C "$work" checkout --quiet --force "$ref"
git -C "$work" clean --quiet -fd conformance/everything-server
git -C "$work" apply "$root/Scripts/conformance/everything-server-sqlite.patch" --exclude=Package.resolved
cp "$root/Sources/MCPTaskStoreSQLite/SQLiteTaskStore.swift" "$work/conformance/everything-server/"

cd "$work"
# The store's source is guarded by the SQLite trait's condition; define it here.
swift build --product mcp-everything-server -Xswiftc -DSQLite
swift build --product mcp-everything-client
bin=$(swift build --show-bin-path)
status=0
scripts/run-conformance.sh --mode server --bin-path "$bin" || status=1
for version in 2025-11-25 2026-07-28; do
  scripts/run-conformance.sh --mode server --spec-version "$version" --bin-path "$bin" || status=1
done
exit $status
