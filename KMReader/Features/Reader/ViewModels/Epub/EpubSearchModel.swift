#if os(iOS) || os(macOS)
  import Foundation

  @MainActor
  @Observable
  final class EpubSearchModel {
    var query = ""
    private(set) var results: [EpubSearchResult] = []
    private(set) var isSearching = false
    private(set) var hasUnavailableChapters = false
    private let service = EpubSearchService()
    private var generation = UUID()

    func search(chapters: [EpubSearchChapter]) async {
      let generation = UUID()
      self.generation = generation
      results = []
      hasUnavailableChapters = false
      let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
      isSearching = !query.isEmpty
      guard !query.isEmpty else { return }
      defer { if self.generation == generation { isSearching = false } }
      do {
        try await Task.sleep(for: .milliseconds(250))
        var pending: [EpubSearchResult] = []
        var lastUpdate = ContinuousClock.now
        for chapter in chapters {
          try Task.checkCancellation()
          do {
            pending += try await service.search(chapter, query: query)
          } catch is CancellationError {
            throw CancellationError()
          } catch {
            guard self.generation == generation, !Task.isCancelled else { return }
            hasUnavailableChapters = true
            AppLogger(.reader).error("EPUB search failed for chapter \(chapter.index): \(error)")
          }
          guard self.generation == generation, !Task.isCancelled else { return }
          if lastUpdate.duration(to: .now) >= .milliseconds(100) {
            results += pending
            pending.removeAll(keepingCapacity: true)
            lastUpdate = .now
          }
        }
        guard self.generation == generation, !Task.isCancelled else { return }
        results += pending
      } catch {}
    }
  }
#endif
