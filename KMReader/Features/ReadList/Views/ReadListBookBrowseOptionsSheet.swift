//
// ReadListBookBrowseOptionsSheet.swift
//
//

import SwiftUI

struct ReadListBookBrowseOptionsSheet: View {
  @Binding var browseOpts: ReadListBookBrowseOptions
  @Environment(\.dismiss) private var dismiss
  @State private var tempOpts: ReadListBookBrowseOptions
  @State private var showSaveFilterSheet = false
  @AppStorage("isOffline") private var isOffline: Bool = false
  let readListId: String?
  let ordered: Bool

  private var availableSortFields: [BookSortField] {
    isOffline ? BookSortField.offlineCases : BookSortField.onlineCases
  }

  init(
    browseOpts: Binding<ReadListBookBrowseOptions>,
    readListId: String? = nil,
    ordered: Bool = true
  ) {
    var initialOpts = browseOpts.wrappedValue
    let availableSortFields =
      AppConfig.isOffline ? BookSortField.offlineCases : BookSortField.onlineCases
    if !availableSortFields.contains(initialOpts.sortField) {
      initialOpts.sortField = .releaseDate
    }
    self._browseOpts = browseOpts
    self._tempOpts = State(initialValue: initialOpts)
    self.readListId = readListId
    self.ordered = ordered
  }

  var body: some View {
    SheetView(
      title: ordered ? String(localized: "Filter") : String(localized: "Filter & Sort"),
      size: .both,
      onReset: resetOptions,
      applyFormStyle: true
    ) {
      Form {
        if !ordered {
          SortOptionView(
            sortField: $tempOpts.sortField,
            sortDirection: $tempOpts.sortDirection,
            sortFields: availableSortFields
          )
        }

        Section(String(localized: "Read Status")) {
          ForEach(ReadStatus.allCases, id: \.self) { filter in
            Button {
              toggleReadStatus(filter)
            } label: {
              HStack {
                Text(filter.displayName)
                Spacer()
                let state = resolveReadStatusState(
                  for: filter,
                  include: tempOpts.includeReadStatuses,
                  exclude: tempOpts.excludeReadStatuses
                )
                Image(systemName: state.iconName)
                  .foregroundStyle(state.color)
                  .animation(.appCurve(), value: state)
              }
            }
          }
        }

        DownloadStatusFilterSection(
          selection: $tempOpts.downloadFilter,
          cases: BrowseDownloadFilter.bookCases
        )

        Section(String(localized: "Flags")) {
          Button {
            tempOpts.oneshotFilter.cycle(to: .yes)
          } label: {
            HStack {
              Text(FilterStrings.oneshot)
              Spacer()
              let state = tempOpts.oneshotFilter.state(for: .yes)
              Image(systemName: state.iconName)
                .foregroundStyle(state.color)
                .animation(.appCurve(), value: state)
            }
          }

          Button {
            tempOpts.deletedFilter.cycle(to: .yes)
          } label: {
            HStack {
              Text(FilterStrings.deleted)
              Spacer()
              let state = tempOpts.deletedFilter.state(for: .yes)
              Image(systemName: state.iconName)
                .foregroundStyle(state.color)
                .animation(.appCurve(), value: state)
            }
          }
        }

        MetadataFilterSection(
          metadataFilter: $tempOpts.metadataFilter,
          readListId: readListId,
          showAuthors: true,
          showTags: true
        )

      }
    } controls: {
      Button {
        withAnimation {
          showSaveFilterSheet = true
        }
      } label: {
        Label(String(localized: "Save Filter"), systemImage: "bookmark")
      }
      Button(action: applyChanges) {
        Label(String(localized: "Done"), systemImage: AppIcon.confirm)
      }
    }
    .sheet(isPresented: $showSaveFilterSheet) {
      SaveFilterSheet(
        filterType: .readListBooks,
        readListOptions: tempOpts
      )
    }
  }

  private func resetOptions() {
    withAnimation {
      tempOpts = ReadListBookBrowseOptions()
    }
  }

  private func applyChanges() {
    if tempOpts != browseOpts {
      browseOpts = tempOpts
    }
    dismiss()
  }

  private func state(for status: ReadStatus) -> TriStateSelection {
    if tempOpts.includeReadStatuses.contains(status) {
      return .include
    }
    if tempOpts.excludeReadStatuses.contains(status) {
      return .exclude
    }
    return .off
  }

  private func toggleReadStatus(_ status: ReadStatus) {
    var include = tempOpts.includeReadStatuses
    var exclude = tempOpts.excludeReadStatuses
    KMReader.applyReadStatusToggle(status, include: &include, exclude: &exclude)
    tempOpts.includeReadStatuses = include
    tempOpts.excludeReadStatuses = exclude
  }
}
