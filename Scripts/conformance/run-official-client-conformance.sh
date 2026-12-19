#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Runs the official SDK's client conformance legs with its everything-client
# talking through AsyncHTTPClientTransport instead of HTTPClientTransport.
#
# Usage: Scripts/conformance/run-official-client-conformance.sh [official-ref] [work-dir]
#   official-ref  tag, branch or commit of modelcontextprotocol/swift-sdk (default: 1.0.0)
#   work-dir      where to clone it (default: .build/official-client-conformance)
#
# Needs Swift 6.2 or later, Node 24 and npm on PATH. Results land in
# <work-dir>/.build/conformance/.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
ref=${1:-1.0.0}
work=${2:-$root/.build/official-client-conformance}
client=conformance/everything-client

if [ ! -d "$work/.git" ]; then
  git clone --quiet https://github.com/modelcontextprotocol/swift-sdk.git "$work"
fi
git -C "$work" fetch --quiet --tags origin
git -C "$work" checkout --quiet --force "$ref"
git -C "$work" clean --quiet -fd "$client"
git -C "$work" checkout --quiet -- Package.swift "$client"

# The client target gets AsyncHTTPClient and this package's transport sources.
python3 - "$work/Package.swift" <<'PY'
import sys
path = sys.argv[1]
text = open(path).read()
dependency = '        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.37.1"),\n'
anchor = '\n    dependencies: [\n'
assert anchor in text
text = text.replace(anchor, anchor + dependency, 1)
target = '            name: "MCPConformanceClient",\n            dependencies: [\n                "MCP",\n'
assert target in text
text = text.replace(target, target + '                .product(name: "AsyncHTTPClient", package: "async-http-client"),\n', 1)
open(path, "w").write(text)
PY
cp "$root"/Sources/MCPAsyncHTTPClientTransport/*.swift "$work/$client/"
cat > "$work/$client/ExtensionsTransport.swift" <<'SWIFT'
import Foundation
import Logging
import MCP

/// Stands in for every `HTTPClientTransport(...)` of the fixture.
func ExtensionsTransport(
    endpoint: URL, opensStandaloneStream: Bool = true, authorizer: (any HTTPClientAuthorizer)? = nil,
    logger: Logger? = nil
) -> AsyncHTTPClientTransport {
    AsyncHTTPClientTransport(
        endpoint: endpoint,
        configuration: .init(opensStandaloneStream: opensStandaloneStream, authorizer: authorizer),
        logger: logger ?? Logger(label: "mcp.conformance.async-http-client"))
}
SWIFT
for file in "$work/$client"/*.swift; do
  case "$(basename "$file")" in
    AsyncHTTPClientTransport.swift|ExtensionsTransport.swift) ;;
    *) sed -i.orig 's/HTTPClientTransport(/ExtensionsTransport(/g' "$file" && rm -f "$file.orig" ;;
  esac
done
if grep -rn "HTTPClientTransport" "$work/$client" --include=*.swift \
    | grep -v -e AsyncHTTPClientTransport -e "MCP/HTTPClientTransport" -e "///"; then
  echo "everything-client still uses HTTPClientTransport (see above)" >&2
  exit 1
fi

cd "$work"
swift build --product mcp-everything-client
swift build --product mcp-everything-server
bin=$(swift build --show-bin-path)
status=0
scripts/run-conformance.sh --mode client --bin-path "$bin" || status=1
for version in 2025-11-25 2026-07-28; do
  scripts/run-conformance.sh --mode client --spec-version "$version" --bin-path "$bin" || status=1
done
exit $status
