#if os(iOS) || os(macOS)
  import PDFKit

  final class ReaderPDFView: PDFView {
    weak var coordinator: PdfDocumentView.Coordinator?

    // PDFKit handles internal links and named page actions outside the scroll
    // lifecycle. Coalesce their synchronous page notifications into one landing.
    override func perform(_ action: PDFAction) {
      guard let coordinator, case .idle = coordinator.positioning,
        action is PDFActionGoTo || action is PDFActionNamed
      else {
        super.perform(action)
        return
      }
      let input = ReaderNavigationAction()
      coordinator.positioning = .applying
      super.perform(action)
      coordinator.positioning = .idle
      coordinator.notifyPositionedPage(from: self, origin: .navigation(input))
    }

    #if os(iOS)
      override func layoutSubviews() {
        super.layoutSubviews()
        coordinator?.position(in: self)
      }
    #else
      override func layout() {
        super.layout()
        coordinator?.position(in: self)
      }
    #endif
  }
#endif
