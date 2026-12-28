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
  let boundSession: BoundReaderSession
  let readerPresentation: ReaderPresentationManager
  let onClose: (() -> Void)?

  @Environment(\.dismiss) private var dismiss

  @AppStorage("useNativePdfReader") private var useNativePdfReader: Bool = true
  @AppStorage("currentAccount") private var current: Current = .init()
  @AppStorage("isOffline") private var isOffline: Bool = false
  @AppStorage("offlineFirstReading") private var offlineFirstReading: Bool = false

  private struct LocalReadability: Equatable {
    let bookId: String
    let instanceId: String
    let isReadable: Bool
  }

  private struct PlatformUnavailable {
    let icon: String
    let title: LocalizedStringKey
    let message: String
  }

  @State private var localReadability: LocalReadability?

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

  private var bookKind: DownloadContentKind {
    book.downloadInfo.kind
  }

  /// True when the account's roles allow opening the reader without first
  /// proving the book is already on device.
  private var hasOnlineReadPermission: Bool {
    let capabilities = current.capabilities
    if requiresDownloadedFile {
      return capabilities.canDownload(bookKind)
    }
    if capabilities.shouldDownloadBeforeReading(
      preferOfflineFirst: offlineFirstReading, kind: bookKind)
    {
      return capabilities.canDownload(bookKind)
    }
    return capabilities.canStreamPages
  }

  private var isBookLocallyReadable: Bool? {
    guard let localReadability,
      localReadability.bookId == book.id,
      localReadability.instanceId == current.instanceId
    else { return nil }
    return localReadability.isReadable
  }

  private var platformUnavailable: PlatformUnavailable? {
    #if os(iOS) || os(macOS)
      return nil
    #else
      switch mediaProfile {
      case .epub where !(book.media.epubDivinaCompatible ?? false):
        return PlatformUnavailable(
          icon: AppIcon.loadError,
          title: "EPUB Reader Not Available",
          message: String(localized: "EPUB reading is only supported on iOS and macOS.")
        )
      case .pdf where useNativePdfReader:
        return PlatformUnavailable(
          icon: "doc.richtext",
          title: "PDF Reader Not Available",
          message: String(localized: "PDF reading is only supported on iOS and macOS.")
        )
      default:
        return nil
      }
    #endif
  }

  private var permissionCheckID: String {
    "\(current.instanceId)|\(book.id)|\(hasOnlineReadPermission)"
  }

  private var denialMessage: String {
    let capabilities = current.capabilities
    guard capabilities.canReadOnline else {
      return String(localized: "error.readingPermissionRequired")
    }
    if requiresDownloadedFile || bookKind != .pages {
      return String(localized: "error.downloadPermissionRequired")
    }
    return String(localized: "error.pageStreamingPermissionRequired")
  }

  var body: some View {
    Group {
      if book.deleted {
        ReaderUnavailableView(
          icon: "trash.circle",
          title: "Book has been deleted",
          onClose: closeReader
        )
      } else if mediaStatus != .ready {
        ReaderUnavailableView(
          icon: mediaStatus.icon,
          title: LocalizedStringKey(mediaStatus.message),
          message: book.media.localizedComment,
          onClose: closeReader
        )
      } else if let unavailable = platformUnavailable {
        ReaderUnavailableView(
          icon: unavailable.icon,
          title: unavailable.title,
          message: unavailable.message,
          onClose: closeReader
        )
      } else if current.instanceId.isEmpty {
        // Mid-switch or logout: keep the session alive so a rollback can restore it.
        ProgressView()
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(PlatformHelper.systemBackgroundColor.readerIgnoresSafeArea())
      } else if boundSession.active == nil {
        // Signed in to a different server or account than the one that opened this book.
        ReaderUnavailableView(
          icon: "person.crop.circle.badge.exclamationmark",
          title: "Reading Not Permitted",
          onClose: closeReader
        )
      } else if current.isLocal || hasOnlineReadPermission || isBookLocallyReadable == true
        || (isOffline && isBookLocallyReadable != false)
      {
        readerContent
      } else if isBookLocallyReadable == false {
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
      }
    }
    .task(id: permissionCheckID) {
      guard !current.isLocal, !hasOnlineReadPermission else { return }
      let instanceId = current.instanceId
      let bookId = book.id
      let readable = await BookContentStore.shared.isLocallyReadable(
        instanceId: instanceId, bookId: bookId)
      guard !Task.isCancelled else { return }
      localReadability = LocalReadability(
        bookId: bookId, instanceId: instanceId, isReadable: readable)
    }
    .environment(\.readerActions, .live(readerPresentation: readerPresentation))
    .keepScreenAwakeWhileReading()
    .overlay(alignment: .bottom) {
      ReaderNotificationOverlay()
    }
  }

  @ViewBuilder
  private var readerContent: some View {
    switch mediaProfile {
    case .divina, .unknown:
      DivinaReaderView(
        sessionID: sessionID,
        book: book,
        incognito: incognito,
        readListContext: readListContext,
        boundSession: boundSession,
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
          boundSession: boundSession,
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
        #endif
      } else {
        DivinaReaderView(
          sessionID: sessionID,
          book: book,
          incognito: incognito,
          readListContext: readListContext,
          boundSession: boundSession,
          readerPresentation: readerPresentation,
          onClose: closeReader
        )
      }
    }
  }
}
