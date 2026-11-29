import Foundation
import MySQLKit

/// One database's objects, prepared for completion once per load and shared by every snapshot and request since.
public final class SchemaIndex: Sendable {
    public let database: String
    public let objects: [SchemaSnapshot.ObjectEntry]
    private let positionByName: [String: Int]

    public init(database: String, objects: [SchemaSnapshot.ObjectEntry]) {
        self.database = database
        self.objects = objects
        positionByName = Dictionary(objects.enumerated().map { ($1.name.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Case-insensitive, O(1).
    public func object(named name: String) -> SchemaSnapshot.ObjectEntry? {
        positionByName[name.lowercased()].map { objects[$0] }
    }
}
