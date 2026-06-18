import Foundation

/// Events emitted while a background upload/download is in flight.
public enum TransferEvent: Sendable {
    case progress(transferID: String, sent: Int64, total: Int64, fraction: Double)
    case completed(transferID: String, response: NetResponse)
    case failed(transferID: String, error: NetError, resumeData: Data?)
}

/// Owns a single `URLSession(configuration: .background(identifier:))`.
///
/// Background sessions are *process-wide* singletons keyed by identifier — iOS keeps them
/// alive even if the app is suspended, and the system will relaunch the app in the background
/// when transfers complete. Each app/extension should construct exactly one manager and
/// hold onto it for the lifetime of the process.
///
/// Limitations baked in:
///  * Only uploads from disk files and downloads to disk are supported (system constraint).
///  * `cancel(...)` returns `resumeData` for downloads only; uploads cannot resume.
///  * State persists in the session itself; you can re-attach by constructing the manager
///    with the same identifier after a process restart and calling `outstandingTransfers()`.
public final class BackgroundTransferManager: NSObject, @unchecked Sendable {
    public struct Configuration: Sendable {
        public var identifier: String
        public var allowsCellular: Bool
        public var discretionary: Bool
        public var isSendingFromAppExtension: Bool

        public init(
            identifier: String,
            allowsCellular: Bool = true,
            discretionary: Bool = false,
            isSendingFromAppExtension: Bool = false
        ) {
            self.identifier = identifier
            self.allowsCellular = allowsCellular
            self.discretionary = discretionary
            self.isSendingFromAppExtension = isSendingFromAppExtension
        }
    }

    private let configuration: Configuration
    private let logger: any NetworkLogger
    private let registry: TransferRegistry
    private var sessionStorage: URLSession?
    private let sessionLock = NSLock()

    public init(configuration: Configuration, logger: any NetworkLogger = OSNetworkLogger()) {
        self.configuration = configuration
        self.logger = logger
        self.registry = TransferRegistry()
        super.init()
    }

    // MARK: - Public API

