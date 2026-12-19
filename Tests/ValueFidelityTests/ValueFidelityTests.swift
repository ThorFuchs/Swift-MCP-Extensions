// SPDX-License-Identifier: Apache-2.0
import Foundation
import MCP
import Testing

/// Pins what the official SDK's `Value` keeps and loses when JSON passes through
/// it (`JSONDecoder` in, `JSONEncoder` out). Add-ons that hand exact JSON (for
/// example Swift-JSON documents from MCPFS) to the SDK must account for every
/// loss listed here; a failing test means the SDK changed its behaviour.
/// Docs/value-fidelity.md explains the consequences.
@Suite("Value JSON fidelity")
struct ValueFidelityTests {
    private func roundTrip(_ json: String) throws -> String {
        let value = try JSONDecoder().decode(Value.self, from: Data(json.utf8))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private func decodes(_ json: String) -> Bool {
        (try? JSONDecoder().decode(Value.self, from: Data(json.utf8))) != nil
    }

    @Test("Kept exactly", arguments: [
        ("9007199254740993", "9007199254740993"),  // above 2^53: stored as Int, not Double
        ("9223372036854775807", "9223372036854775807"),  // Int64.max
        ("-9223372036854775808", "-9223372036854775808"),  // Int64.min
        ("0.1", "0.1"),
        ("1.5e300", "1.5e+300"),
        (#""a\u0000b""#, #""a\u0000b""#),
        (#"[true,null,"x"]"#, #"[true,null,"x"]"#),
    ])
    func kept(input: String, output: String) throws {
        #expect(try roundTrip(input) == output)
    }

    @Test("Changed: object key order is not kept")
    func keyOrder() throws {
        #expect(try roundTrip(#"{"b":1,"a":2}"#) == #"{"a":2,"b":1}"#)
    }

    @Test("Changed: integers outside Int64 become Double", arguments: [
        ("9223372036854775808", "9.223372036854776e+18"),
        ("18446744073709551616", "1.8446744073709552e+19"),
    ])
    func bigIntegers(input: String, output: String) throws {
        #expect(try roundTrip(input) == output)
    }

    @Test("Changed: decimals keep only Double precision")
    func decimals() throws {
        #expect(try roundTrip("123456789012345678901234567890.5") == "1.2345678901234568e+29")
    }

    @Test("Changed: integral numbers lose their fraction and negative zero its sign", arguments: [
        ("1.0", "1"), ("2.0e0", "2"), ("1E2", "100"), ("-0.0", "0"), ("-0", "0"),
    ])
    func numberSpelling(input: String, output: String) throws {
        #expect(try roundTrip(input) == output)
    }

    @Test("Changed: a duplicate key keeps one value")
    func duplicateKeys() throws {
        let output = try roundTrip(#"{"a":1,"a":2}"#)
        #expect(output == #"{"a":1}"# || output == #"{"a":2}"#)
    }

    @Test("Refused: numbers outside Double, lone surrogates, deep nesting", arguments: [
        "1e400",
        #""\ud800""#,
        String(repeating: "[", count: 600) + String(repeating: "]", count: 600),
    ])
    func refused(input: String) {
        #expect(!decodes(input))
    }
}
