//
// DatabaseOperator+LocalLists.swift
//
//

import Foundation
import GRDB

extension DatabaseOperator {
  @discardableResult
  func createLocalCollection(
    instanceId: String,
    name: String,
    ordered: Bool,
    seriesIds: [String]
  ) throws -> SeriesCollection {
    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedName.isEmpty else {
      throw AppErrorType.validationFailed(
        message: String(localized: "Collection name cannot be empty."))
    }
    return try write { db in
      let now = Date()
      let uniqueSeriesIds = Self.uniquePreservingOrder(seriesIds)
      let collection = KomgaCollection(
        collectionId: UUID().uuidString,
        instanceId: instanceId,
        name: trimmedName,
        ordered: ordered,
        createdDate: now,
        lastModifiedDate: now,
        filtered: false,
        seriesIds: uniqueSeriesIds
      )
      try save(collection, db: db)
      try refreshLocalSeriesCollectionIds(db: db, instanceId: instanceId, seriesIds: uniqueSeriesIds)
      return collection.toCollection()
    }
  }

  @discardableResult
  func updateLocalCollection(
    instanceId: String,
    collectionId: String,
    name: String? = nil,
    ordered: Bool? = nil,
    seriesIds: [String]? = nil
  ) throws -> [String] {
    try write { db in
      guard var collection = try fetchCollectionRecord(db: db, id: collectionId, instanceId: instanceId) else {
        throw AppErrorType.resourceNotFound(message: "Collection not found.")
      }
      if let name {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
          throw AppErrorType.validationFailed(
            message: String(localized: "Collection name cannot be empty."))
        }
        collection.name = trimmedName
      }
      if let ordered {
        collection.ordered = ordered
      }
      var affectedSeriesIds = Set<String>()
      if let seriesIds {
        let uniqueSeriesIds = Self.uniquePreservingOrder(seriesIds)
        affectedSeriesIds.formUnion(collection.seriesIds)
        affectedSeriesIds.formUnion(uniqueSeriesIds)
        collection.seriesIds = uniqueSeriesIds
      }
      collection.lastModifiedDate = Date()
      try save(collection, db: db)
      try refreshLocalSeriesCollectionIds(
        db: db, instanceId: instanceId, seriesIds: Array(affectedSeriesIds))
      return Array(affectedSeriesIds)
    }
  }

  /// Reorders the current members inside one write transaction so concurrent
  /// imports or pruning cannot be overwritten by a stale sheet snapshot.
  func reorderLocalCollection(
    instanceId: String,
    collectionId: String,
    following seriesIds: [String]
  ) throws {
    try write { db in
      guard var collection = try fetchCollectionRecord(db: db, id: collectionId, instanceId: instanceId) else {
        throw AppErrorType.resourceNotFound(message: "Collection not found.")
      }
      collection.ordered = true
      collection.seriesIds = collection.seriesIds.reordered(following: seriesIds)
      collection.lastModifiedDate = Date()
      try save(collection, db: db)
    }
  }

  @discardableResult
  func deleteLocalCollection(instanceId: String, collectionId: String) throws -> [String] {
    try write { db in
      let seriesIds =
        try fetchCollectionRecord(db: db, id: collectionId, instanceId: instanceId)?.seriesIds ?? []
      try KomgaCollection.deleteOne(db, key: CompositeID.generate(instanceId: instanceId, id: collectionId))
      try refreshLocalSeriesCollectionIds(db: db, instanceId: instanceId, seriesIds: seriesIds)
      return seriesIds
    }
  }

  @discardableResult
  func createLocalReadList(
    instanceId: String,
    name: String,
    summary: String,
    ordered: Bool,
    bookIds: [String]
  ) throws -> ReadList {
    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedName.isEmpty else {
      throw AppErrorType.validationFailed(
        message: String(localized: "Read list name cannot be empty."))
    }
    return try write { db in
      let now = Date()
      let uniqueBookIds = Self.uniquePreservingOrder(bookIds)
      var readList = KomgaReadList(
        readListId: UUID().uuidString,
        instanceId: instanceId,
        name: trimmedName,
        summary: summary.trimmingCharacters(in: .whitespacesAndNewlines),
        ordered: ordered,
        createdDate: now,
        lastModifiedDate: now,
        filtered: false,
        bookIds: uniqueBookIds
      )
      try replaceReadListBookMemberships(db: db, readList: readList)
      try syncReadListDownloadStatus(db: db, readList: &readList)
      try save(readList, db: db)
      try refreshLocalBookReadListIds(db: db, instanceId: instanceId, bookIds: uniqueBookIds)
      return readList.toReadList()
    }
  }

  @discardableResult
  func updateLocalReadList(
    instanceId: String,
    readListId: String,
    name: String? = nil,
    summary: String? = nil,
    ordered: Bool? = nil,
    bookIds: [String]? = nil
  ) throws -> [String] {
    try write { db in
      guard var readList = try fetchReadListRecord(db: db, id: readListId, instanceId: instanceId) else {
        throw AppErrorType.resourceNotFound(message: "Read list not found.")
      }
      if let name {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
          throw AppErrorType.validationFailed(
            message: String(localized: "Read list name cannot be empty."))
        }
        readList.name = trimmedName
      }
      if let summary {
        readList.summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
      }
      if let ordered {
        readList.ordered = ordered
      }
      var affectedBookIds = Set<String>()
      if let bookIds {
        let uniqueBookIds = Self.uniquePreservingOrder(bookIds)
        affectedBookIds.formUnion(readList.bookIds)
        affectedBookIds.formUnion(uniqueBookIds)
        let declaredNumbers = try fetchDeclaredNumbers(db: db, readList: readList)
        readList.bookIds = uniqueBookIds
        try replaceReadListBookMemberships(db: db, readList: readList, declaredNumbers: declaredNumbers)
      }
      readList.lastModifiedDate = Date()
      try syncReadListDownloadStatus(db: db, readList: &readList)
      try save(readList, db: db)
      try refreshLocalBookReadListIds(db: db, instanceId: instanceId, bookIds: Array(affectedBookIds))
      return Array(affectedBookIds)
    }
  }

  /// Reorders the current members inside one write transaction so concurrent
  /// imports or pruning cannot be overwritten by a stale sheet snapshot.
  func reorderLocalReadList(
    instanceId: String,
    readListId: String,
    following bookIds: [String]
  ) throws {
    try write { db in
      guard var readList = try fetchReadListRecord(db: db, id: readListId, instanceId: instanceId) else {
        throw AppErrorType.resourceNotFound(message: "Read list not found.")
      }
      let declaredNumbers = try fetchDeclaredNumbers(db: db, readList: readList)
      readList.ordered = true
      readList.bookIds = readList.bookIds.reordered(following: bookIds)
      readList.lastModifiedDate = Date()
      try replaceReadListBookMemberships(db: db, readList: readList, declaredNumbers: declaredNumbers)
      try save(readList, db: db)
    }
  }

  @discardableResult
  func deleteLocalReadList(instanceId: String, readListId: String) throws -> [String] {
    try write { db in
      let bookIds =
        try fetchReadListRecord(db: db, id: readListId, instanceId: instanceId)?.bookIds ?? []
      try deleteReadListBookMemberships(db: db, readListId: readListId, instanceId: instanceId)
      try KomgaReadList.deleteOne(db, key: CompositeID.generate(instanceId: instanceId, id: readListId))
      try ReadListReadingState
        .filter(Column("instance_id") == instanceId && Column("read_list_id") == readListId)
        .deleteAll(db)
      try refreshLocalBookReadListIds(db: db, instanceId: instanceId, bookIds: bookIds)
      return bookIds
    }
  }

  /// Applies ComicInfo collection (`SeriesGroup` / `Collections`) and read-list
  /// (`AlternateSeries` / `StoryArc` / `ReadLists`) declarations for one book
  /// inside an existing write transaction. Books arrive in any order, so a numbered
  /// one goes into the gap between known lower and higher numbers; unnumbered members
  /// there keep their relative order and count by their place. Re-importing a member
  /// only updates its stored number, never its position. Returns changed list ids.
  @discardableResult
  func applyLocalComicInfoLists(
    db: Database,
    instanceId: String,
    libraryId: String,
    bookId: String,
    seriesId: String,
    collections: [String],
    readLists: [LocalComicInfoReadListEntry]
  ) throws -> (collectionIds: [String], readListIds: [String]) {
    guard !collections.isEmpty || !readLists.isEmpty else { return ([], []) }
    guard
      let source = try LocalSource.fetchOne(
        db, key: ["instance_id": instanceId, "library_id": libraryId])
    else { return ([], []) }

    let now = Date()
    var changedCollectionIds: [String] = []
    var changedReadListIds: [String] = []

    if source.importComicInfoCollections, !collections.isEmpty {
      var allCollections = try fetchCollections(db: db, instanceId: instanceId)
      for name in collections {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { continue }
        if let index = allCollections.firstIndex(where: {
          $0.name.compare(trimmed, options: .caseInsensitive) == .orderedSame
        }) {
          guard !allCollections[index].seriesIds.contains(seriesId) else { continue }
          allCollections[index].seriesIds.append(seriesId)
          allCollections[index].lastModifiedDate = now
          try save(allCollections[index], db: db)
          changedCollectionIds.append(allCollections[index].collectionId)
        } else {
          let collection = KomgaCollection(
            collectionId: UUID().uuidString,
            instanceId: instanceId,
            name: trimmed,
            ordered: false,
            createdDate: now,
            lastModifiedDate: now,
            filtered: false,
            seriesIds: [seriesId]
          )
          try save(collection, db: db)
          allCollections.append(collection)
          changedCollectionIds.append(collection.collectionId)
        }
      }
      if !changedCollectionIds.isEmpty {
        try refreshLocalSeriesCollectionIds(db: db, instanceId: instanceId, seriesIds: [seriesId])
      }
    }

    if source.importComicInfoReadLists, !readLists.isEmpty {
      var allReadLists = try fetchReadLists(db: db, instanceId: instanceId)
      var membershipChanged = false
      for entry in readLists {
        let trimmed = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { continue }
        let index: Int
        if let existingIndex = allReadLists.firstIndex(where: {
          $0.name.compare(trimmed, options: .caseInsensitive) == .orderedSame
        }) {
          index = existingIndex
        } else {
          var readList = KomgaReadList(
            readListId: UUID().uuidString,
            instanceId: instanceId,
            name: trimmed,
            summary: "",
            ordered: true,
            createdDate: now,
            lastModifiedDate: now,
            filtered: false,
            bookIds: []
          )
          try syncReadListDownloadStatus(db: db, readList: &readList)
          try save(readList, db: db)
          allReadLists.append(readList)
          index = allReadLists.count - 1
          changedReadListIds.append(readList.readListId)
        }

        var numbers = try fetchDeclaredNumbers(db: db, readList: allReadLists[index])
        if allReadLists[index].bookIds.contains(bookId) {
          // In-place refresh: keep the member's position (and any manual order) and
          // only track a changed or removed ComicInfo number.
          guard numbers[bookId] != entry.number else { continue }
          numbers[bookId] = entry.number
          try replaceReadListBookMemberships(db: db, readList: allReadLists[index], declaredNumbers: numbers)
          continue
        }
        let position =
          entry.number.map { Self.insertionPosition(for: $0, in: allReadLists[index].bookIds, numbers: numbers) }
          ?? allReadLists[index].bookIds.endIndex
        allReadLists[index].bookIds.insert(bookId, at: position)
        numbers[bookId] = entry.number
        allReadLists[index].lastModifiedDate = now
        try replaceReadListBookMemberships(db: db, readList: allReadLists[index], declaredNumbers: numbers)
        try syncReadListDownloadStatus(db: db, readList: &allReadLists[index])
        try save(allReadLists[index], db: db)
        changedReadListIds.append(allReadLists[index].readListId)
        membershipChanged = true
      }
      if membershipChanged {
        try refreshLocalBookReadListIds(db: db, instanceId: instanceId, bookIds: [bookId])
      }
    }

    return (changedCollectionIds, changedReadListIds)
  }

  /// Where a book declaring `number` goes: before the first member with a higher
  /// declared number and after the last one with a lower or equal number. Unnumbered
  /// members inside that gap keep their relative order and count by their place.
  nonisolated static func insertionPosition(
    for number: Int,
    in bookIds: [String],
    numbers: [String: Int]
  ) -> Int {
    let upperBound = bookIds.firstIndex { numbers[$0].map { $0 > number } ?? false } ?? bookIds.endIndex
    var lowerBound = 0
    for index in 0..<upperBound where numbers[bookIds[index]].map({ $0 <= number }) == true {
      lowerBound = index + 1
    }
    for index in lowerBound..<upperBound where index + 1 >= number {
      return index
    }
    return upperBound
  }

  private func refreshLocalSeriesCollectionIds(
    db: Database,
    instanceId: String,
    seriesIds: [String]
  ) throws {
    guard !seriesIds.isEmpty else { return }
    let collections = try fetchCollections(db: db, instanceId: instanceId)
    for seriesId in Self.uniquePreservingOrder(seriesIds) {
      guard var series = try fetchSeriesRecord(db: db, id: seriesId, instanceId: instanceId) else {
        continue
      }
      let ids = collections.filter { $0.seriesIds.contains(seriesId) }.map(\.collectionId).sorted()
      guard series.collectionIds != ids else { continue }
      series.collectionIds = ids
      try save(series, db: db)
    }
  }

  private func refreshLocalBookReadListIds(
    db: Database,
    instanceId: String,
    bookIds: [String]
  ) throws {
    guard !bookIds.isEmpty else { return }
    let uniqueBookIds = Self.uniquePreservingOrder(bookIds)
    let memberships = try fetchReadListBookMemberships(
      db: db, instanceId: instanceId, bookIds: uniqueBookIds)
    let readListIdsByBookId = Dictionary(grouping: memberships, by: \.bookId)
    for bookId in uniqueBookIds {
      guard var book = try fetchBookRecord(db: db, id: bookId, instanceId: instanceId) else { continue }
      let ids = Array(Set((readListIdsByBookId[bookId] ?? []).map(\.readListId))).sorted()
      guard book.readListIds != ids else { continue }
      book.readListIds = ids
      try save(book, db: db)
    }
  }

  /// Detaches deleted local books/series from every local collection and read
  /// list so memberships never point at missing rows. Returns touched list ids.
  @discardableResult
  func pruneLocalListMemberships(
    db: Database,
    instanceId: String,
    bookIds: Set<String>,
    seriesIds: Set<String>
  ) throws -> LocalListChanges {
    var changes = LocalListChanges()
    guard instanceId == LocalInstance.instanceId else { return changes }

    if !seriesIds.isEmpty {
      // Only detach series that no longer have any books; pruning one volume
      // must not remove a multi-book series from its collections.
      var orphanedSeriesIds = Set<String>()
      for seriesId in seriesIds {
        let count =
          try KomgaBook
          .filter(Column("instance_id") == instanceId && Column("series_id") == seriesId)
          .fetchCount(db)
        if count == 0 {
          orphanedSeriesIds.insert(seriesId)
        }
      }
      if !orphanedSeriesIds.isEmpty {
        for var collection in try fetchCollections(db: db, instanceId: instanceId) {
          let remaining = collection.seriesIds.filter { !orphanedSeriesIds.contains($0) }
          guard remaining.count != collection.seriesIds.count else { continue }
          collection.seriesIds = remaining
          collection.lastModifiedDate = Date()
          try save(collection, db: db)
          changes.collectionIds.insert(collection.collectionId)
        }
      }
    }

    if !bookIds.isEmpty {
      for var readList in try fetchReadLists(db: db, instanceId: instanceId) {
        let remaining = readList.bookIds.filter { !bookIds.contains($0) }
        guard remaining.count != readList.bookIds.count else { continue }
        let declaredNumbers = try fetchDeclaredNumbers(db: db, readList: readList)
        readList.bookIds = remaining
        readList.lastModifiedDate = Date()
        try replaceReadListBookMemberships(db: db, readList: readList, declaredNumbers: declaredNumbers)
        try syncReadListDownloadStatus(db: db, readList: &readList)
        try save(readList, db: db)
        changes.readListIds.insert(readList.readListId)
      }
    }
    return changes
  }

  nonisolated static func uniquePreservingOrder(_ ids: [String]) -> [String] {
    var seen = Set<String>()
    return ids.filter { !$0.isEmpty && seen.insert($0).inserted }
  }
}
