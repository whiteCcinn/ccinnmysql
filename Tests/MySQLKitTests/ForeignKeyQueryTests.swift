import Foundation
import Testing
@testable import MySQLKit

@Suite("Foreign key queries")
struct ForeignKeyQueryTests {
    // MySQL 5.7 opens every database's tables for a join with REFERENTIAL_CONSTRAINTS.
    @Test func aWholeDatabaseIsOneQueryOfOneTable() {
        let sql = MySQLClient.foreignKeysQuery(schema: "sh'op", tables: nil)
        #expect(!sql.contains("JOIN") && !sql.contains("REFERENTIAL_CONSTRAINTS"))
        let schema: String = SQLText.literal("sh'op")
        #expect(sql.contains("k.TABLE_SCHEMA = \(schema) "), "names are literals: \(sql)")
        #expect(!sql.contains("TABLE_NAME IN"))
        #expect(sql.contains("ORDER BY k.TABLE_NAME, k.CONSTRAINT_NAME, k.ORDINAL_POSITION"))
    }

    @Test func someTablesOnly() {
        let sql = MySQLClient.foreignKeysQuery(schema: "shop", tables: ["orders", "o'brien"])
        let names: String = ["orders", "o'brien"].map(SQLText.literal).joined(separator: ", ")
        #expect(sql.contains("k.TABLE_NAME IN (\(names))"), "\(sql)")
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
