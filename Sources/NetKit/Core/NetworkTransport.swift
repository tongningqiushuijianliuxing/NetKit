import Foundation

/// Pluggable transport. Default is URLSession; tests use MockTransport.
public protocol NetworkTransport: Sendable {
    func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}
