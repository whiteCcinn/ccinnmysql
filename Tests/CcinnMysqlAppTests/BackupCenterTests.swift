import CryptoKit
@testable import CcinnMysqlKit
import Foundation
import Testing
@testable import CcinnMysql

/// The file choices a test makes in place of the open and save panels.
@MainActor
private final class PanelAnswers {
    var exportURL: URL?
    var importURL: URL?
    var exportPanelShown = 0
}

/// Secrets that can be read only once the test opens the gate: it holds an export, off the main actor, in the middle of
/// its work.
private final class GatedSecretStore: SecretStore {
    private let base: InMemorySecretStore
    private let gate = DispatchSemaphore(value: 0)
    private let arrivals: AsyncStream<Void>
    private let arrival: AsyncStream<Void>.Continuation

    init(_ base: InMemorySecretStore) {
        self.base = base
        (arrivals, arrival) = AsyncStream.makeStream()
    }

    /// Returns once an operation is held.
    func waitForArrival() async {
        for await _ in arrivals { return }
    }

    /// Lets every read through, this one and later ones.
    func open() { gate.signal() }

    func secret(for key: SecretKey) throws -> String? {
        arrival.yield()
        // Never for good: a test that failed before it opened the gate must still end.
        guard gate.wait(timeout: .now() + 300) == .success else { throw SecretStoreError(message: "the gate stayed closed") }
        gate.signal()
        return try base.secret(for: key)
    }

    func setSecret(_ value: String?, for key: SecretKey) throws { try base.setSecret(value, for: key) }
}

/// One Mac for the backup window: its own data directory, secrets, settings and file choices.
@MainActor
private final class TestMac {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ccinnmysql-backup-\(UUID().uuidString)", isDirectory: true)
    let secrets = InMemorySecretStore()
    let suite = "ccinnmysql-backup-test-\(UUID().uuidString)"
    let profiles: ProfileStore
    let answers = PanelAnswers()
    let center: BackupCenter

    /// `secretStore`: what the backup window reads secrets from, when that is not `secrets` itself.
    init(home: String, secretStore: ((InMemorySecretStore) -> any SecretStore)? = nil) {
        profiles = ProfileStore(repository: ProfileRepository(directory: directory, secrets: secrets))
        let stores = BackupCenter.Stores(profiles: profiles, secretStore: secretStore?(secrets) ?? secrets,
                                         knowledge: KnowledgeStore(directory: directory.appendingPathComponent("Knowledge", isDirectory: true)),
                                         historyDirectory: directory.appendingPathComponent("History", isDirectory: true),
                                         snapshotDirectory: directory.appendingPathComponent("Backups", isDirectory: true), defaultsSuite: suite, home: home)
        let answers = answers
        center = BackupCenter(stores: stores, panels: BackupCenter.Panels(
            chooseExportURL: { (_: String) -> URL? in
                answers.exportPanelShown += 1
                return answers.exportURL
            },
            chooseImportURL: { () -> URL? in answers.importURL },
            chooseDirectory: { (_: String) -> String? in nil }))
    }

    var exportURL: URL? {
        get { answers.exportURL }
        set { answers.exportURL = newValue }
    }

    var importURL: URL? {
        get { answers.importURL }
        set { answers.importURL = newValue }
    }

    var exportPanelShown: Int { answers.exportPanelShown }

    /// The suite the center reads and writes (`Stores.defaults`).
    var defaults: UserDefaults { center.stores.defaults }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }
}

private let passphrase = "correct horse battery staple"
private let key = DatabaseKey(cluster: ClusterKey(rawValue: "my://db.prod:3306"), catalog: "def", database: "crm")

