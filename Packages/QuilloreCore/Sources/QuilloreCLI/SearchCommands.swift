import ArgumentParser
import Foundation
import QuilloreCore

extension SearchMode: ExpressibleByArgument {
    public init?(argument: String) {
        self.init(rawValue: argument.lowercased())
    }

    public static var allValueStrings: [String] {
        SearchMode.allCases.map(\.rawValue)
    }
}

private enum SearchCLI {
    static func writeJSON<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    static func fail(_ error: Error) -> ExitCode {
        let message: String
        let code: Int32
        switch error {
        case let SearchError.fileNotFound(path):
            message = "not found: \(path)"
            code = 4
        case SearchError.annotationNotFound(let key):
            message = "annotation not found: \(key)"
            code = 4
        case let SearchError.vaultWriteRefused(path):
            if VaultGuard.isEnabled {
                message = "refusing to write \(path); \(VaultGuard.productionVaultPath) is not a default write target"
            } else {
                message = "refusing to write \(path)"
            }
            code = 1
        case let SearchError.invalidPageRange(spec):
            message = "invalid page range: \(spec)"
            code = 2
        case let SearchError.invalidYearRange(spec):
            message = "invalid year range: \(spec)"
            code = 2
        case SearchError.emptyQuery:
            message = "query must not be empty"
            code = 2
        case let library as LibraryError:
            switch library {
            case .vaultNotFound, .databaseNotFound, .itemNotFound:
                message = library.description
                code = 4
            default:
                message = library.description
                code = library.exitCode
            }
        case let embedder as EmbedderError:
            message = embedder.description
            code = 1
        default:
            message = String(describing: error)
            code = 1
        }
        try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
        return ExitCode(code)
    }

    static func expand(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }
}

private struct UnusedEmbedder: TextEmbedder {
    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        throw EmbedderError.predictionFailed("no embedding model was loaded")
    }
}

struct SearchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "search",
        abstract: "Hybrid ANE and FTS search over the vault library."
    )

    @Argument(help: "Natural-language query.")
    var query: String

    @Option(name: .long, help: "Collection name. Matches that collection and its subcollections.")
    var col: String?

    @Option(name: .long, help: "Tag filter.")
    var tag: String?

    @Option(name: .long, help: "Year or inclusive range, for example 2022-2026.")
    var year: String?

    @Option(name: .long, help: "hybrid, semantic, or lexical.")
    var mode: SearchMode = .hybrid

    @Option(name: .long, help: "Maximum hits.")
    var top: Int = 5

    @Flag(name: .long, help: "Print stable JSON.")
    var json: Bool = false

    @Option(name: .long, help: "Vault root. Defaults to vaultRoot in ~/.config/quillore/config.json.")
    var vault: String?

    @Flag(name: .long, help: "Suppress progress logs.")
    var quiet: Bool = false

    func run() async throws {
        do {
            if top < 1 {
                try? FileHandle.standardError.write(contentsOf: Data("--top must be >= 1\n".utf8))
                throw ExitCode(2)
            }
            if !quiet {
                try? FileHandle.standardError.write(contentsOf: Data("searching \(mode.rawValue)\n".utf8))
            }
            let store = try LibraryCLI.open(vault)
            let chunkCount = try store.database.read { database in
                try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM chunks") ?? 0
            }
            let response: SearchResponse
            if mode == .lexical || chunkCount == 0 {
                response = try QuilloreSearch.search(
                    query: query,
                    in: store,
                    embedder: UnusedEmbedder(),
                    mode: mode,
                    top: top,
                    collection: col,
                    tag: tag,
                    year: year
                )
            } else {
                if !quiet {
                    try? FileHandle.standardError.write(contentsOf: Data("loading embedding model\n".utf8))
                }
                let embedder = try await CoreMLEmbedder.load()
                defer { embedder.release() }
                response = try QuilloreSearch.search(
                    query: query,
                    in: store,
                    embedder: embedder,
                    mode: mode,
                    top: top,
                    collection: col,
                    tag: tag,
                    year: year
                )
            }
            if json {
                let data = try StableJSON.data(from: response.jsonObject(), pretty: true)
                try FileHandle.standardOutput.write(contentsOf: data)
            } else {
                if response.results.isEmpty {
                    print("no hits")
                }
                for hit in response.results {
                    let cite = hit.citeKey.map { " \($0)" } ?? ""
                    let page = hit.pageNum.map(String.init) ?? "-"
                    print(String(format: "%.4f\t%@%@\tp.%@\t%@", hit.score, hit.itemKey, cite, page, hit.title))
                    print(hit.text)
                    print(hit.folderPath)
                }
            }
        } catch let code as ExitCode {
            throw code
        } catch {
            throw SearchCLI.fail(error)
        }
    }
}

