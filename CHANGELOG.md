# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.0.1] - 2026-06-18

### Fixed

- Lower `swift-tools-version` from 6.3 to **6.0** so Xcode 16+ can resolve the package
- README: add Xcode / SPM / git clone install instructions with correct dependency snippet
- Remove `Package.resolved` from repo (library best practice — let consumers resolve)

## [1.0.0] - 2026-06-18

### Added

- **Core**: `NetClient` with interceptor pipeline, request scheduler, deduplication, circuit breaker
- **Auth**: `TokenRefreshCoordinator` single-flight 401 refresh, `SessionGate`, `KeychainTokenStore`
- **Macros**: `@Endpoint`, `@Path`, `@Query`, `@Body`, `@Header` with automatic `Endpoint` synthesis
- **Features**: Multipart streaming upload, `BackgroundTransferManager`, offline queue with replay
- **Cache**: Two-tier memory (LRU) + disk with `stale-while-revalidate`
- **Security**: SSL SPKI pinning (`SPKIPinningDelegate`), HMAC request signing (`SignInterceptor`)
- **Observability**: `OSNetworkLogger` (multi-field redaction), `OSNetworkMetrics`
- **Testing**: `MockTransport`, `ChaosTransport`, 62 unit/integration tests
- **Lifecycle**: `NetClient.shutdown()`, `bindNetworkMonitor()`, `BackgroundTransferManager.invalidate()`
- **Capacity limits**: `FileCacheConfiguration`, `FileOfflineQueueConfiguration`
- **Docs**: README, LICENSE (MIT)

### Fixed

- Offline queue now enqueues adapted requests (Idempotency-Key from interceptor is preserved)
- `RequestScheduler` cancels the correct waiter by ID, not by host
- Token persistence unified in `refreshIfNeeded` (preemptive refresh + 401 retry)
- Upload path integrated with circuit breaker
- `@Body` encoding failures surface as `NetError.invalidRequest` instead of `fatalError`
- Offline replay continues processing unrelated envelopes on transient failures (configurable)
- Transport errors preserve NSError domain/code in logs via `NetError.logDescription`

[1.0.1]: https://github.com/tongningqiushuijianliuxing/NetKit/releases/tag/1.0.1
[1.0.0]: https://github.com/tongningqiushuijianliuxing/NetKit/releases/tag/1.0.0
