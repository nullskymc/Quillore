import PDFKit
import QuilloreCore
import SwiftUI
import UIKit

private let zoteroPalette: [(name: String, hex: String)] = [
    ("Yellow", "#ffd400"),
    ("Red", "#ff6666"),
    ("Green", "#5fb236"),
    ("Blue", "#2ea8e5"),
    ("Purple", "#a28ae5"),
]

struct PDFReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var model: LibraryModel
    let attachmentKey: String
    let parentItemKey: String
    let fileURL: URL
    let initialPage: Int
    let title: String

    @State private var currentPage: Int
    @State private var totalPages = 1
    @State private var selectedColor = "#ffd400"
    @State private var annotations: [StoredAnnotation] = []
    @State private var pendingSelection: (pageIndex: Int, rects: [[Double]], pageHeight: Double, text: String)?
    @State private var errorMessage: String?

    init(
        model: LibraryModel,
        attachmentKey: String,
        parentItemKey: String,
        fileURL: URL,
        initialPage: Int,
        title: String
    ) {
        self.model = model
        self.attachmentKey = attachmentKey
        self.parentItemKey = parentItemKey
        self.fileURL = fileURL
        self.initialPage = initialPage
        self.title = title
        _currentPage = State(initialValue: initialPage)
    }

    var body: some View {
        VStack(spacing: 0) {
            PDFKitCanvas(
                fileURL: fileURL,
                initialPage: initialPage,
                annotations: annotations,
                onPageChanged: { page, count in
                    currentPage = page
                    totalPages = count
                    model.recordReadingPage(attachmentKey: attachmentKey, page: page, markDirty: false)
                },
                onSelectionChanged: { payload in
                    pendingSelection = payload
                }
            )

            if let sel = pendingSelection {
                HStack(spacing: 12) {
                    ForEach(zoteroPalette, id: \.hex) { swatch in
                        Button {
                            selectedColor = swatch.hex
                            Task {
                                do {
                                    _ = try await model.createHighlight(
                                        attachmentKey: attachmentKey,
                                        parentItemKey: parentItemKey,
                                        pageIndex: sel.pageIndex,
                                        rects: sel.rects,
                                        pageHeight: sel.pageHeight,
                                        text: sel.text,
                                        color: swatch.hex
                                    )
                                    annotations = model.listAnnotations(attachmentKey: attachmentKey)
                                    pendingSelection = nil
                                } catch {
                                    errorMessage = error.localizedDescription
                                }
                            }
                        } label: {
                            Circle()
                                .fill(Color(hex: swatch.hex) ?? .yellow)
                                .frame(width: 26, height: 26)
                                .overlay(Circle().stroke(Color.primary.opacity(0.2), lineWidth: 1))
                        }
                    }
                    Spacer()
                    Button("Cancel") { pendingSelection = nil }
                        .font(.caption)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial)
            }

            if let err = errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(6)
            }
        }
        .navigationTitle("p.\(currentPage)/\(totalPages)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") {
                    model.recordReadingPage(attachmentKey: attachmentKey, page: currentPage, markDirty: true)
                    dismiss()
                }
            }
        }
        .onAppear {
            annotations = model.listAnnotations(attachmentKey: attachmentKey)
        }
    }
}

private struct PDFKitCanvas: UIViewRepresentable {
    let fileURL: URL
    let initialPage: Int
    let annotations: [StoredAnnotation]
    let onPageChanged: (Int, Int) -> Void
    let onSelectionChanged: ((pageIndex: Int, rects: [[Double]], pageHeight: Double, text: String)?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        if let doc = PDFDocument(url: fileURL) {
            view.document = doc
            let targetIndex = max(0, min(initialPage - 1, doc.pageCount - 1))
            if let page = doc.page(at: targetIndex) {
                view.go(to: page)
            }
            DispatchQueue.main.async {
                onPageChanged(targetIndex + 1, doc.pageCount)
            }
        }
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.pageChanged(_:)),
            name: .PDFViewPageChanged,
            object: view
        )
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.selectionChanged(_:)),
            name: .PDFViewSelectionChanged,
            object: view
        )
        context.coordinator.pdfView = view
        context.coordinator.applyAnnotations(annotations)
        return view
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.applyAnnotations(annotations)
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: PDFKitCanvas
        weak var pdfView: PDFView?
        private var overlayIDs: Set<String> = []

        init(_ parent: PDFKitCanvas) {
            self.parent = parent
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        func applyAnnotations(_ list: [StoredAnnotation]) {
            guard let doc = pdfView?.document else { return }
            let incoming = Set(list.map(\.key))
            if incoming == overlayIDs { return }

            for p in 0..<doc.pageCount {
                guard let page = doc.page(at: p) else { continue }
                for existing in page.annotations where existing.userName?.hasPrefix("quillore:") == true {
                    page.removeAnnotation(existing)
                }
            }

            for ann in list {
                guard let page = doc.page(at: ann.pageIndex) else { continue }
                let pageBounds = page.bounds(for: .mediaBox)
                let uiColor = UIColor(Color(hex: ann.color) ?? .yellow).withAlphaComponent(0.35)
                for rect in ann.rects where rect.count >= 4 {
                    let x1 = max(pageBounds.minX, rect[0])
                    let y1 = max(pageBounds.minY, rect[1])
                    let x2 = min(pageBounds.maxX, rect[2])
                    let y2 = min(pageBounds.maxY, rect[3])
                    let box = CGRect(x: x1, y: y1, width: max(1, x2 - x1), height: max(1, y2 - y1))
                    let pdfAnn = PDFAnnotation(bounds: box, forType: .highlight, withProperties: nil)
                    pdfAnn.color = uiColor
                    pdfAnn.userName = "quillore:\(ann.key)"
                    page.addAnnotation(pdfAnn)
                }
            }
            overlayIDs = incoming
        }

        @objc func pageChanged(_ note: Notification) {
            guard let view = pdfView, let doc = view.document, let page = view.currentPage else { return }
            let index = doc.index(for: page)
            parent.onPageChanged(index + 1, doc.pageCount)
        }

        @objc func selectionChanged(_ note: Notification) {
            guard let view = pdfView,
                  let doc = view.document,
                  let sel = view.currentSelection,
                  let text = sel.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty,
                  let firstPage = sel.pages.first else {
                parent.onSelectionChanged(nil)
                return
            }
            let pageIndex = doc.index(for: firstPage)
            let pageBounds = firstPage.bounds(for: .mediaBox)
            let lines = sel.selectionsByLine()
            let rects: [[Double]] = lines.compactMap { line in
                let b = line.bounds(for: firstPage)
                guard b.width > 0, b.height > 0 else { return nil }
                return [Double(b.minX), Double(b.minY), Double(b.maxX), Double(b.maxY)]
            }
            guard !rects.isEmpty else {
                parent.onSelectionChanged(nil)
                return
            }
            parent.onSelectionChanged((pageIndex, rects, Double(pageBounds.height), text))
        }
    }
}