struct ReadCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "read",
        abstract: "Read a page range from a library PDF or a local file."
    )

    @Argument(help: "Item id (Zotero key, cite key, or arXiv id) or a local path when it contains /.")
    var id: String

    @Flag(name: .long, help: "Include the PDF outline.")
    var outline: Bool = false

    @Option(name: .long, help: "1-based pages, for example 1-3 or 2,4.")
    var pages: String?

    @Flag(name: .long, help: "Include the annotations sidecar when it exists.")
    var annotations: Bool = false

    @Flag(name: .long, help: "Include the notes sidecar when it exists.")
    var notes: Bool = false

    @Option(name: .customLong("max-chars"), help: "Maximum characters of page text.")
    var maxChars: Int = 12_000

    @Flag(name: .long, help: "Print stable JSON.")
    var json: Bool = false

    @Option(name: .long, help: "Vault root. Defaults to vaultRoot in ~/.config/quillore/config.json.")
    var vault: String?

    @Flag(name: .long, help: "Suppress progress logs.")
    var quiet: Bool = false

    func run() async throws {
        if quiet {
            // Result only.
        }
        do {
            let url: URL
            if id.contains("/") {
                url = SearchCLI.expand(id)
            } else {
                url = try await resolveLibraryPDF()
            }
            try emit(url)
        } catch let code as ExitCode {
            throw code
        } catch {
            throw SearchCLI.fail(error)
        }
    }

    private func resolveLibraryPDF() async throws -> URL {
        let store = try LibraryCLI.open(vault)
        let detail = try store.show(id: id)
        guard let pdf = primaryPDF(in: detail) else {
            throw LibraryError.invalidArgument("No PDF attachment for \(id)")
        }
        if let path = pdf.path {
            let file = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: file.path(percentEncoded: false)), pdf.localState != "missing" {
                return file
            }
        }
        guard let materializer = try await AttachmentMaterializer.make(
            vaultRoot: store.vaultRoot,
            transport: URLSessionHTTPTransport(),
            keychain: QuilloreCredentials.production()
        ) else {
            throw LibraryError.invalidArgument("附件不在本地，且未配置 BlobStore")
        }
        return try await materializer.materialize(attachmentKey: pdf.key, onProgress: nil)
    }

    private func primaryPDF(in detail: ItemDetail) -> AttachmentDetail? {
        let pdfs = detail.attachments.filter { attachment in
            let type = attachment.contentType.lowercased()
            if type == "application/pdf" || type.hasPrefix("application/pdf;") {
                return true
            }
            return attachment.filename.lowercased().hasSuffix(".pdf")
        }
        if let paper = pdfs.first(where: { $0.filename == "paper.pdf" }) {
            return paper
        }
        return pdfs.min { $0.key < $1.key }
    }

    private func emit(_ url: URL) throws {
        let document = try QuilloreSearch.read(
            url: url,
            pages: pages,
            maxCharacters: maxChars,
            includeOutline: outline
        )
        let output = ReadOutput(
            path: document.path,
            pages: document.pages,
            outline: document.outline,
            truncated: document.truncated,
            annotations: annotations ? loadAnnotations(beside: url) : nil,
            notes: notes ? loadNotes(beside: url) : nil
        )
        if json {
            try SearchCLI.writeJSON(output)
        } else {
            print(output.path)
            if outline {
                printOutline(output.outline, indent: 0)
            }
            for page in output.pages {
                print("--- page \(page.page) ---")
                print(page.text)
            }
            if let notes = output.notes {
                print("--- notes ---")
                print(notes)
            }
        }
    }

    private func loadAnnotations(beside url: URL) -> [AnnotationRecord] {
        let sidecar = url.deletingPathExtension().appendingPathExtension("annotations.json")
        guard let data = try? Data(contentsOf: sidecar),
              let records = try? JSONDecoder().decode([AnnotationRecord].self, from: data) else {
            return []
        }
        return records
    }

    private func loadNotes(beside url: URL) -> String {
        let sidecar = url.deletingPathExtension().appendingPathExtension("notes.md")
        return (try? String(contentsOf: sidecar, encoding: .utf8)) ?? ""
    }

    private func printOutline(_ entries: [OutlineEntry], indent: Int) {
        let pad = String(repeating: "  ", count: indent)
        for entry in entries {
            let page = entry.page.map { " (p.\($0))" } ?? ""
            print("\(pad)- \(entry.title)\(page)")
            printOutline(entry.children, indent: indent + 1)
        }
    }
}

private struct ReadOutput: Encodable {
    var path: String
    var pages: [ReadPage]
    var outline: [OutlineEntry]
    var truncated: Bool
    var annotations: [AnnotationRecord]?
    var notes: String?
}

private struct AnnotationRecord: Codable, Equatable {
    var key: String
    var page: Int
    var text: String
    var comment: String?
}

enum AnnotateAction: String, ExpressibleByArgument {
    case list
    case add
    case delete
}

