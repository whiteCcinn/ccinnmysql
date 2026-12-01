import CcinnMysqlKit
import Foundation
import Testing
@testable import CcinnMysql

/// Answers every request with one status; counts them.
private final class StatusUpdateClient: UpdateHTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private let status: Int
    private let body: Data
    private var count = 0

    init(status: Int, body: String = "{}") {
        self.status = status
        self.body = Data(body.utf8)
    }

    var requests: Int { lock.withLock { count } }

    func get(_ request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { count += 1 }
        let response = HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"), statusCode: status, httpVersion: nil, headerFields: nil)
        return (body, response ?? HTTPURLResponse())
    }

    func download(_ url: URL, expectedBytes: Int64, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        throw URLError(.fileDoesNotExist)
    }
}

@Suite("Update controller")
@MainActor
struct UpdateControllerTests {
    private let suite = "ccinnmysql-update-tests-\(UUID().uuidString)"

    /// Runs `body` with settings of its own, removed afterwards.
    private func withDefaults(_ body: @MainActor (UserDefaults) async throws -> Void) async throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(defaults)
    }

    private func settle(_ controller: UpdateController) async {
        for _ in 0..<2_000 {
            guard case .checking = controller.phase else { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("the check never ended")
    }

    /// A refusal tells nothing about the latest version: the check is still due, an hour later.
    @Test(arguments: [403, 429, 500])
    func aRefusedCheckIsRetriedAfterAnHour(status: Int) async throws {
        try await withDefaults { defaults in
            let client = StatusUpdateClient(status: status)
            let controller = UpdateController(defaults: defaults, client: client)
            controller.checkIfDue()
            await settle(controller)
            #expect(controller.lastCheck == nil)
            #expect(defaults.object(forKey: "updates.lastCheck") == nil)
            let asked = client.requests
            #expect(asked > 0)

            controller.checkIfDue(now: Date().addingTimeInterval(1_800))
            await settle(controller)
            #expect(client.requests == asked, "not every half hour")

            controller.checkIfDue(now: Date().addingTimeInterval(3_700))
            await settle(controller)
            #expect(client.requests > asked)
        }
    }

    @Test func anAnsweredCheckIsDoneForTheDay() async throws {
        try await withDefaults { defaults in
            let client = StatusUpdateClient(status: 200, body: #"{"tag_name": "v0.0.1", "assets": []}"#)
            let controller = UpdateController(defaults: defaults, client: client)
            controller.checkIfDue()
            await settle(controller)
            #expect(controller.lastCheck != nil)
            let asked = client.requests
            controller.checkIfDue(now: Date().addingTimeInterval(80_000))
            await settle(controller)
            #expect(client.requests == asked)
            controller.checkIfDue(now: Date().addingTimeInterval(90_000))
            await settle(controller)
            #expect(client.requests > asked)
        }
    }

    @Test func aRefusedManualCheckIsExplained() async throws {
        try await withDefaults { defaults in
            let controller = UpdateController(defaults: defaults, client: StatusUpdateClient(status: 403))
            controller.checkForUpdates(automatic: false)
            await settle(controller)
            guard case .failed = controller.phase else { Issue.record("expected a failure, got \(controller.phase)"); return }
            #expect(controller.lastCheck == nil)
        }
    }
}
