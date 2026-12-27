//
// ReaderPageProgressSnapshot.swift
//

import Foundation

struct ReaderPageProgressSnapshot: Sendable {
  let source: ReaderProgressSource
  var bookId: String { source.bookId }
  let page: Int
  let completed: Bool
}
