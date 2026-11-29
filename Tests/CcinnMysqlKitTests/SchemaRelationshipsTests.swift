import Foundation
import MySQLKit
import Testing
@testable import CcinnMysqlKit

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let orders = TableKey(database: "shop", table: "orders")
private let customers = TableKey(database: "shop", table: "customers")
private let shopKey = DatabaseKey(cluster: ClusterKey(rawValue: "my://db:3306"), catalog: "def", database: "shop")

private func relationship(_ from: TableKey, _ fromColumns: [String], _ to: TableKey, _ toColumns: [String], _ confidence: Int) -> SchemaRelationship {
    SchemaRelationship(from: from, fromColumns: fromColumns, to: to, toColumns: toColumns, confidence: confidence)
}

private func foreignKey(_ columns: [String], _ schema: String, _ table: String, _ referenced: [String]) -> ForeignKeyInfo {
    ForeignKeyInfo(name: "fk", columns: columns, referencedSchema: schema, referencedTable: table, referencedColumns: referenced)
}

@Suite("Completion relationships")
struct SchemaRelationshipsTests {
    @Test func declaredKeysKeepColumnOrderAndOtherDatabases() {
        let found = SchemaRelationships.declared(["Orders": [foreignKey(["customer_id", "region"], "shop", "customers", ["id", "region"]),
                                                             foreignKey(["lead_id"], "crm", "leads", ["id"])]], database: "shop")
        #expect(found.contains(relationship(orders, ["customer_id", "region"], customers, ["id", "region"], 100)))
        #expect(found.contains(relationship(orders, ["lead_id"], TableKey(database: "crm", table: "leads"), ["id"], 100)))
        #expect(found.count == 2)
    }

    @Test func brokenDeclarationsAreLeftOut() {
        let found = SchemaRelationships.declared(["orders": [foreignKey(["a", "b"], "shop", "customers", ["id"]), foreignKey([], "shop", "customers", []),
                                                             foreignKey(["a"], "shop", "", ["id"])]], database: "shop")
        #expect(found.isEmpty)
    }

    @Test func theMoreCertainOfTwoWins() {
        let inferred = relationship(customers, ["ID"], orders, ["Customer_ID"], 60)
        let declared = relationship(orders, ["customer_id"], customers, ["id"], 100)
        for sets in [[[inferred], [declared]], [[declared], [inferred]]] {
            let index = SchemaRelationships.index(sets)
            #expect(index[orders] == [declared], "the same pair of columns, whichever way round it is written")
            #expect(index[customers] == [declared])
        }
    }

    @Test func compositeKeysMatchColumnByColumn() {
        let first = relationship(orders, ["a", "b"], customers, ["x", "y"], 100)
        let reordered = relationship(orders, ["b", "a"], customers, ["y", "x"], 60)
        let crossed = relationship(orders, ["a", "b"], customers, ["y", "x"], 60)
        #expect(SchemaRelationships.index([[first, reordered, crossed]])[orders] == [first, crossed])
    }

    @Test func aTableRelatedToItselfIsListedOnce() {
        let parent = relationship(customers, ["parent_id"], customers, ["id"], 100)
        #expect(SchemaRelationships.index([[parent]]) == [customers: [parent]])
    }

    @Test func strongestFirstWhateverTheOrderTheyCameIn() {
        let items = TableKey(database: "shop", table: "order_items")
        let all = [relationship(orders, ["a"], customers, ["id"], 50), relationship(items, ["order_id"], orders, ["id"], 100),
                   relationship(orders, ["b"], customers, ["id"], 50)]
        let expected = SchemaRelationships.index([all])[orders]?.map(\.confidence)
        #expect(expected == [100, 50, 50])
        #expect(SchemaRelationships.index([all.reversed()]) == SchemaRelationships.index([all]))
    }

    @Test func mergingStaysLinear() async {
        let growth = await measureGrowth(size: 500, make: { (count: Int) -> [SchemaRelationship] in
            (0..<count).map { relationship(TableKey(database: "shop", table: "t\($0)"), ["c"], customers, ["id"], $0 % 100) }
        }, run: { SchemaRelationships.index([$0, $0]).count })
        #expect(growth.isLinear, "\(growth)")
    }
}

@Suite("Completion relationships from the knowledge base")
struct KnownRelationshipsTests {
    private func table(_ name: String, _ columns: [String], state: TableFacts.State = .fresh) -> TableFacts {
        TableFacts(name: name, kind: .table, columns: columns.map { ColumnFacts(name: $0, type: "bigint", isKey: false) }, fingerprint: "f", state: state,
                   firstSeen: now)
    }

