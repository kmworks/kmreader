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
}
