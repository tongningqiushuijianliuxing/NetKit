import Testing
import Foundation
@testable import NetKit

@Test func standardEnvelopeUnwrapsSuccessPayload() async throws {
    struct User: Codable, Equatable { let id: Int; let name: String }

    let mock = MockTransport()
    await mock.stub(path: "/me", method: .get) { _ in
        let json = """
        {"code":0,"msg":"ok","data":{"id":1,"name":"alice"}}
        """
        return MockTransport.MockResponse(statusCode: 200, data: Data(json.utf8))
    }

    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        logger: SilentLogger()
    ))

    let user = try await client.send(Request.envelope.get("/me", as: User.self, auth: .none))
    #expect(user == User(id: 1, name: "alice"))
}

@Test func standardEnvelopeNonZeroCodeThrowsBusinessError() async throws {
    struct User: Codable { let id: Int }

    let mock = MockTransport()
    await mock.stub(path: "/me", method: .get) { _ in
        let json = """
        {"code":40001,"msg":"unauthorized","data":null}
        """
        return MockTransport.MockResponse(statusCode: 200, data: Data(json.utf8))
    }

    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        logger: SilentLogger()
    ))

    do {
        _ = try await client.send(Request.envelope.get("/me", as: User.self, auth: .none))
        Issue.record("expected business error")
    } catch let NetError.business(err) {
        #expect(err.code == 40001)
        #expect(err.message == "unauthorized")
    }
}

@Test func customEnvelopeProtocolWorks() async throws {
    // Backends sometimes use a different shape — verify the protocol can adapt.
    struct AltEnvelope<P: Decodable & Sendable>: APIEnvelope {
        let ok: Bool
        let result: P?
        let errorMessage: String?

        var isSuccess: Bool { ok }
        var payload: P? { result }
        var businessError: BusinessError? {
            ok ? nil : BusinessError(code: -1, message: errorMessage ?? "")
        }
    }

    struct CustomEndpoint: Endpoint {
        typealias Response = String
        let method: HTTPMethod = .get
        let path: String = "/alt"
        var authRequirement: AuthRequirement = .none
        func decode(_ response: NetResponse, decoder: JSONDecoder) throws -> String {
            try Self.decodeEnvelope(AltEnvelope<String>.self, from: response, decoder: decoder)
        }
    }

    let mock = MockTransport()
    await mock.stub(path: "/alt", method: .get) { _ in
        let json = #"{"ok":true,"result":"hello","errorMessage":null}"#
        return MockTransport.MockResponse(statusCode: 200, data: Data(json.utf8))
    }
    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        logger: SilentLogger()
    ))

    let result = try await client.send(CustomEndpoint())
    #expect(result == "hello")
}
