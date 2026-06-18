import Foundation

public final class URLSessionTransport: NetworkTransport, @unchecked Sendable {
    private let session: URLSession

    public init(
        configuration: URLSessionConfiguration = .default,
        delegate: URLSessionDelegate? = nil
    ) {
        configuration.waitsForConnectivity = true
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        self.session = URLSession(
            configuration: configuration,
            delegate: delegate,
            delegateQueue: nil
        )
    }

    public init(session: URLSession) {
        self.session = session
    }

    /// Convenience: build a transport with SPKI certificate pinning enabled.
    public static func withPinning(
        _ pinSets: [SPKIPinSet],
        configuration: URLSessionConfiguration = .default
    ) -> URLSessionTransport {
        URLSessionTransport(
            configuration: configuration,
            delegate: SPKIPinningDelegate(pinSets: pinSets)
        )
    }

    public func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw NetError.transport(TransportError(underlying: "Non-HTTP response"))
            }
            return (data, http)
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw NetError.cancelled(.init(reason: .userInitiated))
        } catch let netError as NetError {
            throw netError
        } catch {
            throw NetError.transport(TransportError.from(error))
        }
    }
}
