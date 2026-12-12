//
// LocalComicInfoReadListEntry.swift
//
//

import Foundation

/// A read-list membership declared in `ComicInfo.xml`, with an optional
/// 1-based position (`StoryArcNumber` / `AlternateNumber`).
nonisolated struct LocalComicInfoReadListEntry: Equatable, Sendable {
  let name: String
  let number: Int?
}
