import Foundation

public enum UploadEvent: Sendable {
    case progress(sent: Int64, total: Int64, fraction: Double)
    case completed(NetResponse)
}

/// Aggregates URLSession delegate callbacks into a Sendable async stream of progress events.
/// Lives until the underlying task completes; cancel via the returned `Task.cancel()`.
public final class UploadProgressReporter: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let continuation: AsyncThrowingStream<UploadEvent, Error>.Continuation
    private var totalBytesExpected: Int64 = 0

    public let stream: AsyncThrowingStream<UploadEvent, Error>

    public override init() {
        var cont: AsyncThrowingStream<UploadEvent, Error>.Continuation!
        self.stream = AsyncThrowingStream<UploadEvent, Error> { cont = $0 }
        self.continuation = cont
        super.init()
    }

    public func finish(with response: NetResponse) {
        continuation.yield(.completed(response))
        continuation.finish()
    }

    public func fail(with error: Error) {
        continuation.finish(throwing: error)
    }

    // MARK: URLSessionTaskDelegate

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        totalBytesExpected = totalBytesExpectedToSend
        let fraction = totalBytesExpectedToSend > 0
            ? Double(totalBytesSent) / Double(totalBytesExpectedToSend)
            : 0
        continuation.yield(.progress(
            sent: totalBytesSent,
            total: totalBytesExpectedToSend,
            fraction: fraction
        ))
    }
}
