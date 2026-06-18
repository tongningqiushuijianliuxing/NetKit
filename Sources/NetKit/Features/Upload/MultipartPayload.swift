import Foundation

/// One part of a multipart/form-data body.
public struct MultipartPart: Sendable {
    public enum Source: Sendable {
        case data(Data)
        case fileURL(URL)
        case text(String)
    }

    public let name: String
    public let filename: String?
    public let mimeType: String?
    public let source: Source

    public init(name: String, filename: String? = nil, mimeType: String? = nil, source: Source) {
        self.name = name
        self.filename = filename
        self.mimeType = mimeType
        self.source = source
    }

    public static func text(name: String, value: String) -> MultipartPart {
        .init(name: name, source: .text(value))
    }

    public static func data(
        name: String,
        filename: String,
        mimeType: String,
        data: Data
    ) -> MultipartPart {
        .init(name: name, filename: filename, mimeType: mimeType, source: .data(data))
    }

    public static func file(
        name: String,
        filename: String? = nil,
        mimeType: String? = nil,
        url: URL
    ) -> MultipartPart {
        .init(
            name: name,
            filename: filename ?? url.lastPathComponent,
            mimeType: mimeType ?? "application/octet-stream",
            source: .fileURL(url)
        )
    }
}

public struct MultipartPayload: Sendable {
    public let boundary: String
    public let parts: [MultipartPart]

    public init(parts: [MultipartPart], boundary: String = "NetKitBoundary-\(UUID().uuidString)") {
        self.boundary = boundary
        self.parts = parts
    }

    /// Builds the in-memory body. For very large files prefer the streaming body file produced by
    /// `MultipartBodyBuilder` so we don't pull megabytes into RAM.
    public func assembleBody() throws -> Data {
        var data = Data()
        let prefix = "--\(boundary)\r\n"
        let suffix = "\r\n"
        for part in parts {
            data.append(Data(prefix.utf8))
            switch part.source {
            case .text(let value):
                data.append(Data("Content-Disposition: form-data; name=\"\(part.name)\"\r\n\r\n".utf8))
                data.append(Data(value.utf8))
            case .data(let bytes):
                let header = headerLines(for: part)
                data.append(Data(header.utf8))
                data.append(bytes)
            case .fileURL(let url):
                let bytes = try Data(contentsOf: url)
                let header = headerLines(for: part)
                data.append(Data(header.utf8))
                data.append(bytes)
            }
            data.append(Data(suffix.utf8))
        }
        data.append(Data("--\(boundary)--\r\n".utf8))
        return data
    }

    private func headerLines(for part: MultipartPart) -> String {
        var lines = "Content-Disposition: form-data; name=\"\(part.name)\""
        if let filename = part.filename {
            lines += "; filename=\"\(filename)\""
        }
        lines += "\r\n"
        if let mime = part.mimeType {
            lines += "Content-Type: \(mime)\r\n"
        }
        lines += "\r\n"
        return lines
    }
}