    /// Submit a streamed upload. The returned stream stays open until the transfer finishes,
    /// fails, or the caller cancels it. Multiple concurrent uploads are fine — each has its own
    /// transferID for correlation.
    public func upload(
        _ request: URLRequest,
        fromFile fileURL: URL,
        transferID: String = UUID().uuidString
    ) -> AsyncThrowingStream<TransferEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { [self] in
                let session = ensureSession()
                let task = session.uploadTask(with: request, fromFile: fileURL)
                await registry.register(taskIdentifier: task.taskIdentifier, transferID: transferID, continuation: continuation)
                task.taskDescription = transferID
                task.resume()
                continuation.onTermination = { reason in
                    if case .cancelled = reason {
                        task.cancel()
                    }
                }
            }
        }
    }

    /// Submit a download. Use `resumeData` returned by a prior `cancel(...)` to continue
    /// where the previous attempt stopped.
    public func download(
        _ request: URLRequest? = nil,
        resumeData: Data? = nil,
        transferID: String = UUID().uuidString
    ) -> AsyncThrowingStream<TransferEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { [self] in
                let session = ensureSession()
                let task: URLSessionDownloadTask
                if let resumeData {
                    task = session.downloadTask(withResumeData: resumeData)
                } else if let request {
                    task = session.downloadTask(with: request)
                } else {
                    continuation.finish(throwing: NetError.invalidRequest(
                        reason: "download() requires either a request or resumeData"
                    ))
                    return
                }
                await registry.register(taskIdentifier: task.taskIdentifier, transferID: transferID, continuation: continuation)
                task.taskDescription = transferID
                task.resume()
                continuation.onTermination = { reason in
                    if case .cancelled = reason {
                        // For downloads, the system can provide resumeData via the delegate path
                        // after cancelByProducingResumeData; consumers wanting that should call
                        // BackgroundTransferManager.cancel(transferID:producingResumeData:) instead.
                        task.cancel()
                    }
                }
            }
        }
    }

    /// Cancel a transfer. For downloads, `producingResumeData=true` requests resumable bytes
    /// — they arrive via the `.failed` event with `resumeData` populated.
    public func cancel(transferID: String, producingResumeData: Bool = false) async {
        let session = ensureSession()
        let tasks = await allTasks(in: session)
        guard let task = tasks.first(where: { $0.taskDescription == transferID }) else { return }
        if producingResumeData, let download = task as? URLSessionDownloadTask {
            let data = await download.cancelByProducingResumeData()
            await registry.finishWithFailure(
                taskIdentifier: task.taskIdentifier,
                error: NetError.cancelled(.init(reason: .userInitiated)),
                resumeData: data
            )
        } else {
            task.cancel()
        }
    }

    /// On process restart, call this to see which transfers the system kept running so you can
    /// re-attach event streams to them.
    public func outstandingTransfers() async -> [String] {
        let session = ensureSession()
        let tasks = await allTasks(in: session)
        return tasks.compactMap { $0.taskDescription }
    }

    /// Attach an event stream to an already-running task that the system kept alive across a
    /// process restart. Returns nil if no task with that ID exists.
    public func attach(to transferID: String) async -> AsyncThrowingStream<TransferEvent, Error>? {
        let session = ensureSession()
        let tasks = await allTasks(in: session)
        guard let task = tasks.first(where: { $0.taskDescription == transferID }) else { return nil }
        return AsyncThrowingStream { continuation in
            Task { [self] in
                await registry.register(
                    taskIdentifier: task.taskIdentifier,
                    transferID: transferID,
                    continuation: continuation
                )
            }
        }
    }

    // MARK: - Session lifecycle

    private func ensureSession() -> URLSession {
        sessionLock.lock(); defer { sessionLock.unlock() }
        if let session = sessionStorage { return session }
        let config = URLSessionConfiguration.background(withIdentifier: configuration.identifier)
        config.allowsCellularAccess = configuration.allowsCellular
        config.isDiscretionary = configuration.discretionary
        config.sessionSendsLaunchEvents = !configuration.isSendingFromAppExtension
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        sessionStorage = session
        return session
    }

    /// Tears down the background `URLSession`, cancelling in-flight tasks and breaking the
    /// delegate retain cycle. Safe to call multiple times. Invoked automatically on deinit.
    public func invalidate() {
        sessionLock.lock()
        let session = sessionStorage
        sessionStorage = nil
        sessionLock.unlock()
        session?.finishTasksAndInvalidate()
    }

    deinit {
        invalidate()
    }

    private func allTasks(in session: URLSession) async -> [URLSessionTask] {
        await withCheckedContinuation { continuation in
            session.getAllTasks { tasks in continuation.resume(returning: tasks) }
        }
    }
}

// MARK: - URLSessionDelegate

