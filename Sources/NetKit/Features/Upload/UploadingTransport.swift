import Foundation

/// Transport capability for streaming uploads with progress reporting.
/// Implementations should *not* go through the standard `execute(_:)` so that they can attach
/// a delegate per task.
public protocol UploadingTransport: NetworkTransport {
    func upload(
        _ request: URLRequest,
        from fileURL: URL,
        progress: UploadProgressReporter
    ) async throws -> (Data, HTTPURLResponse)
}

/// URLSession-backed implementation. Creates a per-call session bound to the reporter so
/// delegate callbacks are isolated and we don't share mutable state across uploads.
public final class URLSessionUploadingTransport: UploadingTransport, @unchecked Sendable {
    private let baseConfiguration: URLSessionConfiguration
    private let primarySession: URLSession

    public init(configuration: URLSessionConfiguration = .default) {
        configuration.waitsForConnectivity = true
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        self.baseConfiguration = configuration
        self.primarySession = URLSession(configuration: configuration)
    }

    public func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await primarySession.data(for: request)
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

    public func upload(
        _ request: URLRequest,
        from fileURL: URL,
        progress: UploadProgressReporter
    ) async throws -> (Data, HTTPURLResponse) {
        let session = URLSession(
            configuration: baseConfiguration,
            delegate: progress,
            delegateQueue: nil
        )
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.upload(for: request, fromFile: fileURL)
            guard let http = response as? HTTPURLResponse else {
                throw NetError.transport(TransportError(underlying: "Non-HTTP upload response"))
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
