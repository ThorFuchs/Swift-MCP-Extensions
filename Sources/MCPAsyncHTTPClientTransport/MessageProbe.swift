// SPDX-License-Identifier: Apache-2.0
import Foundation
import MCP

/// What the transport reads from a JSON-RPC message: its kind, its ID, its method and
/// the protocol version in its `_meta`. It never decodes `params` or `result` values.
struct MessageProbe: Sendable {
    var id: ID?
    var method: String?
    /// Whether the message is a response (`result` or `error`).
    var isResponse = false
    /// `params._meta["io.modelcontextprotocol/protocolVersion"]`.
    var protocolVersion: String?
    /// `params.name` (the tool of a `tools/call`), for authorization challenges.
    var name: String?
    /// `params.requestId` of a `notifications/cancelled`.
    var cancelledRequestID: ID?

    var isRequest: Bool { method != nil && id != nil }

    /// Probes one message, or every message of a batch. Unreadable JSON gives no probes.
    static func probe(_ data: Data) -> [MessageProbe] {
        let decoder = JSONDecoder()
        if let single = try? decoder.decode(Single.self, from: data) {
            return [single.probe]
        }
        if let batch = try? decoder.decode([Single].self, from: data) {
            return batch.map(\.probe)
        }
        return []
    }

    /// The method for an authorization challenge's `operationKey`: the method, and for
    /// `tools/call` the tool's name after a space.
    var operationKey: String? {
        guard let method, !method.isEmpty else { return nil }
        if method == "tools/call", let name, !name.isEmpty { return "\(method) \(name)" }
        return method
    }

    private struct Single: Decodable {
        var probe = MessageProbe()

        private enum Keys: String, CodingKey { case id, method, params, result, error }
        private enum ParamsKeys: String, CodingKey { case _meta, name, requestId }
        private struct MetaKeyName: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            probe.id = try? container.decodeIfPresent(ID.self, forKey: .id)
            probe.method = try? container.decodeIfPresent(String.self, forKey: .method)
            probe.isResponse = probe.method == nil && (container.contains(.result) || container.contains(.error))
            guard probe.method != nil, let params = try? container.nestedContainer(keyedBy: ParamsKeys.self, forKey: .params)
            else { return }
            probe.name = try? params.decodeIfPresent(String.self, forKey: .name)
            if probe.method == "notifications/cancelled" {
                probe.cancelledRequestID = try? params.decodeIfPresent(ID.self, forKey: .requestId)
            }
            if let meta = try? params.nestedContainer(keyedBy: MetaKeyName.self, forKey: ._meta) {
                probe.protocolVersion = try? meta.decodeIfPresent(
                    String.self, forKey: MetaKeyName(stringValue: MetaKey.protocolVersion))
            }
        }
    }
}
