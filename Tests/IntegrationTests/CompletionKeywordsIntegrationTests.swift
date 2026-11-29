import Foundation
import Testing
@testable import CcinnMysqlKit
@testable import MySQLKit

/// Every keyword completion offers between any two words of a set of statements, put there and read by MySQL 8.4's parser:
/// `PREPARE` of the text before, the keyword and a `]`, which nothing accepts anywhere. The syntax error must be at the
/// `]`: then the parser has read the keyword. PREPARE parses and executes nothing, also of the statements it cannot prepare.
///
/// What this does not prove:
/// - that nothing is missing: only what is offered is looked at, and only in the statements of `CompletionCorpus`;
/// - that the keyword is of use there, or that a statement with it can be executed;
/// - anything about other servers. The grammars of MySQL 5.7, 8.0 and 9 and of MariaDB differ, and completion offers the
///   words of them all, not knowing the server. `otherServers` lists what only others have; that they do is from their
///   manuals and not checked here. That 8.4's words (EXCEPT, LATERAL, INVISIBLE, …) are no words of older servers is not
///   looked at either: there they are offered and refused.
@Suite("Completion keywords integration", .enabled(if: IntegrationEnvironment.isEnabled), .serialized)
struct CompletionKeywordsIntegrationTests {
    static let targets: [IntegrationEnvironment.Target] = IntegrationEnvironment.targets.filter { $0.label == "MySQL 8.4" }

    /// What 8.4 refuses because it is of other servers: `what stands before ¦ the keywords ¦ the servers`.
    static let otherServers: [Exception] = """
    ¦ RETURNING ¦ MariaDB 10.0 (DELETE), 10.5 (INSERT, REPLACE)
    GROUP_CONCAT( ¦ LIMIT ¦ MariaDB 10.3
    ¦ UUID, INET4, INET6 ¦ MariaDB 10.7, 10.10, 10.5
    ¦ VECTOR ¦ MySQL 9.0, MariaDB 11.7
    ¦ WITH SYSTEM VERSIONING, WITHOUT SYSTEM VERSIONING, PERIOD FOR SYSTEM_TIME, SYSTEM_TIME ¦ MariaDB 10.3
    ¦ TRANSACTIONAL, PAGE_CHECKSUM, PAGE, PERSISTENT ¦ MariaDB
    ¦ NOCOPY ¦ MariaDB 10.3
    CREATE ¦ OR REPLACE TABLE, INDEX IF NOT EXISTS, SEQUENCE ¦ MariaDB 10.1, 10.3
    CREATE ¦ VIEW IF NOT EXISTS ¦ MariaDB 10.1, MySQL 9.1
    CREATE OR REPLACE ¦ TABLE, TEMPORARY TABLE, PROCEDURE, FUNCTION, TRIGGER, EVENT, INDEX, UNIQUE INDEX, DATABASE, USER, ROLE, SEQUENCE ¦ MariaDB 10.1
    DEFINER = ¦ AGGREGATE FUNCTION ¦ MariaDB 10.3
    DATABASE ¦ COMMENT ¦ MariaDB 10.5
    ALTER ¦ SEQUENCE, TABLE IF EXISTS, IGNORE TABLE, ONLINE TABLE ¦ MariaDB
    ALTER TABLE ¦ IF EXISTS, IF NOT EXISTS, COLUMN IF EXISTS, COLUMN IF NOT EXISTS, INDEX IF EXISTS, INDEX IF NOT EXISTS, KEY IF EXISTS ¦ MariaDB
    ALTER TABLE ¦ KEY IF NOT EXISTS, FOREIGN KEY IF EXISTS, CONSTRAINT IF EXISTS, ADD COLUMN IF NOT EXISTS, DROP COLUMN IF EXISTS ¦ MariaDB
    ALTER TABLE ¦ MODIFY COLUMN IF EXISTS, CHANGE COLUMN IF EXISTS, ADD INDEX IF NOT EXISTS, DROP INDEX IF EXISTS ¦ MariaDB
    ALTER TABLE ¦ ADD KEY IF NOT EXISTS, DROP FOREIGN KEY IF EXISTS, DROP CONSTRAINT IF EXISTS ¦ MariaDB
    DROP ¦ INDEX IF EXISTS, SEQUENCE, SEQUENCE IF EXISTS ¦ MariaDB
    DROP INDEX ¦ IF EXISTS ¦ MariaDB 10.1
    RENAME TABLE ¦ IF EXISTS ¦ MariaDB 10.5
    SHOW ¦ CREATE SEQUENCE, SEQUENCE ¦ MariaDB 10.3
    SHOW ¦ SLAVE STATUS, MASTER STATUS, SLAVE HOSTS ¦ MySQL 5.7, 8.0, MariaDB
    START ¦ SLAVE ¦ MySQL 5.7, 8.0, MariaDB
    STOP ¦ SLAVE ¦ MySQL 5.7, 8.0, MariaDB
    FLUSH ¦ HOSTS ¦ MySQL 5.7, 8.0, MariaDB
    LOCK TABLES ¦ LOW_PRIORITY WRITE ¦ MySQL 5.7, 8.0, MariaDB
    TO 'x' ¦ REQUIRE SSL ¦ MySQL 5.7, MariaDB
    BEGIN ¦ NOT ATOMIC ¦ MariaDB
    ANALYZE ¦ SELECT, WITH, INSERT INTO, REPLACE INTO, UPDATE, DELETE FROM, PERSISTENT FOR ALL ¦ MariaDB
    OPTIMIZE TABLE ¦ NOWAIT, WAIT ¦ MariaDB 10.3
    """.components(separatedBy: "\n").compactMap(Exception.init)