/// A CcinnMysql 1.5 backup (format 1: one JSON document) of `profile` with its password sealed the 1.5 way, as the
/// 1.5 exporter wrote it, and a table note in its knowledge base.
private func legacyBackup(of profile: ConnectionProfile, password: String, passphrase: String, home: String) throws -> Data {
    let salt = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
    let associatedData = Data("ccinnmysql-backup|1|\(profile.id.uuidString)".utf8)
    let secrets = try JSONEncoder().encode([profile.id.uuidString: ["password": password]])
    let key = try BackupCrypto.DerivedKeys.master(passphrase: passphrase, salt: Array(salt), iterations: 10_000)
    guard let box = try AES.GCM.seal(secrets, using: key, authenticating: associatedData).combined else { throw CocoaError(.coderInvalidValue) }
    let note: [String: Any] = ["summary": "revenue in USD", "author": "user", "updatedAt": 800_000_000.0, "evidence": [[String: Any]]()]
    let base: [String: Any] = ["formatVersion": 1, "connectionID": profile.id.uuidString, "database": "crm", "projects": [[String: Any]](),
                               "computed": [[String: Any]](), "references": [String: Any](), "notes": ["tables": ["report": note]],
                               "updatedAt": 800_000_000.0]
    let connection = try JSONSerialization.jsonObject(with: JSONEncoder().encode(profile))
    let sealed: [String: Any] = ["kdf": "pbkdf2-hmac-sha256", "iterations": 10_000, "salt": salt.base64EncodedString(), "box": box.base64EncodedString()]
    let file: [String: Any] = ["format": "ccinnmysql-backup", "version": 1, "createdAt": 800_000_000.0, "appVersion": "1.5.1",
                               "homeDirectory": home, "connections": [connection], "secrets": sealed, "knowledge": [base]]
    return try JSONSerialization.data(withJSONObject: file, options: [.sortedKeys, .withoutEscapingSlashes])
}

@Suite("Backup window", .serialized)
@MainActor
struct BackupCenterTests {
    @Test func theExportFormNeedsTheSamePassphraseTwice() async {
        let mac = TestMac(home: "/Users/old")
        defer { mac.remove() }
        mac.center.beginExport()
        mac.center.includePasswords = true
        mac.center.passphrase = "short"
        mac.center.passphraseConfirmation = "short"
        #expect(mac.center.exportProblem?.contains("12") == true)
        mac.center.passphrase = passphrase
        mac.center.passphraseConfirmation = passphrase + "!"
        #expect(mac.center.exportProblem == "The two passphrases differ.")
        await mac.center.export()
        #expect(mac.exportPanelShown == 0 && mac.center.stage == .exportForm, "nothing is asked or written while the form is invalid")
        mac.center.includePasswords = false
        #expect(mac.center.exportProblem == nil)
    }

