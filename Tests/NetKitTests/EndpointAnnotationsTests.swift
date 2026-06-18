import Testing
import Foundation
@testable import NetKit

// Integration tests for the @Path / @Query / @Body annotations. The macro is verified
// implicitly — if the synthesis is wrong the file wouldn't compile.

// MARK: - Fixtures

struct SearchPayload: Codable, Sendable, Equatable {
    let title: String
    let count: Int
}

@Endpoint(.get, "/search", auth: .none)
struct SearchEndpoint: Sendable {
    @Query var q: String
    @Query var page: Int?
    @Query("per_page") var perPage: Int
    @Query var tags: [String]
    typealias Response = EchoResponse
}

@Endpoint(.get, "/users/{id}/posts", auth: .none)
struct UserPostsEndpoint: Sendable {
    @Path var id: Int
    @Query var limit: Int?
    typealias Response = EchoResponse
}

@Endpoint(.post, "/items", auth: .none)
struct CreateItemEndpoint: Sendable {
    @Body var payload: SearchPayload
    typealias Response = EchoResponse
}

@Endpoint(.put, "/items/{id}", auth: .none)
struct UpdateItemEndpoint: Sendable {
    @Path var id: String
    @Query var notify: Bool?
    @Body var payload: SearchPayload
    typealias Response = EchoResponse
}

@Endpoint(.get, "/profile", auth: .none)
struct ProfileWithHeadersEndpoint: Sendable {
    @Header("X-Account-ID") var accountID: String
    @Header var traceID: String?
    typealias Response = EchoResponse
}

// A "public" endpoint declared with the convenience auth: argument — no manual
// `var authRequirement` boilerplate left at all.
@Endpoint(.get, "/ping", auth: .none)
struct PingEndpoint: Sendable {
    typealias Response = EchoResponse
}

// MARK: - Recorders

actor RequestCapture {
    private(set) var url: URL?
    private(set) var body: Data?
    private(set) var headers: [String: String]?
    func record(_ req: URLRequest) {
        url = req.url
        body = req.httpBody
        headers = req.allHTTPHeaderFields
    }
}

private func makeClient(mock: MockTransport) -> NetClient {
    NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        logger: SilentLogger()
    ))
}

private func parseQuery(_ url: URL?) -> [(String, String?)] {
    guard let url, let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [] }
    return (comps.queryItems ?? []).map { ($0.name, $0.value) }
}

// MARK: - Query

@Test func querySynthesisIncludesRequiredAndCustomKey() async throws {
    let mock = MockTransport()
    let capture = RequestCapture()
    await mock.register(match: { $0.url?.path == "/search" }) { req in
        await capture.record(req)
        return MockTransport.MockResponse(
            statusCode: 200,
            data: try! JSONEncoder().encode(EchoResponse(ok: true, user: nil))
        )
    }
    let client = makeClient(mock: mock)
    _ = try await client.send(SearchEndpoint(q: "swift", page: nil, perPage: 25, tags: []))

    let q = parseQuery(await capture.url)
    #expect(q.contains(where: { $0.0 == "q" && $0.1 == "swift" }))
    #expect(q.contains(where: { $0.0 == "per_page" && $0.1 == "25" }))
    #expect(!q.contains(where: { $0.0 == "page" })) // optional nil → omitted
    #expect(!q.contains(where: { $0.0 == "tags" })) // empty array → no items
}

@Test func queryOptionalIncludedWhenPresent() async throws {
    let mock = MockTransport()
    let capture = RequestCapture()
    await mock.register(match: { $0.url?.path == "/search" }) { req in
        await capture.record(req)
        return MockTransport.MockResponse(
            statusCode: 200,
            data: try! JSONEncoder().encode(EchoResponse(ok: true, user: nil))
        )
    }
    let client = makeClient(mock: mock)
    _ = try await client.send(SearchEndpoint(q: "swift", page: 3, perPage: 25, tags: []))

    let q = parseQuery(await capture.url)
    #expect(q.contains(where: { $0.0 == "page" && $0.1 == "3" }))
}

@Test func queryArrayExpandsIntoMultipleItems() async throws {
    let mock = MockTransport()
    let capture = RequestCapture()
    await mock.register(match: { $0.url?.path == "/search" }) { req in
        await capture.record(req)
        return MockTransport.MockResponse(
            statusCode: 200,
            data: try! JSONEncoder().encode(EchoResponse(ok: true, user: nil))
        )
    }
    let client = makeClient(mock: mock)
    _ = try await client.send(SearchEndpoint(q: "x", page: nil, perPage: 10, tags: ["a", "b", "c"]))

    let q = parseQuery(await capture.url)
    let tagValues = q.filter { $0.0 == "tags" }.compactMap { $0.1 }.sorted()
    #expect(tagValues == ["a", "b", "c"])
}

