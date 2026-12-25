import QuilloreCore
import SwiftUI

private struct ReaderSheetTarget: Identifiable {
    let id = UUID()
    let attachmentKey: String
    let fileURL: URL
    let initialPage: Int
}

private struct NoteEditorTarget: Identifiable {
    let id = UUID()
    let noteKey: String?
    let initialMarkdown: String
}

struct PaperDetailView: View {
    @Bindable var model: LibraryModel
    let item: AppLibraryItem

    @State private var loadingPDF = false
    @State private var readerTarget: ReaderSheetTarget?
    @State private var noteEditor: NoteEditorTarget?
    @State private var errorMessage: String?

    private var primaryPDF: AppAttachment? {
        item.attachments.first { $0.contentType.contains("pdf") }
    }

    private var annotations: [StoredAnnotation] {
        guard let pdf = primaryPDF else { return [] }
        return model.cachedAnnotations(attachmentKey: pdf.key)
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(item.title)
                        .font(.title3.bold())
                    if !item.authors.isEmpty {
                        Text(item.authors.joined(separator: ", "))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        if item.year > 0 {
                            Label(String(item.year), systemImage: "calendar")
                        }
                        if !item.venue.isEmpty {
                            Text(item.venue)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    if !item.tags.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(item.tags, id: \.self) { tag in
                                    Text("#\(tag)")
                                        .font(.caption)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(Color.secondary.opacity(0.14))
                                        .clipShape(Capsule())
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 4)

                if let pdf = primaryPDF {
                    Button {
                        Task { await openPDF(pdf, page: pdf.lastReadPage ?? 1) }
                    } label: {
                        HStack {
                            Label(
                                (pdf.localState == "present" || pdf.localState == "dirty") ? "Open PDF" : "Download & Open PDF",
                                systemImage: (pdf.localState == "present" || pdf.localState == "dirty") ? "doc.text.fill" : "icloud.and.arrow.down"
                            )
                            Spacer()
                            if loadingPDF {
                                ProgressView()
                            } else if let p = pdf.lastReadPage, p > 1 {
                                Text("p.\(p)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(loadingPDF)
                }
            }

            if let err = errorMessage {
                Section {
                    Text(err).font(.caption).foregroundStyle(.red)
                }
            }

            if !item.abstract.isEmpty {
                Section("Abstract") {
                    Text(item.abstract)
                        .font(.body)
                }
            }

            Section {
                ForEach(item.notes, id: \.key) { note in
                    Button {
                        noteEditor = NoteEditorTarget(noteKey: note.key, initialMarkdown: note.markdown)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(note.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(note.markdown)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        }
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) {
                            Task {
                                try? await model.deleteNote(noteKey: note.key)
                            }
                        }
                    }
                }
                Button {
                    noteEditor = NoteEditorTarget(noteKey: nil, initialMarkdown: "")
                } label: {
                    Label("New Note", systemImage: "square.and.pencil")
                }
            } header: {
                Text("Notes (\(item.notes.count))")
            }

            if !annotations.isEmpty, let pdf = primaryPDF {
                Section("Highlights & Annotations (\(annotations.count))") {
                    ForEach(annotations, id: \.key) { ann in
                        Button {
                            Task { await openPDF(pdf, page: ann.pageIndex + 1) }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Circle()
                                        .fill(Color(hex: ann.color) ?? .yellow)
                                        .frame(width: 8, height: 8)
                                    Text("Page \(ann.pageIndex + 1)")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                if let text = ann.text, !text.isEmpty {
                                    Text(text)
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                        .lineLimit(3)
                                }
                                if let comment = ann.comment, !comment.isEmpty {
                                    Text(comment)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .swipeActions {
                            Button("Delete", role: .destructive) {
                                Task {
                                    try? await model.deleteAnnotation(key: ann.key, attachmentKey: pdf.key)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Paper")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: primaryPDF?.key) {
            guard let key = primaryPDF?.key else { return }
            await model.loadAnnotations(attachmentKey: key)
        }
        .sheet(item: $readerTarget) { target in
            NavigationStack {
                PDFReaderView(
                    model: model,
                    attachmentKey: target.attachmentKey,
                    parentItemKey: item.key,
                    fileURL: target.fileURL,
                    initialPage: target.initialPage,
                    title: item.title
                )
            }
        }
        .sheet(item: $noteEditor) { target in
            NoteEditorSheet(initialMarkdown: target.initialMarkdown) { markdown in
                try await model.saveNote(itemKey: item.key, noteKey: target.noteKey, markdown: markdown)
            }
        }
    }

    private func openPDF(_ pdf: AppAttachment, page: Int) async {
        loadingPDF = true
        errorMessage = nil
        defer { loadingPDF = false }
        do {
            let url = try await model.materializePDF(attachmentKey: pdf.key)
            readerTarget = ReaderSheetTarget(attachmentKey: pdf.key, fileURL: url, initialPage: max(1, page))
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct NoteEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var markdown: String
    let onSave: (String) async throws -> Void
    @State private var saving = false
    @State private var error: String?

    init(initialMarkdown: String, onSave: @escaping (String) async throws -> Void) {
        _markdown = State(initialValue: initialMarkdown)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            VStack {
                if let error {
                    Text(error).font(.caption).foregroundStyle(.red).padding(.horizontal)
                }
                TextEditor(text: $markdown)
                    .font(.body)
                    .padding(8)
            }
            .navigationTitle("Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") {
                        Task {
                            saving = true
                            defer { saving = false }
                            do {
                                try await onSave(markdown)
                                dismiss()
                            } catch let err {
                                error = err.localizedDescription
                            }
                        }
                    }
                    .disabled(saving)
                }
            }
        }
    }
}

extension Color {
    init?(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xff) / 255.0
        let g = Double((value >> 8) & 0xff) / 255.0
        let b = Double(value & 0xff) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}
