import SwiftUI

public struct LibraryView: View {
    @State private var bridge: QuilloreMobileBridge?
    @State private var papers: [MobilePaper] = []
    @State private var searchText: String = ""
    @State private var syncStatus: String = "Read-only Vault"

    public init() {}

    public var body: some View {
        NavigationStack {
            List(filteredPapers) { paper in
                NavigationLink(value: paper.key) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(paper.title)
                            .font(.headline)
                            .lineLimit(2)
                        HStack(spacing: 8) {
                            if let venue = paper.venue, !venue.isEmpty {
                                Text(venue).font(.caption).foregroundStyle(.secondary)
                            }
                            if let year = paper.year {
                                Text(String(year)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .navigationTitle("Quillore")
            .searchable(text: $searchText, prompt: "Search papers & notes")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        pullFromRemote()
                    } label: {
                        Label("Sync Pull", systemImage: "arrow.clockwise")
                    }
                }
            }
            .navigationDestination(for: String.self) { key in
                if let bridge {
                    PaperDetailView(bridge: bridge, itemKey: key)
                }
            }
            .safeAreaInset(edge: .bottom) {
                Text(syncStatus)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(6)
            }
            .onAppear(perform: loadVault)
        }
    }

    private var filteredPapers: [MobilePaper] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let bridge else { return papers }
        let hitKeys = Set(bridge.search(query: q, limit: 50).map(\.itemKey))
        return papers.filter { hitKeys.contains($0.key) }
    }

    private func loadVault() {
        guard bridge == nil else { return }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let vaultDir = docs.appendingPathComponent("QuilloreVault").path
        let cacheDir = docs.appendingPathComponent("PdfCache").path
        bridge = QuilloreMobileBridge(vaultPath: vaultDir, cacheDir: cacheDir)
        papers = bridge?.listItems() ?? []
    }

    private func pullFromRemote() {
        guard let bridge else { return }
        let remote = ProcessInfo.processInfo.environment["QUILLORE_REMOTE_BLOB_DIR"] ?? ""
        guard !remote.isEmpty else {
            syncStatus = "Set remote BlobStore to pull"
            return
        }
        if let res = bridge.syncPull(remoteConfigJSON: remote), res.ok {
            papers = bridge.listItems()
            syncStatus = "Pulled \(res.pulledItems ?? 0) items (read-only)"
        } else {
            syncStatus = "Sync pull failed"
        }
    }
}
