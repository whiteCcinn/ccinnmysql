import Foundation
import Testing
@testable import CcinnMysqlKit

/// What the completion schema cache drops or reloads (fix-completion-accuracy).
@Suite("Completion schema cache")
struct CompletionSchemaTests {
    @Test func ddlNamesTheCurrentDatabaseAndItsTable() {
        let change = SchemaChange(sql: "ALTER TABLE orders ADD COLUMN paid_at DATETIME", currentDatabase: "shop")
        #expect(change.databases == ["shop"])
        #expect(change.tables.contains(TableKey(database: "shop", table: "orders")))
    }

    @Test func ddlNamesEveryQualifiedDatabase() {
        let create = SchemaChange(sql: "CREATE TABLE ads.clicks (id BIGINT PRIMARY KEY)", currentDatabase: "shop")
        #expect(create.databases == ["shop", "ads"])
        #expect(create.tables.contains(TableKey(database: "ads", table: "clicks")))
        let rename = SchemaChange(sql: "RENAME TABLE orders TO archive.orders_2025", currentDatabase: "shop")
        #expect(rename.databases == ["shop", "archive"])
        #expect(rename.tables.isSuperset(of: [TableKey(database: "shop", table: "orders"), TableKey(database: "archive", table: "orders_2025")]))
    }

    @Test func backQuotedNamesAreUnquoted() {
        let change = SchemaChange(sql: "DROP TABLE `my db`.`order`", currentDatabase: nil)
        #expect(change.databases == ["my db"])
        #expect(change.tables == [TableKey(database: "my db", table: "order")])
    }

    @Test func withoutACurrentDatabaseOnlyQualifiedNamesCount() {
        let change = SchemaChange(sql: "ALTER TABLE orders ADD INDEX (city)", currentDatabase: nil)
        #expect(change.databases.isEmpty)
        #expect(change.tables.isEmpty)
    }

    @Test func databaseDdlChangesTheDatabaseList() {
        for sql in ["CREATE DATABASE crm", "create schema if not exists crm", "DROP DATABASE crm", "DROP SCHEMA IF EXISTS `crm`",
                    "/* setup */ CREATE DATABASE crm"] {
            #expect(SchemaChange(sql: sql, currentDatabase: "shop").changesDatabaseList, "\(sql)")
        }
        for sql in ["CREATE TABLE crm (id INT)", "ALTER TABLE t ADD COLUMN database_name TEXT", "DROP TABLE schema_log"] {
            #expect(!SchemaChange(sql: sql, currentDatabase: "shop").changesDatabaseList, "\(sql)")
        }
    }

    // Run from another database: the one created, altered or dropped is what changed.
    @Test func databaseDdlNamesItsDatabase() {
        for sql in ["CREATE DATABASE zoo", "CREATE DATABASE IF NOT EXISTS `zoo` CHARACTER SET utf8mb4", "DROP DATABASE zoo", "drop schema if exists zoo",
                    "ALTER DATABASE zoo CHARACTER SET utf8mb4", "ALTER SCHEMA `zoo` READ ONLY = 1"] {
            #expect(SchemaChange(sql: sql, currentDatabase: "shop").databases.contains("zoo"), "\(sql)")
        }
        #expect(SchemaChange(sql: "CREATE DATABASE", currentDatabase: "shop").databases == ["shop"])
    }

    // MySQL allows a reserved word as a name right after a dot, and a name that starts with digits.
    @Test func aReservedWordAfterADotIsAName() {
        for (sql, table) in [("ALTER TABLE shop.order ADD c INT", "order"), ("DROP TABLE shop.key", "key"), ("ALTER TABLE `shop`.group ADD c INT", "group"),
                             ("TRUNCATE TABLE shop . select", "select"), ("DROP TABLE shop.`order`", "order")] {
            let change = SchemaChange(sql: sql, currentDatabase: "crm")
            #expect(change.databases.contains("shop"), "\(sql)")
            #expect(change.tables.contains(TableKey(database: "shop", table: table)), "\(sql)")
        }
        let digits = SchemaChange(sql: "DROP TABLE shop.2024_orders", currentDatabase: "crm")
        #expect(digits.databases.contains("shop"))
        #expect(digits.tables.contains(TableKey(database: "shop", table: "2024_orders")))
        #expect(!SchemaChange(sql: "ALTER TABLE orders ADD KEY (id)", currentDatabase: "shop").tables.contains(TableKey(database: "shop", table: "key")))
    }

