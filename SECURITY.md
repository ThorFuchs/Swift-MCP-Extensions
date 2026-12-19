# Security policy

## Supported versions

| Version | Supported |
|---|---|
| Latest minor release of the current major version | Yes |
| `main` | Best effort |
| Older releases | No |

## Reporting a vulnerability

Please do not open a public issue, discussion or pull request for a security
problem.

Report it privately through GitHub:
**Security → Report a vulnerability** on this repository
([private vulnerability reporting](https://docs.github.com/en/code-security/security-advisories/guidance-on-reporting-and-writing-information-about-vulnerabilities/privately-reporting-a-security-vulnerability)).

Include what you can of:

- the affected product (`MCPHummingbird`, `MCPAsyncHTTPClientTransport`, …) and version or commit;
- Swift version, platform and enabled package traits;
- steps or code to reproduce, and the impact you see.

We aim to acknowledge a report within 3 working days and to agree a fix and
disclosure date with you within 14 days. Fixes are released as a patch version
with a GitHub security advisory; we credit reporters who want to be named.

## Scope

In scope: code in this repository. Vulnerabilities in the official MCP Swift
SDK, Hummingbird, SwiftNIO, AsyncHTTPClient or other dependencies belong to
those projects; if you are unsure, report here and we will route it.

Areas that get the most scrutiny:

- `MCPHTTPEndpoint` and `MCPHummingbird`: session handling, origin validation,
  limits on sessions, request sizes and idle connections, TLS shutdown.
- `MCPAsyncHTTPClientTransport`: redirects, credentials passed to the
  authorizer, response size limits.
- `MCPSchemaValidation`: schema compilation and evaluation limits; `$ref` is
  never fetched from the network.
- `MCPTaskStoreSQLite`: task ownership checks and record size limits.
- `MCPObservability`: payloads, arguments and results are never recorded.