struct AnnotateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "annotate",
        abstract: "List, add, or delete a Zotero-compatible PDF highlight."
    )

    @Argument(help: "Item key, citation key, arXiv id, or PDF attachment key.")
    var id: String

    @Argument(help: "list, add, or delete.")
    var action: AnnotateAction

    @Argument(help: "Annotation key for delete.")
    var annKey: String?

    @Option(name: .long, help: "1-based page number. Required for add.")
    var page: Int?

    @Option(name: .long, help: "Quotation to highlight. Required for add. PDFKit locates it on the page.")
    var text: String?

    @Option(name: .long, help: "Optional comment stored with the highlight.")
    var comment: String?

    @Option(name: .long, help: "Highlight color as #rrggbb. Default #ffd400.")
    var color: String = "#ffd400"

    @Flag(name: .long, help: "Also append the quotation to the item note.")
    var toNote: Bool = false

    @Flag(name: .long, help: "Print stable JSON.")
    var json: Bool = false

    @Option(name: .long, help: "Vault root. Defaults to vaultRoot in ~/.config/quillore/config.json.")
    var vault: String?

    @Flag(name: .long, help: "Suppress progress logs.")
    var quiet: Bool = false

    func run() throws {
        do {
            let store = try LibraryCLI.open(vault)
            let annotations = AnnotationStore(library: store)
            switch action {
            case .list:
                let target = try annotations.resolvePDF(id: id)
                let records = try annotations.list(attachmentKey: target.attachmentKey)
                if json {
                    try LibraryCLI.writeJSONObject(["annotations": records.map(Self.object)])
                } else if records.isEmpty {
                    print("no annotations")
                } else {
                    for record in records {
                        let note = record.comment.map { " \($0)" } ?? ""
                        let quote = record.text ?? ""
                        print("\(record.key)\tp.\(record.pageIndex + 1)\t\(quote)\(note)")
                    }
                }
            case .add:
                guard let page, page >= 1 else {
                    throw AnnotationError.invalid("--page must be >= 1")
                }
                guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw AnnotationError.invalid("--text is required")
                }
                let target = try annotations.resolvePDF(id: id)
                guard let pdf = target.fileURL else {
                    throw AnnotationError.fileMissing(id)
                }
                let located = try AnnotationQuoteLocator.locate(pdfURL: pdf, page: page, quote: text)
                let record = try annotations.create(
                    attachmentKey: target.attachmentKey,
                    type: "highlight",
                    color: color,
                    pageIndex: located.pageIndex,
                    rects: located.rects,
                    text: text,
                    comment: comment,
                    pageLabel: String(page),
                    textOffset: located.textOffset,
                    pageHeight: located.pageHeight
                )
                if toNote {
                    var line = "- p.\(page): \(text)"
                    if let comment, !comment.isEmpty {
                        line += " (\(comment))"
                    }
                    _ = try store.appendNote(id: target.itemKey, text: line)
                    VaultChangeNotifier.shared.vaultDidChange()
                }
                if json {
                    try LibraryCLI.writeJSONObject(Self.object(record))
                } else if !quiet {
                    print(record.key)
                }
            case .delete:
                guard let annKey, !annKey.isEmpty else {
                    throw AnnotationError.notFound("")
                }
                _ = try annotations.resolvePDF(id: id)
                try annotations.delete(key: annKey)
                if json {
                    try LibraryCLI.writeJSONObject(["deleted": annKey])
                } else if !quiet {
                    print(annKey)
                }
            }
        } catch let code as ExitCode {
            throw code
        } catch let error as AnnotationError {
            throw fail(error)
        } catch {
            throw SearchCLI.fail(error)
        }
    }

    private func fail(_ error: AnnotationError) -> ExitCode {
        let code: Int32
        switch error {
        case .invalid, .notPDF:
            code = 2
        case .notFound, .attachmentNotFound, .fileMissing, .quoteNotFound:
            code = 4
        }
        if json {
            let object: [String: Any] = ["error": ["code": Int(code), "message": error.description]]
            if let data = try? StableJSON.data(from: object, pretty: true) {
                try? FileHandle.standardOutput.write(contentsOf: data)
            }
        } else {
            try? FileHandle.standardError.write(contentsOf: Data((error.description + "\n").utf8))
        }
        return ExitCode(code)
    }

    private static func object(_ annotation: StoredAnnotation) -> [String: Any] {
        [
            "attachmentKey": annotation.attachmentKey,
            "color": annotation.color,
            "comment": annotation.comment ?? NSNull(),
            "key": annotation.key,
            "pageIndex": annotation.pageIndex,
            "pageLabel": annotation.pageLabel,
            "rects": annotation.rects,
            "sortIndex": annotation.sortIndex,
            "syncState": annotation.syncState,
            "text": annotation.text ?? NSNull(),
            "type": annotation.type,
            "updatedAt": annotation.updatedAt,
            "version": annotation.version,
        ]
    }
}
