// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing

@testable import MCPObservability

@Suite("Splicing trace context into params._meta")
struct MetaInjectionTests {
    private let entries = [(key: "traceparent", value: "00-abc-def-01"), (key: "tracestate", value: "a=\"b\"")]
    private let rendered = #""traceparent":"00-abc-def-01","tracestate":"a=\"b\"""#

    private func inject(_ json: String) -> String? {
        MetaInjection.inject(entries, into: Data(json.utf8)).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test("A message without params gets params")
    func noParams() {
        #expect(inject(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#) == #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"_meta":{\#(rendered)}}}"#)
        #expect(inject(" { } ") == #" { "params":{"_meta":{\#(rendered)}}} "#)
    }

    @Test("Params without _meta get _meta first, other bytes unchanged")
    func noMeta() {
        #expect(inject(#"{"params":{}}"#) == #"{"params":{"_meta":{\#(rendered)}}}"#)
        #expect(
            inject(#"{"params" : { "a" : [1.0, {"}":"{"}], "b":1e400 }, "id":"x"}"#)
                == #"{"params" : {"_meta":{\#(rendered)}, "a" : [1.0, {"}":"{"}], "b":1e400 }, "id":"x"}"#)
    }

    @Test("Existing _meta keeps its entries")
    func existingMeta() {
        #expect(inject(#"{"params":{"_meta":{"k":"v"}}}"#) == #"{"params":{"_meta":{\#(rendered),"k":"v"}}}"#)
        #expect(inject(#"{"params":{"_meta":{}}}"#) == #"{"params":{"_meta":{\#(rendered)}}}"#)
    }

    @Test("It gives up rather than guess", arguments: [
        #"{"params":{"_meta":{"traceparent":"caller's"}}}"#,  // the caller's context wins
        #"[{"method":"ping"}]"#,  // batch
        #"{"params":[1]}"#,  // params not an object
        #"{"params":{"_meta":"x"}}"#,  // _meta not an object
        #"{"par\u0061ms":{}}"#,  // escaped key
        #"{"params":{},"params":{}}"#,  // duplicate key
        #"{"params":{"_meta":{},"_meta":{}}}"#,
        #"{"method":"ping"} x"#,  // trailing bytes
        #"{"method":"ping""#,  // truncated
        "",
    ])
    func refusals(json: String) {
        #expect(inject(json) == nil)
    }

    @Test("Nothing to add leaves the message alone")
    func nothingToAdd() {
        #expect(MetaInjection.inject([], into: Data("{}".utf8)) == nil)
    }

    @Test("Control characters are escaped")
    func escaping() {
        #expect(MetaInjection.jsonString("a\u{01}\n\\") == #""a\u0001\n\\""#)
    }
}
