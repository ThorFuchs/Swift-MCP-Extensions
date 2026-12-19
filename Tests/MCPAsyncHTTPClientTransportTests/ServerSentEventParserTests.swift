// SPDX-License-Identifier: Apache-2.0
import Foundation
@testable import MCPAsyncHTTPClientTransport
import Testing

@Suite("Server-sent event parser")
struct ServerSentEventParserTests {
    private func parse(_ chunks: [String], limit: Int = 1024) throws -> ([ServerSentEvent], ServerSentEventParser) {
        var parser = ServerSentEventParser(maximumBytes: limit)
        var events: [ServerSentEvent] = []
        for chunk in chunks { events += try parser.feed(Array(chunk.utf8)) }
        return (events, parser)
    }

    @Test("Events split across chunks, with every line ending")
    func lineEndings() throws {
        let (events, _) = try parse(["data: a\r", "\ndata: b\n", "\nda", "ta: c\r\r", "data:d\n\n"])
        #expect(events.map(\.data.text) == ["a\nb", "c", "d"])
        #expect(events.allSatisfy { $0.type == "message" })
    }

    @Test("Comments, priming events and unknown fields carry no message")
    func ignored() throws {
        let (events, parser) = try parse([": keep-alive\n\n", "id: 7\ndata\n\n", "id: 8\nfoo: bar\n\n"])
        #expect(events.map(\.data.text) == [""])
        #expect(parser.lastEventID == "8")
    }

    @Test("Event type, id and retry")
    func fields() throws {
        let (events, parser) = try parse(["event: other\nid: x1\nretry: 250\ndata: {}\n\n", "data: y\n\n", "retry: soon\n\n"])
        #expect(events == [
            ServerSentEvent(type: "other", data: Data("{}".utf8), id: "x1"),
            ServerSentEvent(type: "message", data: Data("y".utf8), id: nil),
        ])
        #expect(parser.lastEventID == "x1")
        #expect(parser.retry == 250)
    }

    @Test("A byte order mark at the start is skipped")
    func byteOrderMark() throws {
        var parser = ServerSentEventParser(maximumBytes: 64)
        let events = try parser.feed([0xEF, 0xBB, 0xBF] + Array("data: a\n\n".utf8))
        #expect(events.map(\.data.text) == ["a"])
    }

    @Test("An unterminated event is dropped at the end")
    func unterminated() throws {
        var (events, parser) = try parse(["data: a\n\ndata: b\n"])
        parser.finish()
        #expect(events.map(\.data.text) == ["a"])
    }

    @Test("Lines and events above the limit are refused")
    func limit() throws {
        #expect(throws: ServerSentEventError.eventTooLarge(limit: 8)) {
            _ = try parse(["data: 0123456789\n\n"], limit: 8)
        }
        #expect(throws: ServerSentEventError.eventTooLarge(limit: 8)) {
            _ = try parse(["data:0123\ndata:4567\ndata:8\n\n"], limit: 8)
        }
    }
}
