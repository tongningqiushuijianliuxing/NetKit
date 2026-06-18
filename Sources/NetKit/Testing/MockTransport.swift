import Foundation

/// In-memory transport for unit tests. Register handlers by predicate; first match wins.
public actor MockTransport: NetworkTransport {
    public typealias Handler = @Sendable (URLRequest) async throws -> MockResponse

    public struct MockResponse: Sendable {
        public var statusCode: Int
        public var headers: [String: String]
        public var data: Data
        public var delay: TimeInterval

        public init(
            statusCode: Int = 200,
            headers: [String: String] = ["Content-Type": "application/json"],
            data: Data = Data(),
            delay: TimeInterval = 0
        ) {
            self.statusCode = statusCode
            self.headers = headers
            self.data = data
            self.delay = delay
        }

        public static func json(_ object: Any, status: Int = 200) -> MockResponse {
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return MockResponse(statusCode: status, data: data)
        }

        public static func status(_ code: Int) -> MockResponse {
            MockResponse(statusCode: code)
        }
    }

    private struct Entry {
        let predicate: @Sendable (URLRequest) -> Bool
        let handler: Handler
    }

    private var entries: [Entry] = []
    private(set) public var recordedRequests: [URLRequest] = []
    private(set) public var callCounts: [String: Int] = [:]

    public init() {}

    public func register(
        match: @escaping @Sendable (URLRequest) -> Bool,
        handler: @escaping Handler
    ) {
        entries.append(.init(predicate: match, handler: handler))
    }

    public func stub(
        path: String,
        method: HTTPMethod? = nil,
        handler: @escaping Handler
    ) {
        register(match: { req in
            if let method, req.httpMethod?.uppercased() != method.rawValue { return false }
            return req.url?.path == path
        }, handler: handler)
    }

    public func stub(
        path: String,
        method: HTTPMethod? = nil,
        response: MockResponse
    ) {
        stub(path: path, method: method) { _ in response }
    }

    public func reset() {
        entries.removeAll()
        recordedRequests.removeAll()
        callCounts.removeAll()
    }

    public func callCount(forPath path: String) -> Int {
        callCounts[path, default: 0]
    }

    public func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        recordedRequests.append(request)
        if let path = request.url?.path {
            callCounts[path, default: 0] += 1
        }

        guard let entry = entries.first(where: { $0.predicate(request) }) else {
            throw NetError.transport(TransportError(
                underlying: "No mock for \(request.httpMethod ?? "?") \(request.url?.absoluteString ?? "?")"
            ))
        }
        let response = try await entry.handler(request)
        if response.delay > 0 {
            try await Task.sleep(nanoseconds: UInt64(response.delay * 1_000_000_000))
        }
        guard let url = request.url else {
            throw NetError.transport(TransportError(underlying: "Mock request has no URL"))
        }
        let http = HTTPURLResponse(
            url: url,
            statusCode: response.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: response.headers
        )!
        return (response.data, http)
    }
}

extension MockTransport: UploadingTransport {
    public func upload(
        _ request: URLRequest,
        from fileURL: URL,
        progress: UploadProgressReporter
    ) async throws -> (Data, HTTPURLResponse) {
        _ = fileURL
        progress.urlSession(URLSession.shared, task: URLSession.shared.dataTask(with: request), didSendBodyData: 1, totalBytesSent: 1, totalBytesExpectedToSend: 1)
        return try await execute(request)
    }
}
