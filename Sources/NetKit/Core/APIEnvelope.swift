import Foundation

/// Decodes a server "envelope" — the common pattern where successful payloads are nested
/// under a status/code/message wrapper:
///
///     { "code": 0, "msg": "ok", "data": { ... } }
///
/// Conform your own envelope type if your backend uses different field names. The default
/// `StandardEnvelope` covers the canonical `{code, msg, data}` shape.
public protocol APIEnvelope: Decodable, Sendable {
    associatedtype Payload: Decodable & Sendable

    var isSuccess: Bool { get }
    var businessError: BusinessError? { get }
    var payload: Payload? { get }
}

/// `{code, msg, data}` envelope. `code == 0` means success; anything else surfaces as
/// `NetError.business` carrying `code` and `msg`.
public struct StandardEnvelope<Payload: Decodable & Sendable>: APIEnvelope {
    public let code: Int
    public let msg: String?
    public let data: Payload?

    public var isSuccess: Bool { code == 0 }

    public var businessError: BusinessError? {
        guard !isSuccess else { return nil }
        return BusinessError(code: code, message: msg ?? "", raw: nil)
    }

    public var payload: Payload? { data }
}

public extension Endpoint where Response: Decodable & Sendable {
    /// Convenience for endpoints whose payload is wrapped in `StandardEnvelope<Response>`.
    /// Call from your own `decode(_:decoder:)` if you need to layer additional logic.
    func decodeStandardEnvelope(
        _ response: NetResponse,
        decoder: JSONDecoder
    ) throws -> Response {
        try Self.decodeEnvelope(
            StandardEnvelope<Response>.self,
            from: response,
            decoder: decoder
        )
    }

    static func decodeEnvelope<E: APIEnvelope>(
        _ envelopeType: E.Type,
        from response: NetResponse,
        decoder: JSONDecoder
    ) throws -> E.Payload where E.Payload == Response {
        let envelope: E
        do {
            envelope = try decoder.decode(E.self, from: response.data)
        } catch {
            throw NetError.decoding(message: String(describing: error), data: response.data)
        }
        if envelope.isSuccess, let payload = envelope.payload {
            return payload
        }
        let business = envelope.businessError
            ?? BusinessError(code: -1, message: "Envelope marked failure but no error provided", raw: response.data)
        throw NetError.business(business)
    }
}
