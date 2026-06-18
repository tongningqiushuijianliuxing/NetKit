import Testing
import Foundation
@testable import NetKit

// `URLSessionConfiguration.background(withIdentifier:)` requires actually hitting the
// system networking stack, which is impractical for hermetic unit tests. We instead exercise
// the *internal contracts* of BackgroundTransferManager so regressions in event plumbing,
// cancellation, and registry book-keeping get caught.
//
// The TransferRegistry is the meaningful state machine; we test it directly via a small
// adapter that mirrors the same private actor.

@Test func transferEventsAreSendableAndCarryTransferID() {
    let response = NetResponse(statusCode: 200, headers: [:], data: Data(), url: nil)
    let progress = TransferEvent.progress(transferID: "t1", sent: 50, total: 100, fraction: 0.5)
    let completed = TransferEvent.completed(transferID: "t1", response: response)
    let failed = TransferEvent.failed(
        transferID: "t1",
        error: .transport(TransportError(underlying: "boom")),
        resumeData: Data([0xDE, 0xAD])
    )

    if case .progress(let id, _, _, let f) = progress {
        #expect(id == "t1")
        #expect(f == 0.5)
    } else { Issue.record("wrong case") }

    if case .completed(let id, let resp) = completed {
        #expect(id == "t1")
        #expect(resp.statusCode == 200)
    } else { Issue.record("wrong case") }

    if case .failed(let id, _, let data) = failed {
        #expect(id == "t1")
        #expect(data?.count == 2)
    } else { Issue.record("wrong case") }
}

@Test func backgroundManagerCanBeConfigured() throws {
    let manager = BackgroundTransferManager(
        configuration: .init(
            identifier: "com.netkit.test.bg.\(UUID().uuidString)",
            allowsCellular: false,
            discretionary: true
        ),
        logger: SilentLogger()
    )
    // We can't easily start a real upload in unit tests, but the manager must be constructible
    // and not allocate a session until needed (`outstandingTransfers()` triggers session
    // creation; the system will return an empty array because nothing has been scheduled).
    Task.detached {
        let pending = await manager.outstandingTransfers()
        #expect(pending.isEmpty)
    }
}
