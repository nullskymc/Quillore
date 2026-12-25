import QuilloreCore
import SwiftUI

struct LibraryView: View {
    @Bindable var model: LibraryModel
    @State private var query = ""
    @State private var filter: LibraryFilter = .all
    @State private var selectedCollectionKey: String?
    @State private var showSettings = false

    private var filteredItems: [AppLibraryItem] {
        var result = model.items
        if let colKey = selectedCollectionKey {
            result = result.filter { $0.collectionKeys.contains(colKey) }
        }
        switch filter {
        case .all:
            break
        case .starred:
            result = result.filter { $0.starred }
        case .reading:
            result = result.filter { $0.readStatus == "reading" }
        case .unread:
            result = result.filter { ($0.readStatus ?? "unread") == "unread" }
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, let hitKeys = model.searchHitKeys {
            result = result.filter { hitKeys.contains($0.key) }
        }
        return result
    }

    var body: some View {
        let displayedItems = filteredItems
        NavigationStack {
            List {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(LibraryFilter.allCases) { f in
                                Button {
                                    filter = f
                                } label: {
                                    Text(f.rawValue)
                                        .font(.subheadline.weight(filter == f ? .semibold : .regular))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(filter == f ? Color.accentColor : Color.secondary.opacity(0.14))
                                        .foregroundStyle(filter == f ? .white : .primary)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                            if !model.collections.isEmpty {
                                Divider().frame(height: 20)
                                ForEach(model.collections, id: \.key) { col in
                                    Button {
                                        selectedCollectionKey = selectedCollectionKey == col.key ? nil : col.key
                                    } label: {
                                        Text(col.name)
                                            .font(.subheadline)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 6)
                                            .background(selectedCollectionKey == col.key ? Color.blue.opacity(0.2) : Color.secondary.opacity(0.1))
                                            .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                }

                if let err = model.lastError {
                    Section {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    ForEach(displayedItems, id: \.key) { item in
                        NavigationLink {
                            PaperDetailView(model: model, item: item)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .top) {
                                    Text(item.title)
                                        .font(.headline)
                                        .lineLimit(2)
                                    if item.starred {
                                        Image(systemName: "star.fill")
                                            .font(.caption)
                                            .foregroundStyle(.yellow)
                                    }
                                }
                                if !item.authors.isEmpty {
                                    Text(item.authors.prefix(3).joined(separator: ", "))
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                HStack(spacing: 8) {
                                    if item.year > 0 {
                                        Text(String(item.year))
                                    }
                                    if !item.venue.isEmpty {
                                        Text(item.venue).lineLimit(1)
                                    }
                                    Spacer()
                                    if let pdf = item.attachments.first(where: { $0.contentType.contains("pdf") }) {
                                        Image(systemName: (pdf.localState == "present" || pdf.localState == "dirty") ? "doc.fill" : "icloud.and.arrow.down")
                                            .foregroundStyle((pdf.localState == "present" || pdf.localState == "dirty") ? .blue : .secondary)
                                    }
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                } header: {
                    Text("\(displayedItems.count) Papers · \(model.syncStatusText)")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Quillore")
            .searchable(text: $query, prompt: "Search papers (FTS5)")
            .task(id: query) {
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    model.clearSearch()
                    return
                }
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                await model.updateSearch(query: trimmed)
            }
            .refreshable {
                await model.syncNow()
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await model.syncNow() }
                    } label: {
                        if model.isSyncing {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                    }
                    .disabled(model.isSyncing)
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(model: model)
            }
            .overlay {
                if model.items.isEmpty && !model.isSyncing {
                    ContentUnavailableView {
                        Label("No Papers Yet", systemImage: "books.vertical")
                    } description: {
                        Text("Configure PostgreSQL sync in Settings and pull to refresh.")
                    } actions: {
                        Button("Open Settings") { showSettings = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
    }
}
