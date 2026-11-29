import CcinnMysqlKit
import Foundation
@testable import MySQLKit
import Testing
@testable import CcinnMysql

/// A window's workspace on an in-memory server, which only the test holds: closing lets go of it as the window does.
@MainActor
private final class OpenWindow {
    let cluster: FakeCluster
    let directory: URL
    let profile = ConnectionProfile(name: "closing")
    private(set) var workspace: WorkspaceModel?
    private weak var leftOver: WorkspaceModel?

    /// `connectDelays`: seconds before the n-th connection is made. 0 is the pool's, 1 the tab's session, later ones KILLs.
    init(connectDelays: [Int: Double] = [:], reply: @escaping @Sendable (String) -> FakeMySQLServer.Reply = { _ in .packets(FakeCluster.rows("ok")) })
        async throws {
        cluster = FakeCluster(connectDelays: connectDelays) { sql in
            if sql.contains("@@SESSION.sql_mode"), !sql.contains("slow") {
                let answer = reply(sql)
                if case .delayed = answer { return answer }
                return .packets(FakeMySQLServer.resultSet([("m", .varString), ("c", .varString)], [["STRICT_TRANS_TABLES", "utf8mb4"]]))
            }
            return reply(sql)
        }
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ccinn-close-\(UUID().uuidString)", isDirectory: true)
        let configuration = ConnectionConfiguration(endpoint: Endpoint(host: "fake"), username: "root", connectTimeout: 10)
        let client = try await MySQLClient.connect(configuration, poolSize: 2, transportFactory: cluster.transportFactory)
        let workspace = WorkspaceModel(profile: profile, client: client, historyDirectory: directory.appendingPathComponent("History"),
                                       knowledge: KnowledgeStore(directory: directory.appendingPathComponent("Knowledge")))
        self.workspace = workspace
        leftOver = workspace
    }

    var isReleased: Bool { leftOver == nil }

    func close() {
        workspace?.shutdown()
        workspace = nil
    }

    /// Something else closes it.
    func letGo() { workspace = nil }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func sent(_ text: String) -> Int { cluster.statements.filter { $0.contains(text) }.count }