extension BackgroundTransferManager: URLSessionDataDelegate, URLSessionDownloadDelegate {
    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        let fraction = totalBytesExpectedToSend > 0
            ? Double(totalBytesSent) / Double(totalBytesExpectedToSend)
            : 0
        let transferID = task.taskDescription ?? "?"
        Task { [registry, taskIdentifier = task.taskIdentifier] in
            await registry.emit(
                taskIdentifier: taskIdentifier,
                event: .progress(
                    transferID: transferID,
                    sent: totalBytesSent,
                    total: totalBytesExpectedToSend,
                    fraction: fraction
                )
            )
        }
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let fraction = totalBytesExpectedToWrite > 0
            ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            : 0
        let transferID = downloadTask.taskDescription ?? "?"
        Task { [registry, taskIdentifier = downloadTask.taskIdentifier] in
            await registry.emit(
                taskIdentifier: taskIdentifier,
                event: .progress(
                    transferID: transferID,
                    sent: totalBytesWritten,
                    total: totalBytesExpectedToWrite,
                    fraction: fraction
                )
            )
        }
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // Move the file out of the temp area before the delegate returns, otherwise the system
        // deletes it. We expose the moved URL to consumers via the metadata in NetResponse.
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("netkit-download-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: dest)
        } catch {
            // If moving fails, fall back to the original URL which will likely be deleted soon.
        }
        let transferID = downloadTask.taskDescription ?? "?"
        let httpStatus = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        var headers: [String: String] = [:]
        if let http = downloadTask.response as? HTTPURLResponse {
            for (k, v) in http.allHeaderFields {
                if let key = k as? String, let value = v as? String { headers[key] = value }
            }
        }
        let response = NetResponse(
            statusCode: httpStatus,
            headers: headers,
            data: Data(),
            url: dest,
            metrics: ResponseMetrics(bytesReceived: 0)
        )
        Task { [registry, taskIdentifier = downloadTask.taskIdentifier] in
            await registry.emit(
                taskIdentifier: taskIdentifier,
                event: .completed(transferID: transferID, response: response)
            )
        }
    }

    public func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        Task { [registry, taskIdentifier = dataTask.taskIdentifier] in
            await registry.appendUploadResponseBody(taskIdentifier: taskIdentifier, data: data)
        }
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        let transferID = task.taskDescription ?? "?"
        if let error {
            let urlError = error as NSError
            let resumeData = urlError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
            let netError: NetError
            if (error as? URLError)?.code == .cancelled {
                netError = .cancelled(.init(reason: .userInitiated))
            } else {
                netError = .transport(TransportError.from(error))
            }
            Task { [registry, taskIdentifier = task.taskIdentifier] in
                await registry.finishWithFailure(
                    taskIdentifier: taskIdentifier,
                    error: netError,
                    resumeData: resumeData
                )
            }
        } else if let http = task.response as? HTTPURLResponse, !(task is URLSessionDownloadTask) {
            var headers: [String: String] = [:]
            for (k, v) in http.allHeaderFields {
                if let key = k as? String, let value = v as? String { headers[key] = value }
            }
            Task { [registry, taskIdentifier = task.taskIdentifier] in
                await registry.finishUpload(
                    taskIdentifier: taskIdentifier,
                    transferID: transferID,
                    statusCode: http.statusCode,
                    headers: headers,
                    url: http.url
                )
            }
        }
        // Download success path was already emitted via didFinishDownloadingTo.
    }
}

// MARK: - Per-task registry

private actor TransferRegistry {
    typealias Continuation = AsyncThrowingStream<TransferEvent, Error>.Continuation

    private struct Entry {
        var transferID: String
        var continuation: Continuation
        var uploadResponseBody: Data
    }

    private var entries: [Int: Entry] = [:]

    func register(taskIdentifier: Int, transferID: String, continuation: Continuation) {
        entries[taskIdentifier] = Entry(transferID: transferID, continuation: continuation, uploadResponseBody: Data())
    }

    func emit(taskIdentifier: Int, event: TransferEvent) {
        entries[taskIdentifier]?.continuation.yield(event)
        if case .completed = event {
            entries[taskIdentifier]?.continuation.finish()
            entries.removeValue(forKey: taskIdentifier)
        }
    }

    func appendUploadResponseBody(taskIdentifier: Int, data: Data) {
        entries[taskIdentifier]?.uploadResponseBody.append(data)
    }

    func finishUpload(
        taskIdentifier: Int,
        transferID: String,
        statusCode: Int,
        headers: [String: String],
        url: URL?
    ) {
        guard let entry = entries[taskIdentifier] else { return }
        let response = NetResponse(
            statusCode: statusCode,
            headers: headers,
            data: entry.uploadResponseBody,
            url: url,
            metrics: ResponseMetrics(bytesReceived: Int64(entry.uploadResponseBody.count))
        )
        entry.continuation.yield(.completed(transferID: transferID, response: response))
        entry.continuation.finish()
        entries.removeValue(forKey: taskIdentifier)
    }

    func finishWithFailure(taskIdentifier: Int, error: NetError, resumeData: Data?) {
        guard let entry = entries[taskIdentifier] else { return }
        entry.continuation.yield(.failed(transferID: entry.transferID, error: error, resumeData: resumeData))
        entry.continuation.finish()
        entries.removeValue(forKey: taskIdentifier)
    }
}