    // Everything the user set up on one Mac arrives on another, the passphrase is checked, and Restore takes it back.
    @Test func aBackupMovesToAnotherMacAndCanBeTakenBack() async throws {
        let old = TestMac(home: "/Users/old")
        let new = TestMac(home: "/Users/new")
        defer { old.remove(); new.remove() }
        let profile = try old.profiles.save(ConnectionProfile(name: "prod", host: "db.prod", port: 3306, username: "analyst"), password: "s3cret",
                                            sshSecret: nil)
        old.defaults.set(5000, forKey: "autoLimit")
        try old.center.stores.knowledge.updateDatabase(key) { (knowledge: inout DatabaseKnowledge) -> Void in
            knowledge.notes = [Note(id: "n1", table: "report_crm_hour", column: nil, kind: .description, text: "revenue in USD", evidence: [],
                                    by: "user", at: Date(timeIntervalSince1970: 1_800_000_000), fingerprint: nil)]
        }
        let file = old.directory.appendingPathComponent("move.\(BackupFormat.fileExtension)")
        old.exportURL = file

        old.center.beginExport()
        old.center.includePasswords = true
        old.center.passphrase = passphrase
        old.center.passphraseConfirmation = passphrase
        await old.center.export()
        #expect(old.center.stage == .exported)
        #expect(old.center.exportResult?.secretCount == 1)
        #expect(old.center.passphrase.isEmpty && old.center.passphraseConfirmation.isEmpty, "the passphrase is not kept")
        let written = try String(contentsOf: file, encoding: .utf8)
        #expect(!written.contains("s3cret") && !written.contains(passphrase))

        new.importURL = file
        await new.center.beginImport()
        #expect(new.center.stage == .passphrase)
        new.center.importPassphrase = "not the passphrase"
        await new.center.unlock()
        #expect(new.center.stage == .passphrase)
        #expect(new.center.passphraseMessage == BackupError.wrongPassphrase.localizedDescription)
        new.center.importPassphrase = passphrase
        await new.center.unlock()
        #expect(new.center.stage == .preview)
        let plan = try #require(new.center.plan)
        #expect(plan.isAuthenticated)
        #expect(plan.profiles.map(\.status) == [.new])
        #expect(plan.knowledge?.databases.map(\.status) == [.new])

        await new.center.performImport()
        #expect(new.center.stage == .report)
        let report = try #require(new.center.report)
        #expect(report.succeeded, "\(report.failureMessage ?? "")")
        #expect(report.needsMCPRestart)
        #expect(new.profiles.profiles.map(\.id) == [profile.id])
        #expect(try new.secrets.secret(for: SecretKey(profileID: profile.id, kind: .password)) == "s3cret")
        #expect(new.defaults.integer(forKey: "autoLimit") == 5000)
        #expect(try new.center.stores.knowledge.database(key)?.notes.map(\.text) == ["revenue in USD"])
        #expect(new.center.plan == nil, "decrypted secrets are not kept after the import")

        #expect(new.center.canRestore)
        await new.center.restoreSnapshot()
        #expect(new.center.report?.succeeded == true, "\(new.center.report?.failureMessage ?? "")")
        #expect(new.profiles.profiles.isEmpty)
        #expect(try new.secrets.secret(for: SecretKey(profileID: profile.id, kind: .password)) == nil, "the added profile's password goes too")
        #expect(new.defaults.object(forKey: "autoLimit") == nil)
        #expect(try new.center.stores.knowledge.database(key) == nil)
        #expect(!new.center.canRestore, "a restore is not restored")
    }

