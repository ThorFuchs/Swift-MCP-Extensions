#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Fails when a public symbol of a module has no documentation comment.

Usage: Scripts/doc-coverage.py <symbol-graph-dir> <module> [<module> ...]

Reads the symbol graphs that `swift build -emit-symbol-graph` writes (the
module's own graph and its extension graphs, `<Module>@<Other>.symbols.json`)
and lists every public or open symbol without a doc comment. Compiler-
synthesized members, extension blocks, and members that only implement a documented requirement
of another module's protocol (such as `Service.run()` or
`CustomStringConvertible.description`) inherit their documentation and are
not counted.
"""
import json
import pathlib
import sys


def symbols(directory, module):
    for path in sorted(pathlib.Path(directory).rglob("*.symbols.json")):
        name = path.name[: -len(".symbols.json")]
        if name != module and not name.startswith(module + "@"):
            continue
        graph = json.loads(path.read_text())
        yield graph


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    directory, modules = sys.argv[1], sys.argv[2:]
    failed = False
    for module in modules:
        total = 0
        missing = []
        for graph in symbols(directory, module):
            # Members that implement another module's protocol requirement.
            inherited = set()
            for rel in graph.get("relationships", []):
                if rel["kind"] in ("defaultImplementationOf", "requirementOf"):
                    continue
                if rel["kind"] == "memberOf" and rel.get("sourceOrigin"):
                    inherited.add(rel["source"])
            for symbol in graph.get("symbols", []):
                if symbol.get("accessLevel") not in ("public", "open"):
                    continue
                identifier = symbol["identifier"]["precise"]
                if "::SYNTHESIZED::" in identifier or identifier in inherited:
                    continue
                if symbol["kind"]["identifier"] == "swift.extension":
                    continue  # an extension block; its members are counted
                total += 1
                if not symbol.get("docComment", {}).get("lines"):
                    path = ".".join(symbol.get("pathComponents", [])) or identifier
                    missing.append(f"{path} ({symbol['kind']['displayName']})")
        documented = total - len(missing)
        percent = 100.0 * documented / total if total else 100.0
        print(f"{module}: {documented}/{total} public symbols documented ({percent:.1f}%)")
        for entry in sorted(set(missing)):
            print(f"  missing: {entry}")
        if total == 0:
            print(f"  error: no symbols found for {module} in {directory}")
            failed = True
        failed = failed or bool(missing)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
