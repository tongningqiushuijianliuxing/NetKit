# NetKit

企业级 Swift 网络层，基于 URLSession + Swift 6 严格并发。零第三方运行时依赖（宏编译期依赖 [swift-syntax](https://github.com/swiftlang/swift-syntax)）。

**版本** `1.0.1` · **平台** iOS 15+ / macOS 12+ / tvOS 15+ / watchOS 8+ · **Swift** 6.0+ · **Xcode** 16.0+

## 安装

### 方式一：Xcode（推荐）

1. 菜单 **File → Add Package Dependencies…**
2. 搜索框粘贴仓库地址：

   ```
   https://github.com/tongningqiushuijianliuxing/NetKit.git
   ```

3. **Dependency Rule** 选 `Up to Next Major Version`，填 `1.0.1`
4. 勾选你的 App Target，点 **Add Package**

### 方式二：Package.swift

```swift
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "YourApp",
    platforms: [.iOS(.v15), .macOS(.v12)],
    dependencies: [
        .package(url: "https://github.com/tongningqiushuijianliuxing/NetKit.git", from: "1.0.1"),
    ],
    targets: [
        .target(
            name: "YourApp",
            dependencies: [
                .product(name: "NetKit", package: "NetKit"),
            ]
        ),
    ]
)
```

### 方式三：命令行验证

```bash
git clone https://github.com/tongningqiushuijianliuxing/NetKit.git
cd NetKit
swift test
```

> **环境要求**：`@Endpoint` 等宏需要 **Xcode 16+ / Swift 6**。SPM 会自动编译 `NetKitMacros` 编译器插件，无需额外配置。

## 特性

| 能力 | 说明 |
|---|---|
| **拦截器流水线** | `adapt` 正序 / `retry` 逆序，Auth、Retry、Logging、Trace、Sign、Idempotency 可组合 |
| **401 单飞刷新** | `TokenRefreshCoordinator` actor，并发 401 只触发一次 refresh，原请求自动重试 |
| **声明式 API** | `@Endpoint` / `@Path` / `@Query` / `@Body` / `@Header` 宏，砍掉样板代码 |
| **请求治理** | 全局/按 host 并发限制、优先级队列、请求去重（SHA256 canonical key） |
| **韧性** | Per-request 重试策略、按 host 熔断器、离线队列 + 联网重放 |
| **缓存** | 内存 LRU + 磁盘双层，`stale-while-revalidate` |
| **上传** | Multipart 流式写临时文件、进度回调、Background URLSession |
| **安全** | SSL SPKI Pinning、HMAC 请求签名 |
| **可观测** | `OSNetworkLogger` + `OSNetworkMetrics`，敏感头自动脱敏 |
| **测试** | `MockTransport` / `ChaosTransport`，完整单元测试套件 |

## 快速开始

### 1. 声明 API

```swift
import NetKit

@Endpoint(.get, "/users/{id}", auth: .required)
struct GetUser: Sendable {
    @Path var id: Int
    @Query var include: String?
    typealias Response = User
}

@Endpoint(.post, "/orders", auth: .required)
struct CreateOrder: Sendable {
    @Body var payload: CreateOrderRequest
    @Header("X-Client-Version") var clientVersion: String
    var offlinePolicy: OfflinePolicy = .enqueue(maxAge: 86_400)
    typealias Response = Order
}
```

### 2. 组装 Client

```swift
let store = KeychainTokenStore()
let refresher = MyTokenRefresher()
let gate = SessionGate()
let coordinator = TokenRefreshCoordinator(
    store: store,
    refresher: refresher,
    sessionGate: gate
)

let offlineStorage = try FileOfflineQueueStorage()
let offlineQueue = OfflineQueue(storage: offlineStorage)

let client = NetClient.build(
    baseURL: URL(string: "https://api.example.com")!,
    transport: URLSessionTransport(),
    cache: CacheLayer(storage: try FileCacheStorage()),
    offlineQueue: offlineQueue,
    circuitBreaker: CircuitBreaker(),
    logger: SilentLogger() // 生产换 OSNetworkLogger()
) {
    TraceIDInterceptor()
    IdempotencyKeyInterceptor()
    AuthInterceptor(store: store, coordinator: coordinator)
    RetryInterceptor()
    LoggingInterceptor(logger: OSNetworkLogger(), metrics: OSNetworkMetrics())
}

// 联网恢复时自动重放离线队列
let monitor = NetworkMonitor(startOnInit: true)
_ = client.bindNetworkMonitor(monitor)
```

### 3. 发请求

```swift
// await 风格
let user = try await client.send(GetUser(id: 42, include: "profile"))

// 可取消
let task = await client.enqueue(GetUser(id: 42, include: nil))
let user = try await task.value
task.cancel()

// 匿名快捷调用（无需定义 struct）
let items = try await client.send(
    Request.get("/items", as: [Item].self)
)
```

## 架构概览

```
Endpoint / @Endpoint macro
        ↓
    NetClient (actor)
        ↓
  Interceptor.adapt()  →  TraceID → Idempotency → Auth → …
        ↓
  RequestScheduler (并发控制)
        ↓
  CircuitBreaker (按 host)
        ↓
  URLSessionTransport
        ↓
  Interceptor.retry()  ←  Logging → Retry → Auth (401 刷新)
```

## 核心模块

### 认证 & 401

- `AuthInterceptor.adapt`：预防性刷新（token 即将过期）
- `AuthInterceptor.retry`：401 后单飞 refresh，刷新成功自动重试原请求
- `SessionGate`：会话失效只通知一次，避免弹多个登录页

### 离线队列

对 `offlinePolicy: .enqueue(maxAge:)` 的写请求，网络不可达时持久化到磁盘（需 `Idempotency-Key`，`IdempotencyKeyInterceptor` 自动注入）。

```swift
// 联网恢复后重放（也可交给 bindNetworkMonitor 自动处理）
await client.replayOfflineQueue()
```

### 缓存

```swift
struct ListUsers: Endpoint {
    // ...
    var cachePolicy: CachePolicy = .staleWhileRevalidate(ttl: 300)
}
```

磁盘缓存默认上限：50 MB / 500 条。离线队列默认：10 MB / 200 条。均可通过 `FileCacheConfiguration` / `FileOfflineQueueConfiguration` 调整。

### 上传

```swift
let stream = await client.upload(
    UploadAvatar(),
    payload: MultipartPayload(parts: [
        .data(name: "avatar", filename: "photo.jpg", mimeType: "image/jpeg", data: imageData)
    ])
)
for try await event in stream {
    switch event {
    case .progress(_, _, _, let fraction): print(fraction)
    case .completed(let response): print(response.statusCode)
    }
}
```

后台传输使用 `BackgroundTransferManager`（进程级单例，用完调用 `invalidate()` 释放）。

### 测试

```swift
let mock = MockTransport()
await mock.stub(path: "/users/1", response: .json(["id": 1, "name": "alice"]))

let client = NetClient.build(
    baseURL: URL(string: "https://api.example.com")!,
    transport: mock,
    logger: SilentLogger()
) {
    // 测试时可省略 Auth 等
}

let user = try await client.send(GetUser(id: 1))
```

`ChaosTransport` 可注入延迟、丢包、5xx、429 等故障。

## 生命周期

```swift
// 切账号 / 进后台前：拒绝新请求，取消 enqueue 的任务
await client.shutdown()

// BackgroundTransferManager 释放 URLSession 循环引用
backgroundManager.invalidate()
```

## 错误模型

```swift
public enum NetError {
    case transport(TransportError)   // 网络层，含 domain/code
    case http(HTTPError)             // 4xx/5xx
    case decoding(message:data:)     // JSON 解码
    case business(BusinessError)     // {code,msg,data} 业务码
    case cancelled(NetCancellation)
    case invalidRequest(reason:)
    case sessionInvalidated
}
```

## 运行测试

```bash
swift test
```

当前 **62** 项测试，覆盖 Auth 单飞、离线队列、宏展开、熔断、调度器、缓存 LRU 等。

## 许可证

MIT — 见 [LICENSE](LICENSE)

## 更新日志

见 [CHANGELOG.md](CHANGELOG.md)
