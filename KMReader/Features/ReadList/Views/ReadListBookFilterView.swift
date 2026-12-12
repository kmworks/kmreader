//
// ReadListBookFilterView.swift
//
//

import SwiftUI

struct ReadListBookFilterView: View {
  @Binding var browseOpts: ReadListBookBrowseOptions
  @Binding var showFilterSheet: Bool
  @Binding var showSavedFilters: Bool
  let readListId: String?
  let layoutMode: Binding<BrowseLayoutMode>?
  let ordered: Bool

  init(
    browseOpts: Binding<ReadListBookBrowseOptions>,
    showFilterSheet: Binding<Bool>,
    showSavedFilters: Binding<Bool>,
    readListId: String? = nil,
    layoutMode: Binding<BrowseLayoutMode>? = nil,
    ordered: Bool = true
  ) {
    self._browseOpts = browseOpts
    self._showFilterSheet = showFilterSheet
    self._showSavedFilters = showSavedFilters
    self.readListId = readListId
    self.layoutMode = layoutMode
    self.ordered = ordered
  }

  private var sortLabel: String {
    "\(browseOpts.sortField.displayName) \(browseOpts.sortDirection == .ascending ? "↑" : "↓")"
  }

  var emptyFilter: Bool {
    return browseOpts.includeReadStatuses.isEmpty && browseOpts.excludeReadStatuses.isEmpty
      && browseOpts.downloadFilter == .all
  }

  var body: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 6) {
        if let layoutMode {
          LayoutModeMenu(selection: layoutMode)
        }

        FilterChip(
          label: String(localized: "Presets"),
          systemImage: "bookmark",
          variant: .preset,
          openSheet: $showSavedFilters
        )

        if !ordered {
          FilterChip(
            label: sortLabel,
            systemImage: AppIcon.sort,
            openSheet: $showFilterSheet
          )
        }

        if let label = readStatusLabel() {
          FilterChip(
            label: label,
            systemImage: "eye",
            variant: label.contains("≠") ? .negative : .normal,
            openSheet: $showFilterSheet
          )
        }

        DownloadStatusFilterChip(filter: browseOpts.downloadFilter, openSheet: $showFilterSheet)

        if browseOpts.oneshotFilter.isActive,
          let label = browseOpts.oneshotFilter.displayLabel(using: { _ in FilterStrings.oneshot })
        {
          FilterChip(
            label: label,
            systemImage: ContentIcon.oneshot,
            variant: browseOpts.oneshotFilter.state == .exclude ? .negative : .normal,
            openSheet: $showFilterSheet
          )
        }

        if browseOpts.deletedFilter.isActive,
          let label = browseOpts.deletedFilter.displayLabel(using: { _ in FilterStrings.deleted })
        {
          FilterChip(
            label: label,
            systemImage: AppIcon.delete,
            variant: browseOpts.deletedFilter.state == .exclude ? .negative : .normal,
            openSheet: $showFilterSheet
          )
        }

        if let authors = browseOpts.metadataFilter.authors, !authors.isEmpty {
          let logicSymbol = browseOpts.metadataFilter.authorsLogic == .all ? "∧" : "∨"
          let label = authors.joined(separator: " \(logicSymbol) ")
          FilterChip(
            label: label,
            systemImage: "person",
            openSheet: $showFilterSheet
          )
        }

        if let tags = browseOpts.metadataFilter.tags, !tags.isEmpty {
          let logicSymbol = browseOpts.metadataFilter.tagsLogic == .all ? "∧" : "∨"
          let label = tags.joined(separator: " \(logicSymbol) ")
          FilterChip(
            label: label,
            systemImage: "tag",
            openSheet: $showFilterSheet
          )
        }

        if emptyFilter {
          FilterChip(
            label: String(localized: "Filter"),
            systemImage: AppIcon.filterCircle,
            openSheet: $showFilterSheet
          )
        }
      }
      .padding(4)
    }
    .scrollClipDisabled()
    .sheet(isPresented: $showFilterSheet) {
      ReadListBookBrowseOptionsSheet(
        browseOpts: $browseOpts, readListId: readListId, ordered: ordered)
    }
  }
}

extension ReadListBookFilterView {
  fileprivate func readStatusLabel() -> String? {
    buildReadStatusLabel(
      include: browseOpts.includeReadStatuses,
      exclude: browseOpts.excludeReadStatuses
    )
  }
}
