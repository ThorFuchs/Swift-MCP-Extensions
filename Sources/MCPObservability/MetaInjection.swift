// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Adds entries to `params._meta` of one encoded JSON-RPC request or notification
/// without decoding and re-encoding it: every other byte of the message stays as it was,
/// so numbers, key order and string spellings are untouched.
///
/// It gives up, and the message goes out unchanged, when the message isn't a single
/// object, when `params` or `_meta` isn't an object, when a key it must compare is
/// written with escapes, when a key appears twice, or when `_meta` already holds one of
/// the keys to add: context the caller put there wins.
enum MetaInjection {
    static func inject(_ entries: [(key: String, value: String)], into data: Data) -> Data? {
        guard !entries.isEmpty else { return nil }
        let bytes = [UInt8](data)
        let scanner = JSONScanner(bytes: bytes)
        let start = scanner.skipWhitespace(0)
        guard start < bytes.count, bytes[start] == .openBrace,
            let top = scanner.members(ofObjectAt: start),
            scanner.skipWhitespace(top.close + 1) == bytes.count,
            !top.members.contains(where: \.keyEscaped)
        else { return nil }

        let rendered = entries.map { "\(jsonString($0.key)):\(jsonString($0.value))" }.joined(separator: ",")
        let params = top.members.filter { $0.key == "params" }
        guard params.count <= 1 else { return nil }

        guard let param = params.first else {
            let separator = top.members.isEmpty ? "" : ","
            return splice(bytes, at: top.close, "\(separator)\"params\":{\"_meta\":{\(rendered)}}")
        }
        guard bytes[param.valueStart] == .openBrace,
            let paramMembers = scanner.members(ofObjectAt: param.valueStart),
            !paramMembers.members.contains(where: \.keyEscaped)
        else { return nil }
        let metas = paramMembers.members.filter { $0.key == "_meta" }
        guard metas.count <= 1 else { return nil }

        guard let meta = metas.first else {
            let separator = paramMembers.members.isEmpty ? "" : ","
            return splice(bytes, at: param.valueStart + 1, "\"_meta\":{\(rendered)}\(separator)")
        }
        guard bytes[meta.valueStart] == .openBrace,
            let metaMembers = scanner.members(ofObjectAt: meta.valueStart),
            !metaMembers.members.contains(where: \.keyEscaped)
        else { return nil }
        let present = Set(metaMembers.members.map(\.key))
        guard !entries.contains(where: { present.contains($0.key) }) else { return nil }
        let separator = metaMembers.members.isEmpty ? "" : ","
        return splice(bytes, at: meta.valueStart + 1, "\(rendered)\(separator)")
    }

    private static func splice(_ bytes: [UInt8], at index: Int, _ text: String) -> Data {
        var result = Data(capacity: bytes.count + text.utf8.count)
        result.append(contentsOf: bytes[..<index])
        result.append(contentsOf: Array(text.utf8))
        result.append(contentsOf: bytes[index...])
        return result
    }

    static func jsonString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20:
                let hex = String(scalar.value, radix: 16)
                out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}

/// Finds members of JSON objects by structure alone. It does not validate the document;
/// the transport's peer does that.
struct JSONScanner {
    struct Member {
        var key: String
        var keyEscaped: Bool
        var valueStart: Int
        var valueEnd: Int
    }

    let bytes: [UInt8]

    func skipWhitespace(_ index: Int) -> Int {
        var index = index
        while index < bytes.count, bytes[index] == 0x20 || bytes[index] == 0x09 || bytes[index] == 0x0A || bytes[index] == 0x0D {
            index += 1
        }
        return index
    }

    /// The index after the string that starts at `index`, and whether it holds an escape.
    func endOfString(at index: Int) -> (end: Int, escaped: Bool)? {
        guard index < bytes.count, bytes[index] == .quote else { return nil }
        var cursor = index + 1
        var escaped = false
        while cursor < bytes.count {
            switch bytes[cursor] {
            case .backslash:
                escaped = true
                cursor += 2
            case .quote:
                return (cursor + 1, escaped)
            default:
                cursor += 1
            }
        }
        return nil
    }

    /// The index after the value that starts at `index`.
    func endOfValue(at index: Int) -> Int? {
        guard index < bytes.count else { return nil }
        switch bytes[index] {
        case .quote:
            return endOfString(at: index)?.end
        case .openBrace, .openBracket:
            var depth = 0
            var cursor = index
            while cursor < bytes.count {
                switch bytes[cursor] {
                case .quote:
                    guard let end = endOfString(at: cursor)?.end else { return nil }
                    cursor = end
                    continue
                case .openBrace, .openBracket:
                    depth += 1
                case .closeBrace, .closeBracket:
                    depth -= 1
                    if depth == 0 { return cursor + 1 }
                default:
                    break
                }
                cursor += 1
            }
            return nil
        default:
            var cursor = index
            while cursor < bytes.count {
                switch bytes[cursor] {
                case .comma, .closeBrace, .closeBracket, 0x20, 0x09, 0x0A, 0x0D: return cursor > index ? cursor : nil
                default: cursor += 1
                }
            }
            return cursor > index ? cursor : nil
        }
    }

    /// The members of the object that starts at `index`, and the index of its closing brace.
    func members(ofObjectAt index: Int) -> (members: [Member], close: Int)? {
        guard index < bytes.count, bytes[index] == .openBrace else { return nil }
        var cursor = skipWhitespace(index + 1)
        var members: [Member] = []
        if cursor < bytes.count, bytes[cursor] == .closeBrace { return (members, cursor) }
        while true {
            guard let (keyEnd, escaped) = endOfString(at: cursor) else { return nil }
            let key = String(decoding: bytes[(cursor + 1)..<(keyEnd - 1)], as: UTF8.self)
            cursor = skipWhitespace(keyEnd)
            guard cursor < bytes.count, bytes[cursor] == .colon else { return nil }
            let valueStart = skipWhitespace(cursor + 1)
            guard let valueEnd = endOfValue(at: valueStart) else { return nil }
            members.append(Member(key: key, keyEscaped: escaped, valueStart: valueStart, valueEnd: valueEnd))
            cursor = skipWhitespace(valueEnd)
            guard cursor < bytes.count else { return nil }
            if bytes[cursor] == .comma {
                cursor = skipWhitespace(cursor + 1)
            } else if bytes[cursor] == .closeBrace {
                return (members, cursor)
            } else {
                return nil
            }
        }
    }
}

extension UInt8 {
    fileprivate static let quote = UInt8(ascii: "\"")
    fileprivate static let backslash = UInt8(ascii: "\\")
    fileprivate static let openBrace = UInt8(ascii: "{")
    fileprivate static let closeBrace = UInt8(ascii: "}")
    fileprivate static let openBracket = UInt8(ascii: "[")
    fileprivate static let closeBracket = UInt8(ascii: "]")
    fileprivate static let comma = UInt8(ascii: ",")
    fileprivate static let colon = UInt8(ascii: ":")
}
