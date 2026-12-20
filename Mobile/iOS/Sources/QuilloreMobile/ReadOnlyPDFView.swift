#if os(iOS)
import PDFKit
import SwiftUI

/// Native iOS PDFKit read-only reader with normalized [0,1] annotation highlight overlays.
public struct ReadOnlyPDFView: UIViewRepresentable {
    public let pdfURL: URL
    public let annotations: [MobileAnnotationEntry]

    public init(pdfURL: URL, annotations: [MobileAnnotationEntry]) {
        self.pdfURL = pdfURL
        self.annotations = annotations
    }

    public func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        if let doc = PDFDocument(url: pdfURL) {
            applyReadOnlyHighlights(to: doc)
            view.document = doc
        }
        return view
    }

    public func updateUIView(_ uiView: PDFView, context: Context) {}

    private func applyReadOnlyHighlights(to doc: PDFDocument) {
        for entry in annotations {
            guard let page = doc.page(at: entry.annotation.pageIndex) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            for unit in entry.normalizedUnitRectsTopLeft where unit.count >= 4 {
                let x = unit[0] * bounds.width
                let w = (unit[2] - unit[0]) * bounds.width
                let yTop = unit[1] * bounds.height
                let yBot = unit[3] * bounds.height
                let pdfRect = CGRect(x: x, y: bounds.height - yBot, width: w, height: yBot - yTop)
                let hl = PDFAnnotation(bounds: pdfRect, forType: .highlight, withProperties: nil)
                hl.color = UIColor.systemYellow.withAlphaComponent(0.35)
                page.addAnnotation(hl)
            }
        }
    }
}
#endif
