#if os(macOS)
import Foundation

/// Library entry points used by the `search`, `read`, and `annotate` commands.
public enum QuilloreSearch {
    public static func search(
        query: String,
        in store: LibraryStore,
        embedder: any TextEmbedder,
        mode: SearchMode = .hybrid,
        top: Int = 5,
        collection: String? = nil,
        tag: String? = nil,
        year: String? = nil,
        matrix: VectorMatrix? = nil
    ) throws -> SearchResponse {
        let yearRange = try year.map { try YearRange.parse($0) }
        return try VaultSearch(store: store).search(
            query: query,
            embedder: embedder,
            mode: mode,
            top: top,
            collection: collection,
            tag: tag,
            year: yearRange,
            matrix: matrix
        )
    }

    public static func read(
        url: URL,
        pages: String? = nil,
        maxCharacters: Int = 12_000,
        includeOutline: Bool = false
    ) throws -> ReadDocument {
        try DocumentReader.read(
            url: url,
            pages: pages,
            maxCharacters: maxCharacters,
            includeOutline: includeOutline
        )
    }

    public static func render(
        url: URL,
        pages: String,
        dpi: Int = 150,
        outputDirectory: URL
    ) throws -> RenderDocument {
        try DocumentReader.render(
            url: url,
            pages: pages,
            dpi: dpi,
            outputDirectory: outputDirectory
        )
    }

    public static func appendNote(_ text: String, to noteURL: URL) throws {
        try NoteWriter.append(text: text, to: noteURL)
    }
}
#endif
