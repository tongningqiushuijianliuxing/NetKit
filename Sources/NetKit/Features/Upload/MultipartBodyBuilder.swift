import Foundation

/// Streams a multipart body to a temporary file so that uploading large attachments
/// (videos, multi-MB images) doesn't allocate a giant in-memory `Data`.
///
/// Usage by transports that want streaming uploads:
///
///   let url = try MultipartBodyBuilder.writeToTemporaryFile(payload)
///   var req = try netRequest.toURLRequest()
///   req.httpBodyStream = InputStream(url: url)
///   // upload, then `try? FileManager.default.removeItem(at: url)`
public enum MultipartBodyBuilder {
    public static func writeToTemporaryFile(_ payload: MultipartPayload) throws -> URL {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("netkit-upload-\(UUID().uuidString)")
        fm.createFile(atPath: tmp.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: tmp) else {
            throw NetError.invalidRequest(reason: "Failed to open multipart temp file")
        }
        defer { try? handle.close() }

        let boundary = "--\(payload.boundary)\r\n"
        let closing = "--\(payload.boundary)--\r\n"
        let crlf = Data("\r\n".utf8)
        let bufferSize = 64 * 1024

        for part in payload.parts {
            try handle.write(contentsOf: Data(boundary.utf8))
            try handle.write(contentsOf: Data(header(for: part).utf8))
            switch part.source {
            case .text(let value):
                try handle.write(contentsOf: Data(value.utf8))
            case .data(let bytes):
                try handle.write(contentsOf: bytes)
            case .fileURL(let url):
                guard let stream = InputStream(url: url) else {
                    throw NetError.invalidRequest(reason: "Cannot open file \(url.path)")
                }
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: bufferSize)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: bufferSize)
                    if read < 0 {
                        throw NetError.transport(TransportError(underlying: "Read error: \(url.lastPathComponent)"))
                    }
                    if read == 0 { break }
                    try handle.write(contentsOf: Data(buffer.prefix(read)))
                }
            }
            try handle.write(contentsOf: crlf)
        }
        try handle.write(contentsOf: Data(closing.utf8))
        return tmp
    }

    private static func header(for part: MultipartPart) -> String {
        var lines = "Content-Disposition: form-data; name=\"\(part.name)\""
        if let filename = part.filename {
            lines += "; filename=\"\(filename)\""
        }
        lines += "\r\n"
        if let mime = part.mimeType, case .text = part.source { _ = mime; lines += "" }
        if let mime = part.mimeType, !isText(part.source) {
            lines += "Content-Type: \(mime)\r\n"
        }
        lines += "\r\n"
        return lines
    }

    private static func isText(_ source: MultipartPart.Source) -> Bool {
        if case .text = source { return true }
        return false
    }
}
