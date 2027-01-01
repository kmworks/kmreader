//
// LocalPageContent.swift
//
//

import Foundation

/// How a locally readable book serves a single page. PDF books never hand out
/// rendered page files directly; callers go through `DivinaPdfRenderService` so
/// render-stamp validation and on-demand rendering stay in one owner.
nonisolated enum LocalPageContent: Sendable, Equatable {
  case pdf(documentURL: URL)
  case image(URL)
}
