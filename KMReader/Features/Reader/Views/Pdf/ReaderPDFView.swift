#if os(iOS) || os(macOS)
  import PDFKit

  final class ReaderPDFView: PDFView {
    weak var coordinator: PdfDocumentView.Coordinator?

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
