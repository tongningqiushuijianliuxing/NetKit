import Foundation

/// Runtime helpers used by code synthesized from `@Endpoint`.
///
/// The namespace is intentionally underscored: it has to be `public` so that the macro's
/// expanded code can call into it from any module, but it is *not* part of the supported
/// surface area — call sites should always go through the generated members.
public enum _NetKitMacroSupport {
    /// Returns one `URLQueryItem` for a scalar value, or N items for an array (`?tag=a&tag=b`).
    /// Falls back to `String(describing:)` so user-defined `CustomStringConvertible` and the
    /// majority of stdlib types just work without forcing a protocol constraint.
    @inlinable
    public static func queryItems<V>(name: String, value: V) -> [URLQueryItem] {
        if let array = value as? [Any] {
            return array.map { URLQueryItem(name: name, value: String(describing: $0)) }
        }
        return [URLQueryItem(name: name, value: String(describing: value))]
    }

    /// Used by `@Body` synthesis. Returns `.encodingFailed` instead of trapping on encode errors.
    public static func jsonBody<T: Encodable>(from value: T, label: String) -> RequestBody {
        do {
            return .json(try JSONEncoder().encode(value))
        } catch {
            return .encodingFailed(label: label, message: String(describing: error))
        }
    }
}
