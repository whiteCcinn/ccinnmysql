import Foundation
import Testing
@testable import MySQLKit

@Suite("Foreign key queries")
struct ForeignKeyQueryTests {
    @Test func aWholeDatabaseIsOneQueryBoundToThatDatabase() {
        let sql = MySQLClient.foreignKeysQuery(schema: "sh'op", tables: nil)
        #expect(sql.contains("k.TABLE_SCHEMA = 'sh''op'") || sql.contains("k.TABLE_SCHEMA = 'sh\\'op'"), "names are literals: \(sql)")
        // Both tables are looked up in one schema: servers before MySQL 8.0 read every database's files otherwise.
        #expect(sql.contains("k.CONSTRAINT_SCHEMA = "))
        #expect(sql.contains("r.CONSTRAINT_SCHEMA = 'sh"))
        #expect(!sql.contains("TABLE_NAME IN"))
        #expect(sql.contains("ORDER BY k.TABLE_NAME, k.CONSTRAINT_NAME, k.ORDINAL_POSITION"))
    }

    @Test func someTablesBoundBothSides() {
        let sql = MySQLClient.foreignKeysQuery(schema: "shop", tables: ["orders", "o'brien"])
        #expect(sql.contains("k.TABLE_NAME IN ('orders', "))
        #expect(sql.contains("r.TABLE_NAME IN ('orders', "))
        #expect(!sql.contains("'o'brien'"), "quoted: \(sql)")
    }

    @Test func informationSchemaReadsTableFilesBeforeMySQL8() {
        func info(_ version: String, _ flavor: String = "") -> ServerInfo {
            ServerInfo(versionString: version, versionComment: flavor, protocolVersion: version, authPlugin: "")
        }
        #expect(info("5.7.44-log", "MySQL Community Server").informationSchemaOpensTables)
        #expect(info("10.11.6-MariaDB", "mariadb.org binary distribution").informationSchemaOpensTables)
        #expect(!info("8.0.39", "MySQL Community Server").informationSchemaOpensTables)
        #expect(!info("9.6.0", "MySQL Community Server").informationSchemaOpensTables)
        #expect(info("unknown").informationSchemaOpensTables, "a server of unknown version is spared")
    }
}
