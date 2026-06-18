import Foundation

@resultBuilder
public enum InterceptorBuilder {
    public static func buildExpression(_ expression: any Interceptor) -> [any Interceptor] {
        [expression]
    }
    public static func buildExpression(_ expression: [any Interceptor]) -> [any Interceptor] {
        expression
    }
    public static func buildBlock(_ components: [any Interceptor]...) -> [any Interceptor] {
        components.flatMap { $0 }
    }
    public static func buildArray(_ components: [[any Interceptor]]) -> [any Interceptor] {
        components.flatMap { $0 }
    }
    public static func buildOptional(_ component: [any Interceptor]?) -> [any Interceptor] {
        component ?? []
    }
    public static func buildEither(first component: [any Interceptor]) -> [any Interceptor] {
        component
    }
    public static func buildEither(second component: [any Interceptor]) -> [any Interceptor] {
        component
    }
    public static func buildLimitedAvailability(_ component: [any Interceptor]) -> [any Interceptor] {
        component
    }
}

public extension NetClient {
    /// Declarative client construction:
    ///
    ///     let client = NetClient.build(
    ///         baseURL: URL(string: "https://api.example.com")!,
    ///         transport: URLSessionTransport()
    ///     ) {
    ///         TraceIDInterceptor()
    ///         IdempotencyKeyInterceptor()
    ///         AuthInterceptor(store: store, coordinator: coord)
    ///         RetryInterceptor()
    ///         LoggingInterceptor(logger: OSNetworkLogger(), metrics: OSNetworkMetrics())
    ///     }
    ///
    /// Conditional interceptors (Auth in prod, MockAuth in tests; Sign only on cellular) are
    /// expressible via `if` / `if-else` thanks to the result builder.
    static func build(
        baseURL: URL? = nil,
        transport: any NetworkTransport,
        scheduler: RequestScheduler = RequestScheduler(),
        cache: CacheLayer? = nil,
        offlineQueue: OfflineQueue? = nil,
        circuitBreaker: CircuitBreaker? = nil,
        logger: any NetworkLogger = OSNetworkLogger(),
        metrics: any NetworkMetrics = NoopNetworkMetrics(),
        maxAttempts: Int = 6,
        jsonDecoder: @Sendable @escaping () -> JSONDecoder = { JSONDecoder() },
        @InterceptorBuilder interceptors: () -> [any Interceptor]
    ) -> NetClient {
        NetClient(configuration: NetClientConfiguration(
            baseURL: baseURL,
            transport: transport,
            interceptors: interceptors(),
            scheduler: scheduler,
            cache: cache,
            offlineQueue: offlineQueue,
            circuitBreaker: circuitBreaker,
            jsonDecoder: jsonDecoder,
            logger: logger,
            metrics: metrics,
            maxAttempts: maxAttempts
        ))
    }
}
