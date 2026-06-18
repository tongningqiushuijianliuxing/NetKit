// NetKit — enterprise-grade networking layer built on URLSession + Swift 6 concurrency.
//
// Public surface is organized into:
//   - Core            (NetClient, NetRequest, NetResponse, NetError, Endpoint, Transport)
//   - Interceptor     (Interceptor protocol + Auth/Retry/Logging/Trace)
//   - Auth            (TokenStore, TokenRefresher, TokenRefreshCoordinator, SessionGate)
//   - Features        (RequestDeduper, RetryPolicy, Upload/Multipart)
//   - Observability   (NetworkEvent, NetworkLogger, NetworkMetrics)
//   - Testing         (MockTransport)
//
// All public types are `Sendable`; mutable state is owned by `actor`s.

import Foundation

public enum NetKitVersion {
    public static let current = "1.0.0"
}
