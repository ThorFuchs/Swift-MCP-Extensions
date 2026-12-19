# JSON fidelity of the official `Value`

The official SDK carries arbitrary JSON (tool arguments, results, `_meta`, task
results) as `MCP.Value`, decoded with `JSONDecoder` and encoded with
`JSONEncoder`. `Tests/ValueFidelityTests` pins what that keeps and loses; this
page says what it means for the add-ons. Checked against official 1.0.0
(main 441ccb2) on Swift 6.4.4, Linux.

| Input | What `Value` does |
|---|---|
| Object key order | Lost; keys come out in dictionary (or sorted) order |
| Integers in Int64 range, including above 2^53 | Kept exactly (`.int`) |
| Integers outside Int64 | Become `Double`: `9223372036854775808` → `9.223372036854776e+18` |
| Decimals beyond Double precision | Rounded to Double |
| `1.0`, `2.0e0`, `1E2` | Become integers: `1`, `2`, `100` |
| `-0.0`, `-0` | Become `0` |
| Duplicate keys | One value is kept, no error |
| `1e400`, lone surrogates (`"\ud800"`), nesting deeper than ~512 | Refused when decoding |
| NUL and other control characters in strings | Kept |

## Consequences

- **MCPFS (Swift-JSON):** Swift-JSON keeps key order, exact number text and
  rejects duplicate keys. Converting a Swift-JSON document to `Value` is lossy
  for the cases above. The MCPFS adapter must either keep payloads that need
  exactness out of `Value` (for example as a base64 or text field it parses
  itself) or document that the wire form is normalized. Digests or signatures
  computed over the original bytes will not match bytes re-encoded from `Value`.
- **Task store:** `SQLiteTaskStore` stores the `TaskRecord` encoding, so a result
  read back can differ from the one written (`.double(1)` reads back as
  `.int(1)`). Its compare-and-set accepts both forms; see the tests
  `compareAndSetAfterRoundTrip`.
- **Schema validation add-on:** validate the `Value` the handler sees, not the
  raw bytes, and expect integral doubles to arrive as integers (JSON Schema
  treats `1.0` and `1` as the same `integer` anyway).
- **Upstream:** none of these are bugs in the SDK; they follow from `Value`
  being a plain Swift enum over `JSONDecoder`. Do not file them as issues.