    /// Waits (bounded) until `condition` holds.
    @discardableResult
    func eventually(within seconds: Double = 30, _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    func settle() async {
        for _ in 0..<40 {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// What the history file says now, read as the next window would.
    func history() async -> [String] {
        await QueryHistoryStore(directory: directory.appendingPathComponent("History"), profileID: profile.id).all().map(\.sql)
    }
}

/// Closing a window while work of its tabs goes on: nothing reaches for a workspace that is gone, nothing keeps it for
/// good, and nothing new starts.
@Suite("Closing a window", .serialized)
@MainActor
struct WindowCloseTests {
    private static let hangs: @Sendable (String) -> FakeMySQLServer.Reply = { sql in
        sql.contains("SLEEP") ? .hang : .packets(FakeCluster.rows("ok"))
    }

    private func sqlTab(_ window: OpenWindow, _ text: String) throws -> SQLTabModel {
        try #require(window.workspace).openSQL(text: text)
    }

    /// A tab whose statement is running on the server.
    private func running(_ window: OpenWindow, _ text: String = "SELECT SLEEP(60)") async throws {
        let tab = try sqlTab(window, text)
        tab.runAll()
        #expect(await window.eventually { window.sent("SLEEP") == 1 })
    }

    // MARK: SQL tabs

    @Test func withNothingRunning() async throws {
        let window = try await OpenWindow()
        defer { window.remove() }
        _ = try sqlTab(window, "SELECT 1")
        await window.settle()
        window.close()
        #expect(await window.eventually { window.isReleased })
    }

    @Test func withAStatementRunning() async throws {
        let window = try await OpenWindow(reply: Self.hangs)
        defer { window.remove() }
        try await running(window)
        window.close()
        #expect(await window.eventually { window.isReleased })
        #expect(await window.eventually { await window.history().contains { $0.contains("SLEEP(60)") } }, "what ran is still recorded")
        #expect(await window.eventually { !window.cluster.kills.isEmpty }, "the server stops working on it")
    }

    @Test func withAStatementThatEndsOnTheServerMeanwhile() async throws {
        let window = try await OpenWindow(connectDelays: [2: 0.4, 3: 0.4], reply: { sql in
            sql.contains("SLEEP") ? .delayed(FakeCluster.rows("done"), seconds: 0.2) : .packets(FakeCluster.rows("ok"))
        })
        defer { window.remove() }
        try await running(window)
        window.close()
        #expect(await window.eventually { window.isReleased })
    }

    @Test func withAKillOnItsWay() async throws {
        let window = try await OpenWindow(connectDelays: [2: 0.5, 3: 0.5], reply: Self.hangs)
        defer { window.remove() }
        do {
            let tab = try sqlTab(window, "SELECT SLEEP(60)")
            tab.runAll()
            #expect(await window.eventually { window.sent("SLEEP") == 1 })
            tab.stop()
            try await Task.sleep(for: .milliseconds(50))
        }
        window.close()
        #expect(await window.eventually { window.isReleased })
    }

    // The second run waits for the first one's KILL, which cancelling does not interrupt.
    @Test func withARunWaitingForAnEarlierKill() async throws {
        let window = try await OpenWindow(connectDelays: [2: 0.6, 3: 0.6, 4: 0.6], reply: Self.hangs)
        defer { window.remove() }
        do {
            let tab = try sqlTab(window, "SELECT SLEEP(60)")
            tab.runAll()
            #expect(await window.eventually { window.sent("SLEEP") == 1 })
            tab.stop()
            try await Task.sleep(for: .milliseconds(50))
            window.cluster.servers.forEach { $0.interrupt() } // the server ends the statement by itself
            #expect(await window.eventually { !tab.isRunning })
            tab.runAll()
            #expect(tab.isRunning)
        }
        window.close()
        #expect(await window.eventually { window.isReleased })
        await window.settle()
        #expect(window.sent("SLEEP") == 1, "the second run is never sent")
    }

    @Test func whenRunWasPressedBeforeTheSessionsModeIsKnown() async throws {
        let window = try await OpenWindow(reply: { sql in
            sql.contains("@@SESSION.sql_mode")
                ? .delayed(FakeMySQLServer.resultSet([("m", .varString), ("c", .varString)], [["STRICT_TRANS_TABLES", "utf8mb4"]]), seconds: 0.3)
                : .packets(FakeCluster.rows("ok"))
        })
        defer { window.remove() }
        do {
            let tab = try sqlTab(window, "DELETE FROM orders")
            #expect(await window.eventually { window.sent("@@SESSION.sql_mode") == 1 })
            tab.runAll()
        }
        window.close()
        #expect(await window.eventually { window.isReleased })
        await window.settle()
        #expect(window.sent("DELETE") == 0, "a closed tab starts nothing")
    }

    // DDL that succeeds just as the window closes goes on to the sidebar and the completion schema.
    @Test func withDDLEndingInTheSameMoment() async throws {
        for _ in 0..<15 {
            let closing = Closing()
            let window = try await OpenWindow(reply: { sql in
                if sql.hasPrefix("CREATE TABLE") { closing.now() }
                return .packets([FakeMySQLServer.ok()])
            })
            defer { window.remove() }
            closing.window = window
            try sqlTab(window, "CREATE TABLE refunds (id INT)").runAll()
            #expect(await window.eventually { window.sent("CREATE TABLE") == 1 && window.workspace == nil })
            #expect(await window.eventually { window.isReleased })
        }
    }

    private final class Closing: @unchecked Sendable {
        weak var window: OpenWindow?
        func now() { Task { @MainActor in self.window?.close() } }
    }

    @Test func withAUseOrAResetRunning() async throws {
        for reset in [false, true] {
            let window = try await OpenWindow(reply: { sql in
                sql.hasPrefix("USE") || sql.contains("SLEEP") ? .delayed([FakeMySQLServer.error(code: 1049, message: "Unknown database")], seconds: 0.3)
                    : .packets(FakeCluster.rows("ok"))
            })
            defer { window.remove() }
            do {
                let tab = try sqlTab(window, "SELECT 1")
                await window.settle()
                if reset { tab.resetSession() } else { tab.use(database: "shop") }
                if !reset { #expect(await window.eventually { window.sent("USE") == 1 }) }
            }
            window.close()
            #expect(await window.eventually { window.isReleased }, "reset \(reset)")
        }
    }

    // MARK: Exports

    private func sample(_ window: OpenWindow, rows: Int) async throws -> ResultSet {
        let one = try await #require(window.workspace).client.execute("SELECT 1")
        let columns = Array(repeating: try #require(one.columns.first), count: 12)
        let row = (0..<12).map { "value \($0)" as String? }
        return ResultSet(columns: columns, rows: Array(repeating: row, count: rows), isTruncated: false, warnings: 0, status: one.status)
    }

    @Test func withAnExportRunning() async throws {
        let window = try await OpenWindow()
        defer { window.remove() }
        let result = try await sample(window, rows: 20_000)
        try FileManager.default.createDirectory(at: window.directory, withIntermediateDirectories: true)
        let url = window.directory.appendingPathComponent("result.xlsx")
        let ended = Ended()
        do {
            let tab = try sqlTab(window, "SELECT 1")
            Task { @MainActor in
                await tab.write(result, sql: "SELECT 1", as: .excel, to: url)
                ended.value = true
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        window.close()
        #expect(!ended.value, "closing does not wait for it, and it outlives the window")
        #expect(await window.eventually(within: 60) { ended.value })
        #expect(FileManager.default.fileExists(atPath: url.path), "it finishes its file")
        #expect(await window.eventually { window.isReleased })
    }

    private final class Ended { var value = false }

    // MARK: Other tabs

    @Test func withTheServerTabRefreshing() async throws {
        for section in [ServerModel.Section.overview, .processlist, .status] {
            let window = try await OpenWindow(reply: { sql in
                sql.uppercased().contains("STATUS") || sql.uppercased().contains("PROCESSLIST") ? .hang : .packets(FakeCluster.rows("ok"))
            })
            defer { window.remove() }
            try #require(window.workspace).openServer(section: section)
            await window.settle()
            window.close()
            #expect(await window.eventually { window.isReleased }, "\(section)")
        }
    }

    @Test func withAServerActionRunning() async throws {
        let window = try await OpenWindow()
        defer { window.remove() }
        do {
            let workspace = try #require(window.workspace)
            workspace.openServer(section: .variables)
            guard case let .server(model)? = workspace.selectedTab?.kind else {
                Issue.record("no server tab")
                return
            }
            await window.settle()
            model.pendingAction = ServerModel.PendingAction(title: "", message: "", confirmLabel: "") { try await Task.sleep(for: .milliseconds(100)) }
            model.runPendingAction()
        }
        let statements = window.cluster.statements.count
        window.close()
        #expect(await window.eventually { window.isReleased })
        await window.settle()
        #expect(window.cluster.statements.count == statements, "a closed tab does not refresh")
    }

    @Test func withAnObjectTabLoading() async throws {
        for section in [ObjectDetailModel.Section.data, .columns, .ddl] {
            let window = try await OpenWindow(reply: { sql in
                // The keys are answered late, so the page's own query would follow after the close.
                if sql.contains("STATISTICS") { return .delayed(FakeCluster.rows("x"), seconds: 0.2) }
                return sql.contains("COLUMNS") || sql.contains("SHOW CREATE") || sql.contains("FROM `shop`") ? .hang : .packets(FakeCluster.rows("ok"))
            })
            defer { window.remove() }
            try #require(window.workspace).openObject(DatabaseObject(schema: "shop", name: "orders", kind: .table), section: section)
            await window.settle()
            window.close()
            #expect(await window.eventually { window.isReleased }, "\(section)")
        }
    }

    // MARK: The window

    @Test func onlyItsTabIsClosed() async throws {
        let window = try await OpenWindow(reply: Self.hangs)
        defer { window.remove() }
        let workspace = try #require(window.workspace)
        weak var closed: SQLTabModel?
        do {
            let tab = workspace.openSQL(text: "SELECT SLEEP(60)")
            closed = tab
            tab.runAll()
            #expect(await window.eventually { window.sent("SLEEP") == 1 })
            workspace.closeSelectedTab()
        }
        #expect(await window.eventually { closed == nil })
        #expect(workspace.tabs.isEmpty)
        window.close()
    }

    // The connection stays open, so whatever a closed tab still sent would arrive.
    @Test func aClosedTabSendsNothing() async throws {
        let window = try await OpenWindow()
        defer { window.remove() }
        let workspace = try #require(window.workspace)
        let tab = workspace.openSQL(text: "SELECT 'sent'")
        #expect(await window.eventually { tab.lexingMode != nil })
        workspace.closeSelectedTab()
        tab.runAll()
        tab.use(database: "shop")
        workspace.openServer(section: .variables)
        guard case let .server(server)? = workspace.selectedTab?.kind else {
            Issue.record("no server tab")
            return
        }
        await window.settle()
        server.pendingAction = ServerModel.PendingAction(title: "", message: "", confirmLabel: "") {}
        server.runPendingAction()
        workspace.closeSelectedTab()
        let statements = window.cluster.statements
        // Longer than the Server tab waits before it refreshes after an action.
        for _ in 0..<4 { await window.settle() }
        #expect(window.cluster.statements == statements)
        #expect(window.sent("'sent'") == 0 && window.sent("USE `shop`") == 0)
        window.close()
    }

    // A CALL may change the sql_mode, so it is read again after one; a closed tab would connect again for it.
    @Test func aClosedTabDoesNotReconnectToReadItsMode() async throws {
        let window = try await OpenWindow(reply: Self.hangs)
        defer { window.remove() }
        let workspace = try #require(window.workspace)
        let tab = workspace.openSQL(text: "CALL SLEEP_LONG()")
        tab.runAll()
        #expect(await window.eventually { window.sent("SLEEP") == 1 })
        let reads = window.sent("@@SESSION.sql_mode")
        workspace.closeSelectedTab()
        #expect(await window.eventually { !tab.isRunning })
        await window.settle()
        #expect(window.sent("@@SESSION.sql_mode") == reads)
        window.close()
    }

    @Test func aClosedWindowOpensNoTabs() async throws {
        let window = try await OpenWindow()
        defer { window.remove() }
        do {
            let workspace = try #require(window.workspace)
            window.close()
            workspace.openSQL(text: "SELECT 1", run: true)
            workspace.openServer()
            workspace.openObject(DatabaseObject(schema: "shop", name: "orders", kind: .table))
            workspace.showToast("late")
            await window.settle()
            #expect(workspace.tabs.isEmpty)
            #expect(workspace.toast == nil)
        }
        #expect(await window.eventually { window.isReleased })
        #expect(window.sent("SELECT 1") == 0)
    }

    @Test func connectingAgainClosesWhatWasOpen() async throws {
        let window = try await OpenWindow(reply: Self.hangs)
        defer { window.remove() }
        try await running(window)
        let session = WindowSession(opener: { _, _, _, _, _ in throw MySQLError(.network, "no server") })
        session.phase = .connected(try #require(window.workspace))
        let store = ProfileStore(repository: ProfileRepository(directory: window.directory, secrets: InMemorySecretStore()))
        session.connect(profile: ConnectionProfile(name: "next"), store: store, password: "x")
        window.letGo()
        #expect(await window.eventually { window.isReleased })
    }
}
