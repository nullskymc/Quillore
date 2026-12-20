import SwiftUI

private struct PDFSheetItem: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
}

public struct PaperDetailView: View {
    public let bridge: QuilloreMobileBridge
    public let itemKey: String

    @State private var detail: MobileItemDetail?
    @State private var pdfSheet: PDFSheetItem?

    public init(bridge: QuilloreMobileBridge, itemKey: String) {
        self.bridge = bridge
        self.itemKey = itemKey
    }

    public var body: some View {
        ScrollView {
            if let detail {
                VStack(alignment: .leading, spacing: 16) {
                    Text(detail.item.title)
                        .font(.title2.bold())
                    HStack(spacing: 12) {
                        if let venue = detail.item.venue { Text(venue).foregroundStyle(.secondary) }
                        if let year = detail.item.year { Text(String(year)).foregroundStyle(.secondary) }
                    }
                    Button {
                        if let pdfPath = bridge.fetchPdfBlobPath(itemKey: itemKey) {
                            pdfSheet = PDFSheetItem(url: URL(fileURLWithPath: pdfPath), title: detail.item.title)
                        }
                    } label: {
                        Label("Open PDF (Read-Only)", systemImage: "doc.richtext")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    if !detail.notes.isEmpty {
                        Text("Notes").font(.headline)
                        ForEach(detail.notes) { note in
                            Text(note.markdown)
                                .font(.body)
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }

                    if !detail.annotations.isEmpty {
                        Text("Highlights (\(detail.annotations.count))").font(.headline)
                        ForEach(detail.annotations) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Page \(entry.annotation.pageIndex + 1)")
                                    .font(.caption.bold())
                                    .foregroundStyle(.secondary)
                                if let text = entry.annotation.text, !text.isEmpty {
                                    Text(text).font(.callout)
                                }
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.yellow.opacity(0.18), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .padding()
            } else {
                ProgressView("Loading...")
            }
        }
        .navigationTitle("Paper")
        .onAppear {
            detail = bridge.itemDetail(itemKey: itemKey)
        }
        #if os(iOS)
        .sheet(item: $pdfSheet) { sheet in
            ReadOnlyPDFView(pdfURL: sheet.url, annotations: detail?.annotations ?? [])
        }
        #endif
    }
}
