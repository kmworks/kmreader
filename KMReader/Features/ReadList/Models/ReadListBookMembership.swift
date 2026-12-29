//
// ReadListBookMembership.swift
//
//

import Foundation
import GRDB

nonisolated struct ReadListBookMembership: Codable, Equatable, FetchableRecord, PersistableRecord, Sendable {
  static let databaseTableName = "read_list_books"

  let instanceId: String
  let readListId: String
  let bookId: String
  let position: Int
  /// The place the book's own metadata gives it in the list, for lists built from ComicInfo.
  var declaredNumber: Int?

  enum CodingKeys: String, CodingKey {
    case instanceId = "instance_id"
    case readListId = "read_list_id"
    case bookId = "book_id"
    case position
    case declaredNumber = "declared_number"
  }

  /// Omits `declared_number` when nil (GRDB's synthesized encoder would write NULL),
  /// so inserts from migrations that predate the column keep running on the older schema.
  func encode(to container: inout PersistenceContainer) throws {
    container[CodingKeys.instanceId.stringValue] = instanceId
    container[CodingKeys.readListId.stringValue] = readListId
    container[CodingKeys.bookId.stringValue] = bookId
    container[CodingKeys.position.stringValue] = position
    if let declaredNumber {
      container[CodingKeys.declaredNumber.stringValue] = declaredNumber
    }
  }
}
