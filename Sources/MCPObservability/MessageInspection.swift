// SPDX-License-Identifier: Apache-2.0
import Foundation
import MCP

/// What the wrapper reads from one JSON-RPC message: the routing fields and the few
/// parameters the OpenTelemetry MCP conventions record. Payloads, arguments and results
/// are never kept.
struct InspectedMessage: Sendable {
    enum Kind: Sendable, Equatable {
        case request(ID)
        case notification
        case response(ID)
        case invalid
    }

    var kind: Kind
    var method: String?
    var toolName: String?
    var promptName: String?
    var resourceURI: String?
    /// `params.requestId` of `notifications/cancelled`.
    var cancelledRequestID: ID?
    /// The string values of `params._meta`, where trace context travels.
    var meta: [String: String] = [:]
    /// `result.protocolVersion` of a response, as an `initialize` result carries it.
    var resultProtocolVersion: String?
    var errorCode: Int?
    var errorMessage: String?
    /// `result.isError` of a response, as a failed `tools/call` carries it.
    var isToolError = false

    static let invalid = InspectedMessage(kind: .invalid)

    /// The messages in `data`: one, or each element of a batch.
    static func inspect(_ data: Data) -> [InspectedMessage] {
        let decoder = JSONDecoder()
        let first = data.first(where: { !($0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D) })
        if first == UInt8(ascii: "[") {
            guard let batch = try? decoder.decode([Lenient].self, from: data) else { return [.invalid] }
            return batch.map { $0.message.map(InspectedMessage.init) ?? .invalid }
        }
        guard let message = try? decoder.decode(WireMessage.self, from: data) else { return [.invalid] }
        return [InspectedMessage(message)]
    }

    private init(kind: Kind) { self.kind = kind }

    private init(_ wire: WireMessage) {
        if let method = wire.method {
            kind = wire.id.map(Kind.request) ?? .notification
            self.method = method
        } else if let id = wire.id, wire.hasResult || wire.error != nil {
            kind = .response(id)
        } else {
            kind = .invalid
        }
        if let params = wire.params {
            switch method {
            case "tools/call": toolName = params.name
            case "prompts/get": promptName = params.name
            case "resources/read", "resources/subscribe", "resources/unsubscribe", "notifications/resources/updated":
                resourceURI = params.uri
            case "notifications/cancelled": cancelledRequestID = params.requestID
            default: break
            }
            meta = params.meta
        }
        resultProtocolVersion = wire.result?.protocolVersion
        isToolError = wire.result?.isError == true
        errorCode = wire.error?.code
        errorMessage = wire.error?.message
    }
}

// MARK: - Lenient wire types

/// Decodes only the fields the wrapper reads; a field of an unexpected type reads as absent.
private struct WireMessage: Decodable {
    var id: ID?
    var method: String?
    var params: WireParams?
    var hasResult = false
    var result: WireResult?
    var error: WireError?

    private enum Keys: String, CodingKey { case id, method, params, result, error }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        id = try? container.decodeIfPresent(ID.self, forKey: .id)
        method = try? container.decodeIfPresent(String.self, forKey: .method)
        params = try? container.decodeIfPresent(WireParams.self, forKey: .params)
        hasResult = container.contains(.result)
        result = try? container.decodeIfPresent(WireResult.self, forKey: .result)
        error = try? container.decodeIfPresent(WireError.self, forKey: .error)
    }
}

private struct Lenient: Decodable {
    var message: WireMessage?
    init(from decoder: any Decoder) throws { message = try? WireMessage(from: decoder) }
}

private struct WireParams: Decodable {
    var name: String?
    var uri: String?
    var requestID: ID?
    var meta: [String: String] = [:]

    private enum Keys: String, CodingKey {
        case name, uri
        case requestID = "requestId"
        case meta = "_meta"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        name = try? container.decodeIfPresent(String.self, forKey: .name)
        uri = try? container.decodeIfPresent(String.self, forKey: .uri)
        requestID = try? container.decodeIfPresent(ID.self, forKey: .requestID)
        if let meta = try? container.nestedContainer(keyedBy: AnyKey.self, forKey: .meta) {
            for key in meta.allKeys {
                if let value = try? meta.decode(String.self, forKey: key) { self.meta[key.stringValue] = value }
            }
        }
    }
}

private struct WireResult: Decodable {
    var isError: Bool?
    var protocolVersion: String?

    private enum Keys: String, CodingKey { case isError, protocolVersion }

    init(from decoder: any Decoder) throws {
        guard let container = try? decoder.container(keyedBy: Keys.self) else { return }
        isError = try? container.decodeIfPresent(Bool.self, forKey: .isError)
        protocolVersion = try? container.decodeIfPresent(String.self, forKey: .protocolVersion)
    }
}

private struct WireError: Decodable {
    var code: Int?
    var message: String?

    private enum Keys: String, CodingKey { case code, message }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        code = try? container.decodeIfPresent(Int.self, forKey: .code)
        message = try? container.decodeIfPresent(String.self, forKey: .message)
    }
}

private struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}