    @Test func skippingThePassphraseImportsEverythingButPasswords() async throws {
        let old = TestMac(home: "/Users/old")
        let new = TestMac(home: "/Users/new")
        defer { old.remove(); new.remove() }
        let profile = try old.profiles.save(ConnectionProfile(name: "prod", host: "db.prod"), password: "s3cret", sshSecret: nil)
        old.exportURL = old.directory.appendingPathComponent("move.\(BackupFormat.fileExtension)")
        old.center.beginExport()
        old.center.includePasswords = true
        old.center.passphrase = passphrase
        old.center.passphraseConfirmation = passphrase
        await old.center.export()

        await new.center.open(try #require(old.exportURL))
        #expect(new.center.stage == .passphrase)
        await new.center.continueWithoutPasswords()
        let plan = try #require(new.center.plan)
        #expect(!plan.isAuthenticated)
        await new.center.performImport()
        #expect(new.profiles.profiles.map(\.id) == [profile.id])
        #expect(try new.secrets.secret(for: SecretKey(profileID: profile.id, kind: .password)) == nil)
    }

    @Test func importingTheSameBackupTwiceChangesNothing() async throws {
        let mac = TestMac(home: "/Users/me")
        defer { mac.remove() }
        try mac.profiles.save(ConnectionProfile(name: "prod", host: "db.prod"), password: nil, sshSecret: nil)
        mac.exportURL = mac.directory.appendingPathComponent("self.\(BackupFormat.fileExtension)")
        mac.center.beginExport()
        await mac.center.export()
        await mac.center.open(try #require(mac.exportURL))
        #expect(mac.center.stage == .preview)
        #expect(mac.center.plan?.isUnchanged == true)
        await mac.center.performImport()
        #expect(mac.center.stage == .preview, "a plan that changes nothing is not applied")
    }

    @Test func aFileThatIsNotABackupSaysSo() async throws {
        let mac = TestMac(home: "/Users/me")
        defer { mac.remove() }
        let file = mac.directory.appendingPathComponent("notes.txt")
        try FileManager.default.createDirectory(at: mac.directory, withIntermediateDirectories: true)
        try Data("hello\n".utf8).write(to: file)
        await mac.center.open(file)
        #expect(mac.center.stage == .failed(BackupError.notABackup.localizedDescription))
    }

    @Test func missingProjectsSuggestACommonPrefix() async throws {
        let old = TestMac(home: "/Users/old")
        let new = TestMac(home: "/Users/new")
        defer { old.remove(); new.remove() }
        try old.center.stores.knowledge.updateIndex { (index: inout KnowledgeIndex) -> Void in
            index.projects = [KnowledgeIndex.Project(id: "p1", path: "/Volumes/Work/code/crm", name: "crm", gitRemote: nil, addedAt: Date(), addedBy: "user"),
                              KnowledgeIndex.Project(id: "p2", path: "/Volumes/Work/code/ssp", name: "ssp", gitRemote: nil, addedAt: Date(), addedBy: "user")]
        }
        old.exportURL = old.directory.appendingPathComponent("move.\(BackupFormat.fileExtension)")
        old.center.beginExport()
        await old.center.export()
        await new.center.open(try #require(old.exportURL))
        #expect(new.center.plan?.knowledge?.projects.allSatisfy(\.isMissing) == true)
        #expect(new.center.remapFrom == "/Volumes/Work/code")
        #expect(new.center.remapTo == "~/code")
        new.center.remapCommonPrefix()
        #expect(new.center.plan?.knowledge?.projects.map(\.path) == ["~/code/crm", "~/code/ssp"])
        #expect(new.center.remapMessage == "2 projects moved.")
    }

    // Review: a second flow started while one runs must be refused, not overwrite the first one's state.
    @Test(.timeLimit(.minutes(10))) func nothingStartsWhileAnOperationRuns() async throws {
        var gate: GatedSecretStore?
        let mac = TestMac(home: "/Users/me") { secrets in
            let store = GatedSecretStore(secrets)
            gate = store
            return store
        }
        let held = try #require(gate)
        defer {
            held.open()
            mac.remove()
        }
        try mac.profiles.save(ConnectionProfile(name: "prod", host: "db.prod"), password: "p-prod", sshSecret: nil)
        let file = mac.directory.appendingPathComponent("busy.\(BackupFormat.fileExtension)")
        mac.exportURL = file
        mac.center.beginExport()
        mac.center.includePasswords = true
        mac.center.passphrase = passphrase
        mac.center.passphraseConfirmation = passphrase
        let export = Task { await mac.center.export() }
        await held.waitForArrival()
        #expect(mac.center.isBusy)
        await mac.center.open(file)
        #expect(mac.center.importURL == nil && mac.center.isBusy, "no file is opened while busy")
        mac.center.beginExport()
        #expect(mac.center.isBusy, "no other export starts")
        mac.center.showHome()
        #expect(mac.center.isBusy, "and the operation is not left")
        held.open()
        await export.value
        #expect(mac.center.stage == .exported)
    }

    // Review: a restore that stopped part-way can be run again once the cause is fixed.
    @Test func aFailedRestoreCanBeRetried() async throws {
        let old = TestMac(home: "/Users/old")
        let new = TestMac(home: "/Users/new")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: new.directory.path)
            old.remove()
            new.remove()
        }
        try old.profiles.save(ConnectionProfile(name: "prod", host: "db.prod"), password: nil, sshSecret: nil)
        old.exportURL = old.directory.appendingPathComponent("move.\(BackupFormat.fileExtension)")
        old.center.beginExport()
        await old.center.export()
        await new.center.open(try #require(old.exportURL))
        await new.center.performImport()
        #expect(new.profiles.profiles.count == 1)

        // connections.json cannot be replaced while its folder is read-only.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: new.directory.path)
        await new.center.restoreSnapshot()
        #expect(new.center.report?.failedStep == .profiles)
        #expect(new.center.canRestore, "Restore is offered again")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: new.directory.path)
        await new.center.restoreSnapshot()
        #expect(new.center.report?.succeeded == true, "\(new.center.report?.failureMessage ?? "")")
        #expect(new.profiles.profiles.isEmpty)
        #expect(!new.center.canRestore)
    }

    // Review: closing the window drops a decrypted plan instead of keeping it until the next flow.
    @Test func closingTheWindowForgetsTheDecryptedPlan() async throws {
        let old = TestMac(home: "/Users/old")
        let new = TestMac(home: "/Users/new")
        defer { old.remove(); new.remove() }
        try old.profiles.save(ConnectionProfile(name: "prod", host: "db.prod"), password: "s3cret", sshSecret: nil)
        old.exportURL = old.directory.appendingPathComponent("move.\(BackupFormat.fileExtension)")
        old.center.beginExport()
        old.center.includePasswords = true
        old.center.passphrase = passphrase
        old.center.passphraseConfirmation = passphrase
        await old.center.export()
        await new.center.open(try #require(old.exportURL))
        new.center.importPassphrase = passphrase
        await new.center.unlock()
        #expect(new.center.plan?.secretWrites.isEmpty == false)
        new.center.windowClosed()
        #expect(new.center.plan == nil && new.center.stage == .home)

        await new.center.open(try #require(old.exportURL))
        new.center.importPassphrase = ""
        await new.center.unlock()
        #expect(new.center.stage == .passphrase && new.center.passphraseMessage == nil, "an empty passphrase is not tried")
        new.center.beginExport()
        #expect(new.center.plan == nil)
    }

    @Test func profileEditsCountAsChangesForBackups() throws {
        let mac = TestMac(home: "/Users/me")
        defer { mac.remove() }
        var profile = try mac.profiles.save(ConnectionProfile(name: "prod", host: "db.prod"), password: nil, sshSecret: nil)
        profile.updatedAt = Date(timeIntervalSince1970: 0)
        try mac.profiles.apply([profile])
        let before = try #require(mac.profiles.profiles.first?.updatedAt)
        mac.profiles.setMCPAccess(.readOnly, for: profile)
        #expect(try #require(mac.profiles.profiles.first?.updatedAt) > before, "a newer edit wins an import conflict")
    }

    // A CcinnMysql 1.5 backup still imports: the passphrase stage opens its passwords, and it is never verified.
    @Test func aBackupMadeBy15IsConvertedAndStaysUnverified() async throws {
        let mac = TestMac(home: "/Users/new")
        defer { mac.remove() }
        var profile = ConnectionProfile(name: "prod", host: "db.prod", username: "analyst", tlsMode: .verifyIdentity,
                                        caCertificatePath: "/Users/old/certs/ca.pem", mcpAccess: .readOnly, aiAllowsPrivilegedAccount: true)
        profile.updatedAt = nil
        let file = mac.directory.appendingPathComponent("old.\(BackupFormat.fileExtension)")
        try FileManager.default.createDirectory(at: mac.directory, withIntermediateDirectories: true)
        try legacyBackup(of: profile, password: "s3cret", passphrase: "eight ch", home: "/Users/old").write(to: file)

        await mac.center.open(file)
        #expect(mac.center.stage == .passphrase, "its passwords need the passphrase it was made with")
        #expect(mac.center.header?.formatVersion == 1)
        mac.center.importPassphrase = "not it at all"
        await mac.center.unlock()
        #expect(mac.center.passphraseMessage == BackupError.wrongPassphraseOrModified.localizedDescription)
        mac.center.importPassphrase = "eight ch"
        await mac.center.unlock()
        #expect(mac.center.stage == .preview, "1.5 accepted passphrases of eight characters")
        let plan = try #require(mac.center.plan)
        #expect(!plan.isAuthenticated)
        #expect(plan.warnings.contains(.legacySecretsUnverified))
        let item = try #require(plan.profiles.first)
        #expect(item.imported.caCertificatePath == "~/certs/ca.pem", "paths under the old home travel as ~/…")
        #expect(!item.imported.aiAllowsPrivilegedAccount && item.flags.contains(.privilegedOptInReset))

        await mac.center.performImport()
        #expect(mac.center.report?.succeeded == true, "\(mac.center.report?.failureMessage ?? "")")
        #expect(try mac.secrets.secret(for: SecretKey(profileID: profile.id, kind: .password)) == "s3cret")
        #expect(try mac.center.stores.knowledge.database(key)?.notes.map(\.text) == ["revenue in USD"])
    }
}
