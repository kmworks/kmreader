//
// LocalListChanges.swift
//
//

import Foundation

/// Local collection/read-list ids touched while cataloging local books,
/// accumulated during a scan and flushed once the batch commits.
nonisolated struct LocalListChanges: Sendable {
  var collectionIds: Set<String> = []
  var readListIds: Set<String> = []

  var isEmpty: Bool {
    collectionIds.isEmpty && readListIds.isEmpty
  }

  mutating func merge(collectionIds: [String], readListIds: [String]) {
    self.collectionIds.formUnion(collectionIds)
    self.readListIds.formUnion(readListIds)
  }

  mutating func merge(_ other: LocalListChanges) {
    collectionIds.formUnion(other.collectionIds)
    readListIds.formUnion(other.readListIds)
  }

  func post(refreshDelay: UInt64 = ContentProjectionNotifier.localRefreshDelay) async {
    if !collectionIds.isEmpty {
      await ContentProjectionNotifier.postCollectionsDidChange(
        collectionIds: Array(collectionIds), refreshDelay: refreshDelay)
      for collectionId in collectionIds {
        try? await ThumbnailCache.refreshThumbnail(id: collectionId, type: .collection)
      }
    }
    if !readListIds.isEmpty {
      await ContentProjectionNotifier.postReadListsDidChange(
        readListIds: Array(readListIds), refreshDelay: refreshDelay)
      for readListId in readListIds {
        try? await ThumbnailCache.refreshThumbnail(id: readListId, type: .readlist)
      }
    }
  }
}
