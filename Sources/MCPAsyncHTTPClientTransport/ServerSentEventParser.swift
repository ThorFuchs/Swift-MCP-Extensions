// SPDX-License-Identifier: Apache-2.0
import Foundation

/// One `text/event-stream` event.
struct ServerSentEvent: Equatable, Sendable {
    /// The `event` field, `"message"` when the event named none.
    var type: String
    /// The `data` lines joined with `\n`.
    var data: Data
    /// The `id` field of this event, if it had one.
    var id: String?
}

/// Errors of ``ServerSentEventParser``.
enum ServerSentEventError: Error, Equatable {
    /// A line, or the data of one event, is longer than the limit.
    case eventTooLarge(limit: Int)
}

/// An incremental parser for the HTML `text/event-stream` format.
///
/// Feed it bytes as they arrive; it returns the events they complete. Lines end in
/// CRLF, LF or CR. A line starting with `:` is a comment (keep-alive) and ignored.
/// The parser keeps the last event ID and the last `retry` value it saw.
///
/// - SeeAlso: https://html.spec.whatwg.org/multipage/server-sent-events.html#parsing-an-event-stream
struct ServerSentEventParser: Sendable {
    /// The most bytes one line, or the data of one event, may hold.
    let maximumBytes: Int

    /// The last event ID the stream set (the `id` field persists across events).
    private(set) var lastEventID: String?
    /// The last valid `retry` field, in milliseconds.
    private(set) var retry: Int?

    private var line: [UInt8] = []
    private var lastWasCR = false
    private var sawBOMCheck = false
    private var data: [UInt8] = []
    private var hasData = false
    private var eventType = ""
    private var eventIDSeen = false

    init(maximumBytes: Int) {
        self.maximumBytes = maximumBytes
    }

    /// Parses `bytes` and returns the events they complete.
    mutating func feed<Bytes: Sequence>(_ bytes: Bytes) throws -> [ServerSentEvent] where Bytes.Element == UInt8 {
        var events: [ServerSentEvent] = []
        for byte in bytes {
            if lastWasCR {
                lastWasCR = false
                if byte == UInt8(ascii: "\n") { continue }
            }
            switch byte {
            case UInt8(ascii: "\r"):
                lastWasCR = true
                if let event = try endLine() { events.append(event) }
            case UInt8(ascii: "\n"):
                if let event = try endLine() { events.append(event) }
            default:
                guard line.count < maximumBytes else { throw ServerSentEventError.eventTooLarge(limit: maximumBytes) }
                line.append(byte)
            }
        }
        return events
    }

    /// Ends the stream. An event without its closing blank line is dropped, as the
    /// HTML standard requires.
    mutating func finish() {
        line.removeAll()
        resetEvent()
    }

    private mutating func endLine() throws -> ServerSentEvent? {
        defer { line.removeAll(keepingCapacity: true) }
        if !sawBOMCheck {
            sawBOMCheck = true
            if line.starts(with: [0xEF, 0xBB, 0xBF]) { line.removeFirst(3) }
        }
        if line.isEmpty { return dispatch() }
        if line.first == UInt8(ascii: ":") { return nil }
        let field: ArraySlice<UInt8>
        var value: ArraySlice<UInt8>
        if let colon = line.firstIndex(of: UInt8(ascii: ":")) {
            field = line[..<colon]
            value = line[(colon + 1)...]
            if value.first == UInt8(ascii: " ") { value = value.dropFirst() }
        } else {
            field = line[...]
            value = []
        }
        switch String(decoding: field, as: UTF8.self) {
        case "data":
            let added = value.count + (hasData ? 1 : 0)
            guard data.count + added <= maximumBytes else { throw ServerSentEventError.eventTooLarge(limit: maximumBytes) }
            if hasData { data.append(UInt8(ascii: "\n")) }
            data.append(contentsOf: value)
            hasData = true
        case "event":
            eventType = String(decoding: value, as: UTF8.self)
        case "id":
            if !value.contains(0) {
                lastEventID = String(decoding: value, as: UTF8.self)
                eventIDSeen = true
            }
        case "retry":
            if !value.isEmpty, value.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
                let milliseconds = Int(String(decoding: value, as: UTF8.self))
            {
                retry = milliseconds
            }
        default:
            break
        }
        return nil
    }

    private mutating func dispatch() -> ServerSentEvent? {
        defer { resetEvent() }
        guard hasData else { return nil }
        return ServerSentEvent(
            type: eventType.isEmpty ? "message" : eventType, data: Data(data),
            id: eventIDSeen ? lastEventID : nil)
    }

    private mutating func resetEvent() {
        data.removeAll(keepingCapacity: true)
        hasData = false
        eventType = ""
        eventIDSeen = false
    }
}
