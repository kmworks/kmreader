//
// CollectionDetailContentView.swift
//
//

import SwiftUI

struct CollectionDetailContentView: View {
  let collection: SeriesCollection
  let downloadStatus: SeriesDownloadStatus
  var onDownloadMutationCompleted: (() -> Void)? = nil

  /// Measured width driving the centered/leading header switch. Defaults wide
  /// where the leading layout can engage (iPad, macOS) so the first frame
  /// doesn't flash centered.
  #if os(macOS)
    @State private var contentWidth: CGFloat = .infinity
  #else
    @State private var contentWidth: CGFloat = PlatformHelper.isPad ? .infinity : 0
  #endif

  @AppStorage("currentAccount") private var current: Current = .init()

  private var isNarrowLayout: Bool {
    contentWidth < LayoutConfig.detailWideLayoutMinimumWidth
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      DetailHeroView(
        id: collection.id,
        type: .collection,
        contentBlurRadius: 0
      ) {
        CollectionHeroInfoView(collection: collection)
      }

      DetailActionCard {
        CollectionBookCountView(collection: collection)

        if !current.isLocal,
          current.capabilities.canReadOnline || downloadStatus != .notDownloaded
        {
          CollectionDownloadActionsSection(
            collectionId: collection.id,
            status: downloadStatus,
            onMutationCompleted: onDownloadMutationCompleted
          )
        }
      }
      .frame(maxWidth: 480)
      .frame(maxWidth: .infinity, alignment: isNarrowLayout ? .center : .leading)

      DetailTimestampsView(
        created: collection.createdDate, lastModified: collection.lastModifiedDate
      )
      .frame(maxWidth: .infinity, alignment: isNarrowLayout ? .center : .leading)
    }
    .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { contentWidth = $0 }
    .environment(\.detailHeroCentered, isNarrowLayout)
  }
}