// MARK: - Path with @Path marker still works

@Test func pathMarkerStillInterpolates() async throws {
    let mock = MockTransport()
    let capture = RequestCapture()
    await mock.register(match: { $0.url?.path.hasPrefix("/users/") == true }) { req in
        await capture.record(req)
        return MockTransport.MockResponse(
            statusCode: 200,
            data: try! JSONEncoder().encode(EchoResponse(ok: true, user: nil))
        )
    }
    let client = makeClient(mock: mock)
    _ = try await client.send(UserPostsEndpoint(id: 7, limit: 50))

    #expect(await capture.url?.path == "/users/7/posts")
    let q = parseQuery(await capture.url)
    #expect(q.contains(where: { $0.0 == "limit" && $0.1 == "50" }))
}

// MARK: - Body

@Test func bodySynthesisJSONEncodesPayload() async throws {
    let mock = MockTransport()
    let capture = RequestCapture()
    await mock.register(match: { $0.url?.path == "/items" }) { req in
        await capture.record(req)
        return MockTransport.MockResponse(
            statusCode: 200,
            data: try! JSONEncoder().encode(EchoResponse(ok: true, user: nil))
        )
    }
    let client = makeClient(mock: mock)
    let payload = SearchPayload(title: "hello", count: 4)
    _ = try await client.send(CreateItemEndpoint(payload: payload))

    let bodyData = try #require(await capture.body)
    let decoded = try JSONDecoder().decode(SearchPayload.self, from: bodyData)
    #expect(decoded == payload)
}

// MARK: - Headers

@Test func headerAnnotationCollectsRequiredAndOptional() async throws {
    let mock = MockTransport()
    let capture = RequestCapture()
    await mock.register(match: { $0.url?.path == "/profile" }) { req in
        await capture.record(req)
        return MockTransport.MockResponse(
            statusCode: 200,
            data: try! JSONEncoder().encode(EchoResponse(ok: true, user: nil))
        )
    }
    let client = makeClient(mock: mock)
    _ = try await client.send(ProfileWithHeadersEndpoint(accountID: "acc-1", traceID: "trace-42"))

    let headers = await capture.headers ?? [:]
    #expect(headers["X-Account-ID"] == "acc-1")
    #expect(headers["traceID"] == "trace-42")
}

@Test func headerOptionalOmittedWhenNil() async throws {
    let mock = MockTransport()
    let capture = RequestCapture()
    await mock.register(match: { $0.url?.path == "/profile" }) { req in
        await capture.record(req)
        return MockTransport.MockResponse(
            statusCode: 200,
            data: try! JSONEncoder().encode(EchoResponse(ok: true, user: nil))
        )
    }
    let client = makeClient(mock: mock)
    _ = try await client.send(ProfileWithHeadersEndpoint(accountID: "acc-1", traceID: nil))

    let headers = await capture.headers ?? [:]
    #expect(headers["X-Account-ID"] == "acc-1")
    #expect(headers["traceID"] == nil)
}

// MARK: - @Endpoint(auth:) synthesizes authRequirement

@Test func endpointAuthArgumentReachesProtocolGetter() {
    // Compile-time fact: macro generated `authRequirement` — observe it at runtime.
    let ping = PingEndpoint()
    #expect(ping.authRequirement == .none)

    let search = SearchEndpoint(q: "x", page: nil, perPage: 1, tags: [])
    #expect(search.authRequirement == .none)
}

@Test func combinedPathQueryAndBody() async throws {
    let mock = MockTransport()
    let capture = RequestCapture()
    await mock.register(match: { $0.url?.path.hasPrefix("/items/") == true }) { req in
        await capture.record(req)
        return MockTransport.MockResponse(
            statusCode: 200,
            data: try! JSONEncoder().encode(EchoResponse(ok: true, user: nil))
        )
    }
    let client = makeClient(mock: mock)
    let payload = SearchPayload(title: "t", count: 1)
    _ = try await client.send(UpdateItemEndpoint(id: "abc", notify: true, payload: payload))

    #expect(await capture.url?.path == "/items/abc")
    let q = parseQuery(await capture.url)
    #expect(q.contains(where: { $0.0 == "notify" && $0.1 == "true" }))
    let bodyData = try #require(await capture.body)
    let decoded = try JSONDecoder().decode(SearchPayload.self, from: bodyData)
    #expect(decoded == payload)
}
