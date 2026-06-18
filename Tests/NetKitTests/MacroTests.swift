import Testing
import Foundation
@testable import NetKit

// Integration tests: declare endpoints via @Endpoint, then exercise them through the client.
// (Macro expansion is verified implicitly — the code wouldn't compile otherwise.)

struct ProfileDTO: Codable, Equatable, Sendable {
    let id: Int
    let name: String
}

@Endpoint(.get, "/users/{id}")
struct GetUser: Sendable {
    let id: Int
    typealias Response = ProfileDTO
    var authRequirement: AuthRequirement { .none }
}

@Endpoint(.delete, "/orgs/{org}/members/{member}")
struct RemoveMember: Sendable {
    let org: String
    let member: String
    typealias Response = EchoResponse
    var authRequirement: AuthRequirement { .none }
}

@Endpoint(.post, "/v1/items")
struct CreateItem: Sendable {
    typealias Response = EchoResponse
    var body: RequestBody
    var authRequirement: AuthRequirement { .none }
}

@Test func macroGeneratedGETInterpolatesSinglePlaceholder() async throws {
    let mock = MockTransport()
    let recorder = PathRecorder()
    await mock.register(match: { $0.url?.path.hasPrefix("/users/") == true }) { req in
        await recorder.set(req.url?.path ?? "")
        let data = try! JSONEncoder().encode(ProfileDTO(id: 42, name: "alice"))
        return MockTransport.MockResponse(statusCode: 200, data: data)
    }

    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        logger: SilentLogger()
    ))

    let user = try await client.send(GetUser(id: 42))
    #expect(user == ProfileDTO(id: 42, name: "alice"))
    #expect(await recorder.value == "/users/42")
}

@Test func macroGeneratedDELETEInterpolatesMultiplePlaceholders() async throws {
    let mock = MockTransport()
    let recorder = PathRecorder()
    await mock.register(match: { _ in true }) { req in
        await recorder.set(req.url?.path ?? "")
        let data = try! JSONEncoder().encode(EchoResponse(ok: true, user: nil))
        return MockTransport.MockResponse(statusCode: 200, data: data)
    }

    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        logger: SilentLogger()
    ))

    _ = try await client.send(RemoveMember(org: "acme", member: "bob"))
    #expect(await recorder.value == "/orgs/acme/members/bob")
}

@Test func macroGeneratedPOSTSendsBody() async throws {
    let mock = MockTransport()
    let recorder = BodyRecorder()
    await mock.register(match: { $0.url?.path == "/v1/items" }) { req in
        await recorder.set(req.httpBody ?? Data())
        let data = try! JSONEncoder().encode(EchoResponse(ok: true, user: nil))
        return MockTransport.MockResponse(statusCode: 200, data: data)
    }

    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        logger: SilentLogger()
    ))

    _ = try await client.send(CreateItem(body: .json(Data("{\"x\":1}".utf8))))
    let body = await recorder.value
    #expect(body == Data("{\"x\":1}".utf8))
}

actor PathRecorder {
    private(set) var value: String = ""
    func set(_ v: String) { value = v }
}
actor BodyRecorder {
    private(set) var value: Data = Data()
    func set(_ v: Data) { value = v }
}
