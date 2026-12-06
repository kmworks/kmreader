//
// BookReaderView.swift
//
//

import SwiftUI

struct BookReaderView: View {
  let sessionID: UUID
  let book: Book
  let incognito: Bool
  let readListContext: ReaderReadListContext?
  let readerPresentation: ReaderPresentationManager
  let onClose: (() -> Void)?

  @Environment(\.dismiss) private var dismiss

  @AppStorage("useNativePdfReader") private var useNativePdfReader: Bool = true
  @AppStorage("currentAccount") private var current: Current = .init()
  @AppStorage("isOffline") private var isOffline: Bool = false
  @AppStorage("offlineFirstReading") private var offlineFirstReading: Bool = false

  @State private var localReadability: Bool?

  private var mediaProfile: MediaProfile {
    book.media.mediaProfileValue ?? .unknown
  }

  private var mediaStatus: MediaStatus {
    book.media.statusValue
  }

  private var closeReader: () -> Void {
    onClose ?? { dismiss() }
  }

  /// Native EPUB and PDF engines render from a local file and cannot stream.
  private var requiresDownloadedFile: Bool {
    switch mediaProfile {
    case .epub:
      return !(book.media.epubDivinaCompatible ?? false)
    case .pdf:
      return useNativePdfReader
    default:
      return false
    }
  }

  /// True when the account's roles allow opening the reader without first
  /// proving the book is already on device.
  private var hasOnlineReadPermission: Bool {
    let capabilities = current.capabilities
    if requiresDownloadedFile {
      return capabilities.canDownloadOffline
    }
    if capabilities.shouldDownloadBeforeReading(preferOfflineFirst: offlineFirstReading) {
      return capabilities.canDownloadOffline
    }
    return capabilities.canStreamPages
  }

  private var permissionCheckID: String {
    "\(current.instanceId)|\(book.id)|\(hasOnlineReadPermission)"
  }

  private var denialMessage: String {
    if requiresDownloadedFile {
      return String(localized: "error.downloadPermissionRequired")
    }
    return String(localized: "error.readingPermissionRequired")
  }

  var body: some View {
    Group {
      if book.deleted {
        ReaderUnavailableView(
          icon: "trash.circle",
          title: "Book has been deleted",
          onClose: closeReader
        )
      } else if current.isLocal || isOffline || hasOnlineReadPermission || localReadability == true {
        readerContent
      } else if localReadability == false {
        ReaderUnavailableView(
          icon: "lock.circle",
          title: "Reading Not Permitted",
          message: denialMessage,
          onClose: closeReader
        )
      } else {
        ProgressView()
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(PlatformHelper.systemBackgroundColor.readerIgnoresSafeArea())
          .task(id: permissionCheckID) {
            localReadability = nil
            guard !current.isLocal, !isOffline, !hasOnlineReadPermission else { return }
            let readable = await BookContentStore.shared.isLocallyReadable(
              instanceId: current.instanceId, bookId: book.id)
            guard !Task.isCancelled else { return }
            localReadability = readable
          }
      }
    }
    .environment(\.readerActions, .live(readerPresentation: readerPresentation))
    .keepScreenAwakeWhileReading()
    .overlay(alignment: .bottom) {
      ReaderNotificationOverlay()
    }
  }

  @ViewBuilder
  private var readerContent: some View {
    Group {
      switch mediaStatus {
      case .ready:
        switch mediaProfile {
        case .divina, .unknown:
          DivinaReaderView(
            sessionID: sessionID,
            book: book,
            incognito: incognito,
            readListContext: readListContext,
            readerPresentation: readerPresentation,
            onClose: closeReader
          )
        case .epub:
          if book.media.epubDivinaCompatible ?? false {
            DivinaReaderView(
              sessionID: sessionID,
              book: book,
              incognito: incognito,
              readListContext: readListContext,
              readerPresentation: readerPresentation,
              onClose: closeReader
            )
          } else {
            #if os(iOS) || os(macOS)
              EpubReaderView(
                sessionID: sessionID,
                book: book,
                incognito: incognito,
                readListContext: readListContext,
                readerPresentation: readerPresentation,
                onClose: closeReader
              )
            #else
              ReaderUnavailableView(
                icon: AppIcon.loadError,
                title: "EPUB Reader Not Available",
                message: String(
                  localized:
                    "EPUB reading is only supported on iOS and macOS."
                ),
                onClose: closeReader
              )
            #endif
          }
        case .pdf:
          if useNativePdfReader {
            #if os(iOS) || os(macOS)
              PdfReaderView(
                sessionID: sessionID,
                book: book,
                incognito: incognito,
                readerPresentation: readerPresentation,
                onClose: closeReader
              )
            #else
              ReaderUnavailableView(
                icon: "doc.richtext",
                title: "PDF Reader Not Available",
                message: String(
                  localized:
                    "PDF reading is only supported on iOS and macOS."
                ),
                onClose: closeReader
              )
            #endif
          } else {
            DivinaReaderView(
              sessionID: sessionID,
              book: book,
              incognito: incognito,
              readListContext: readListContext,
              readerPresentation: readerPresentation,
              onClose: closeReader
            )
          }
        }
      default:
        ReaderUnavailableView(
          icon: mediaStatus.icon,
          title: LocalizedStringKey(mediaStatus.message),
          message: book.media.localizedComment,
          onClose: closeReader
        )
      }
    }
  }
}