    struct Exception {
        let place: String
        let keywords: [String]

        init?(_ line: String) {
            let parts = line.components(separatedBy: "¦").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 3 else { return nil }
            place = parts[0]
            keywords = parts[1].components(separatedBy: ", ")
        }

        func covers(_ offer: Offer) -> Bool { keywords.contains(offer.keyword) && (place.isEmpty || offer.before.contains(place)) }
    }

    struct Offer: Hashable, Sendable {
        let before: String
        let keyword: String
    }

    /// What is offered before the first and after every word of the statements, a blank after it.
    static func offers() -> [Offer] {
        var seen = Set<Offer>()
        var offers: [Offer] = []
        for statement in CompletionCorpus.statements {
            let lexer = SQLLexer(statement)
            let starts: [String] = lexer.tokens().map { (token: SQLToken) -> String in lexer.text(in: 0..<token.range.upperBound) + " " }
            for before in [""] + starts {
                for keyword in keywords(after: before) {
                    let offer = Offer(before: before, keyword: keyword)
                    if seen.insert(offer).inserted { offers.append(offer) }
                }
            }
        }
        return offers
    }

    private static func keywords(after text: String) -> [String] {
        let lexer = SQLLexer(text)
        let tokens = lexer.tokens()
        let outline = SQLOutline.parse(tokens: tokens, lexer: lexer)
        return CompletionPosition.locate(tokens: tokens, lexer: lexer, cursor: lexer.units.count, outline: outline).keywords
    }

    /// Where the server's parser stops.
    private enum Reading: Equatable {
        /// At the `]`: it has read all before it.
        case complete
        /// Before: the rest, as the error quotes it.
        case syntaxError(String)
        /// Nothing can be said: another error, or none.
        case other(String)
    }

    private static func read(_ text: String, in session: SQLSession) async -> Reading {
        do {
            _ = try await session.run("PREPARE ccinn_keywords FROM " + SQLText.literal(text))
            return .other("no error")
        } catch let error as MySQLError {
            guard error.code == 1064, let near = error.message.range(of: "near '") else { return .other("\(error.code ?? 0): \(error.message)") }
            let rest = String(error.message[near.upperBound...])
            return rest.hasPrefix("]'") ? .complete : .syntaxError(rest)
        } catch {
            return .other("\(error)")
        }
    }

    @Test(arguments: targets)
    func theParserReadsEveryKeywordOffered(target: IntegrationEnvironment.Target) async throws {
        let client = try await MySQLClient.connect(IntegrationEnvironment.rootConfiguration(target), poolSize: 2)
        // Parsing needs a default database, and no table in it.
        _ = try await client.execute("CREATE DATABASE IF NOT EXISTS ccinn_keywords")
        let session = client.openSession(database: "ccinn_keywords")
        var problems: [String] = []
        for statement in CompletionCorpus.statements {
            let reading = await Self.read(statement + " ]", in: session)
            if reading != .complete { problems.append("\(statement): \(reading)") }
        }
        let offers = Self.offers()
        var accepted = 0
        var foreign = Set<String>()
        for offer in offers {
            let reading = await Self.read(offer.before + offer.keyword + " ]", in: session)
            if reading == .complete {
                accepted += 1
            } else if Self.otherServers.contains(where: { $0.covers(offer) }) {
                foreign.insert(offer.keyword)
            } else {
                problems.append("\(offer.before)⟨\(offer.keyword)⟩: \(reading)")
            }
        }
        await session.close()
        _ = try? await client.execute("DROP DATABASE IF EXISTS ccinn_keywords")
        await client.close()
        #expect(problems.isEmpty, "\(problems.count) of \(offers.count): \(problems.prefix(50).joined(separator: "\n"))")
        #expect(accepted > 30_000, "\(accepted) of \(offers.count)")
        // What the server does read after all is no exception.
        let stale: [String] = Self.otherServers.flatMap(\.keywords).filter { !foreign.contains($0) }
        #expect(stale.isEmpty, "\(stale)")
    }
}