    // MariaDB.
    @Test func replacingADatabaseChangesTheList() {
        for sql in ["CREATE OR REPLACE DATABASE zoo", "create or replace schema `zoo` character set utf8mb4"] {
            let change = SchemaChange(sql: sql, currentDatabase: "shop")
            #expect(change.changesDatabaseList, "\(sql)")
            #expect(change.databases.contains("zoo"), "\(sql)")
            #expect(change.droppedDatabase == "zoo", "its tables are gone: \(sql)")
        }
        #expect(!SchemaChange(sql: "CREATE OR REPLACE TABLE zoo (id INT)", currentDatabase: "shop").changesDatabaseList)
        #expect(SchemaChange(sql: "CREATE OR REPLACE VIEW zoo AS SELECT 1", currentDatabase: "shop").droppedDatabase == nil)
    }

    @Test func onlyADroppedDatabaseIsGone() {
        #expect(SchemaChange(sql: "DROP DATABASE IF EXISTS `my zoo`", currentDatabase: "shop").droppedDatabase == "my zoo")
        #expect(SchemaChange(sql: "/* x */ DROP SCHEMA zoo", currentDatabase: nil).droppedDatabase == "zoo")
        for sql in ["CREATE DATABASE zoo", "DROP TABLE zoo", "DROP DATABASE", "ALTER DATABASE zoo CHARACTER SET utf8mb4", "DROP VIEW schema_log"] {
            #expect(SchemaChange(sql: sql, currentDatabase: "shop").droppedDatabase == nil, "\(sql)")
        }
    }

    // `"orders"` is a name under ANSI_QUOTES and a string otherwise; a backslash ends nothing under NO_BACKSLASH_ESCAPES.
    @Test func ddlIsReadInTheSessionsMode() {
        let ansi = SQLLexingMode(ansiQuotes: true)
        let alter = SchemaChange(sql: #"ALTER TABLE "orders" ADD COLUMN paid_at DATETIME"#, currentDatabase: "shop", mode: ansi)
        #expect(alter.tables.contains(TableKey(database: "shop", table: "orders")))
        let qualified = SchemaChange(sql: #"DROP TABLE "my crm"."leads""#, currentDatabase: "shop", mode: ansi)
        #expect(qualified.databases.contains("my crm"))
        #expect(qualified.tables.contains(TableKey(database: "my crm", table: "leads")))
        #expect(SchemaChange(sql: #"DROP DATABASE "zoo""#, currentDatabase: "shop", mode: ansi).droppedDatabase == "zoo")
        let standard = SchemaChange(sql: #"ALTER TABLE orders COMMENT "leads""#, currentDatabase: "shop")
        #expect(!standard.tables.contains(TableKey(database: "shop", table: "leads")), "a string otherwise")
        let plain = SQLLexingMode(backslashEscapes: false)
        let literal = SchemaChange(sql: #"CREATE TABLE a (c INT COMMENT 'x') ; ALTER TABLE leads ADD d INT"#, currentDatabase: "shop", mode: plain)
        #expect(literal.tables.contains(TableKey(database: "shop", table: "leads")))
    }

    @Test func cachedSchemaAgesAndFailedLoadsBackOff() {
        let now = Date()
        #expect(!SchemaCachePolicy.isStale(loadedAt: now.addingTimeInterval(-60), now: now))
        #expect(SchemaCachePolicy.isStale(loadedAt: now.addingTimeInterval(-SchemaCachePolicy.maxAge - 1), now: now))
        #expect(SchemaCachePolicy.mayRetry(failedAt: nil, now: now))
        #expect(!SchemaCachePolicy.mayRetry(failedAt: now.addingTimeInterval(-5), now: now))
        #expect(SchemaCachePolicy.mayRetry(failedAt: now.addingTimeInterval(-SchemaCachePolicy.failureBackoff - 1), now: now))
    }
}
