import Testing
import Foundation
@testable import NetKit

@Test func multipartBodyBuilderWritesValidFile() async throws {
    let imageBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) // real PNG header
    let payload = MultipartPayload(parts: [
        .text(name: "caption", value: "hello"),
        .data(name: "image", filename: "a.png", mimeType: "image/png", data: imageBytes),
    ])
    let url = try MultipartBodyBuilder.writeToTemporaryFile(payload)
    defer { try? FileManager.default.removeItem(at: url) }

    let bytes = try Data(contentsOf: url)

    func contains(_ s: String) -> Bool {
        bytes.range(of: Data(s.utf8)) != nil
    }

    #expect(contains("Content-Disposition: form-data; name=\"caption\""))
    #expect(contains("hello"))
    #expect(contains("Content-Disposition: form-data; name=\"image\"; filename=\"a.png\""))
    #expect(contains("Content-Type: image/png"))
    #expect(bytes.range(of: imageBytes) != nil, "binary part must be preserved verbatim")

    let closing = Data("--\(payload.boundary)--\r\n".utf8)
    #expect(bytes.suffix(closing.count) == closing)
}

@Test func uploadProgressReporterEmitsEvents() async throws {
    let reporter = UploadProgressReporter()
    let session = URLSession.shared

    // Synthesize delegate callbacks directly.
    let dataTask = session.dataTask(with: URL(string: "https://example.com")!)
    reporter.urlSession(session, task: dataTask, didSendBodyData: 256, totalBytesSent: 256, totalBytesExpectedToSend: 1024)
    reporter.urlSession(session, task: dataTask, didSendBodyData: 768, totalBytesSent: 1024, totalBytesExpectedToSend: 1024)
    let stub = NetResponse(statusCode: 200, headers: [:], data: Data(), url: nil)
    reporter.finish(with: stub)

    var fractions: [Double] = []
    var sawCompletion = false
    for try await event in reporter.stream {
        switch event {
        case .progress(_, _, let f):
            fractions.append(f)
        case .completed:
            sawCompletion = true
        }
    }
    #expect(fractions.count == 2)
    #expect(fractions.last == 1.0)
    #expect(sawCompletion)
}