    private func known(_ from: String, _ fromColumn: String, _ to: String, _ toColumn: String, _ kind: Relationship.Kind = .manyToOne,
                       _ status: Relationship.Status = .inferred, evidence: [Evidence]) -> Relationship {
        Relationship(from: .init(table: from, columns: [fromColumn]), to: .init(table: to, columns: [toColumn]), kind: kind, status: status, evidence: evidence)
    }

    private func knowledge(_ relationships: [Relationship]) -> DatabaseKnowledge {
        var knowledge = DatabaseKnowledge(key: shopKey)
        knowledge.tables = [table("orders", ["id", "customer_id", "city", "dt"]), table("customers", ["id", "city", "dt"]), table("old", ["id"], state: .dropped)]
        knowledge.relationships = relationships
        return knowledge
    }

    @Test func keepsConfidenceAndDirection() {
        let confirmed = known("orders", "customer_id", "customers", "id", .manyToOne, .confirmed, evidence: [Evidence(source: .user, at: now)])
        let found = SchemaRelationships.known(knowledge([confirmed]))
        #expect(found == [relationship(orders, ["customer_id"], customers, ["id"], 100)])
    }

    @Test func leavesOutWhatIsRejectedWeakLineageOrBroken() {
        let rejected = known("orders", "id", "customers", "id", .manyToOne, .rejected, evidence: [Evidence(source: .history, at: now)])
        var userRejection = Evidence(source: .user, at: now)
        userRejection.verdict = .reject
        let refused = known("orders", "city", "customers", "id", evidence: [Evidence(source: .history, at: now), userRejection])
        let lineage = known("orders", "customer_id", "customers", "id", .lineage, evidence: [Evidence(source: .lineage, at: now)])
        let sharedName = known("orders", "city", "customers", "city", .sharedKey, evidence: [Evidence(source: .naming, score: 60, at: now)])
        let grain = known("orders", "dt", "customers", "dt", evidence: [Evidence(source: .history, statements: 20, at: now)])
        let gone = known("orders", "customer_id", "old", "id", evidence: [Evidence(source: .definition, at: now)])
        let noColumn = known("orders", "nothing", "customers", "id", evidence: [Evidence(source: .definition, at: now)])
        #expect(SchemaRelationships.known(knowledge([rejected, refused, lineage, sharedName, grain, gone, noColumn])).isEmpty)
    }

    @Test func aSharedKeySeenInQueriesIsKept() {
        let shared = known("orders", "city", "customers", "city", .sharedKey, evidence: [Evidence(source: .history, statements: 4, at: now)])
        #expect(SchemaRelationships.known(knowledge([shared])).map(\.confidence) == [75])
    }

    @Test func otherDatabasesKeepTheirName() {
        var crossed = known("orders", "customer_id", "leads", "id", evidence: [Evidence(source: .definition, at: now)])
        crossed.to.database = "crm"
        #expect(SchemaRelationships.known(knowledge([crossed])).map(\.to) == [TableKey(database: "crm", table: "leads")])
    }

    @Test func theFileIsReadAgainOnlyWhenItChanged() throws {
        let store = KnowledgeStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("ccinn-completion-\(UUID().uuidString)", isDirectory: true))
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let missing = try #require(store.knownRelationships(of: shopKey, unless: nil))
        #expect(missing.relationships.isEmpty)
        #expect(store.knownRelationships(of: shopKey, unless: missing) == nil, "still missing")
        let confirmed = known("orders", "customer_id", "customers", "id", .manyToOne, .confirmed, evidence: [Evidence(source: .user, at: now)])
        try store.updateDatabase(shopKey) { (stored: inout DatabaseKnowledge) -> Void in stored = knowledge([confirmed]) }
        let loaded = try #require(store.knownRelationships(of: shopKey, unless: missing))
        #expect(loaded.relationships.count == 1)
        #expect(store.knownRelationships(of: shopKey, unless: loaded) == nil)
        try store.updateDatabase(shopKey) { (stored: inout DatabaseKnowledge) -> Void in stored.relationships = [] }
        #expect(try #require(store.knownRelationships(of: shopKey, unless: loaded)).relationships.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: store.directory.appendingPathComponent("databases/nothing.json").path))
    }

    @Test func anUnreadableFileIsNothingKnown() throws {
        let store = KnowledgeStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("ccinn-completion-\(UUID().uuidString)", isDirectory: true))
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try store.updateDatabase(shopKey) { (_: inout DatabaseKnowledge) -> Void in }
        try Data("{ not json".utf8).write(to: store.databaseURL(shopKey))
        let broken = try #require(store.knownRelationships(of: shopKey, unless: nil))
        #expect(broken.relationships.isEmpty)
        #expect(store.knownRelationships(of: shopKey, unless: broken) == nil, "not parsed again until it changes")
    }
}
