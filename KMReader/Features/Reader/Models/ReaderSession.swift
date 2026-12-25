//
// ReaderSession.swift
//
//

import Foundation

struct ReaderSession: Equatable, Identifiable {
  let id: UUID
  var book: Book
  var incognito: Bool
  var readListContext: ReaderReadListContext?
  var sourceBookId: String
  var instanceId: String
  /// Login that opened this reader session, kept across view remounts so a credential
  /// change cannot silently rebind an open reader to another account.
  let boundSession: BoundReaderSession
  var visitedBookIds: Set<String> = []
  var visitedSeriesIds: Set<String> = []
  var handoffTitle: String = ""
  var handoffURL: URL?

  init(
    id: UUID = UUID(),
    book: Book,
    incognito: Bool,
    readListContext: ReaderReadListContext?,
    sourceBookId: String? = nil,
    instanceId: String = AppConfig.current.instanceId,
    boundSession: BoundReaderSession = BoundReaderSession()
  ) {
    self.id = id
    self.book = book
    self.incognito = incognito
    self.readListContext = readListContext
    self.sourceBookId = sourceBookId ?? book.id
    self.instanceId = instanceId
    self.boundSession = boundSession
  }
}
