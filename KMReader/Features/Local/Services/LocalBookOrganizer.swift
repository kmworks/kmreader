//
// LocalBookOrganizer.swift
//
//

import Foundation

@MainActor
enum LocalBookOrganizer {
  static func deleteBook(bookId: String) async throws {
    try await LocalLibraryReconciler.shared.deleteBook(bookId: bookId)
  }
}
