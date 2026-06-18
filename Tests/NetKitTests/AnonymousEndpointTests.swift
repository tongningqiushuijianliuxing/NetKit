import Testing
import Foundation
@testable import NetKit

@Test func anonymousGETDecodesResponse() async throws {
    struct User: Codable, Equatable { let id: Int; let name: String }

    let mock = MockTransport()
    await mock.stub(path: "/users/42", method: .get) { _ in
        let data = try! JSONEncoder().encode(User(id: 42, name: "alice"))
        return MockTransport.MockResponse(statusCode: 200, data: data)
    }

    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        logger: SilentLogger()
    ))

    let user = try await client.send(Request.get("/users/42", as: User.self, auth: .none))
    #expect(user == User(id: 42, name: "alice"))
}

@Test func anonymousPOSTEncodesJSONBody() async throws {
    struct OrderRequest: Encodable { let sku: String; let qty: Int }
    struct OrderResponse: Codable, Equatable { let id: String }

    let mock = MockTransport()
    let received = ReceivedBody()
    await mock.register(match: { $0.url?.path == "/orders" }) { req in
        await received.set(req.httpBody ?? Data())
        let data = try! JSONEncoder().encode(OrderResponse(id: "ord-1"))
        return MockTransport.MockResponse(statusCode: 200, data: data)
    }

    let client = NetClient(configuration: NetClientConfiguration(
        baseURL: URL(string: "https://api.example.com")!,
        transport: mock,
        logger: SilentLogger()
    ))

    let resp = try await client.send(
        try Request.post(
            "/orders",
            json: OrderRequest(sku: "abc", qty: 2),
            as: OrderResponse.self,
            auth: .none
        )
    )
    #expect(resp.id == "ord-1")

    let body = await received.value
    #expect(body.range(of: Data("\"sku\":\"abc\"".utf8)) != nil)
    #expect(body.range(of: Data("\"qty\":2".utf8)) != nil)
}

actor ReceivedBody {
    private(set) var value: Data = Data()
    func set(_ d: Data) { value = d }
}
