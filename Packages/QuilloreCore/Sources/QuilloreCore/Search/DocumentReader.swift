import Foundation
import PDFKit

public struct PageSelection: Equatable, Sendable {
    public var pages: [Int]

    public init(pages: [Int]) {
        self.pages = pages
    }

    /// Parses `1-3`, `2`, and `1-3,5`. Pages are 1-based.
    public static func parse(_ spec: String) throws -> PageSelection {
        var pages: [Int] = []
        for part in spec.split(separator: ",") {
            let piece = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if piece.isEmpty { continue }
            let bounds = piece.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            if bounds.count == 1 {
                guard let page = Int(bounds[0]), page >= 1 else {
                    throw SearchError.invalidPageRange(spec)
                }
                pages.append(page)
            } else if bounds.count == 2 {
                guard let start = Int(bounds[0]), let end = Int(bounds[1]), start >= 1, end >= start else {
                    throw SearchError.invalidPageRange(spec)
                }
                pages.append(contentsOf: start...end)
            } else {
                throw SearchError.invalidPageRange(spec)
            }
        }
        if pages.isEmpty {
            throw SearchError.invalidPageRange(spec)
        }
        return PageSelection(pages: pages)
    }
}

public struct OutlineEntry: Equatable, Sendable, Codable {
    public var title: String
    public var page: Int?
    public var children: [OutlineEntry]
}

public struct ReadPage: Equatable, Sendable, Codable {
    public var page: Int
    public var text: String
}

public struct ReadDocument: Equatable, Sendable, Codable {
    public var path: String
    public var pages: [ReadPage]
    public var outline: [OutlineEntry]
    public var truncated: Bool
}

public enum DocumentReader {
    public static func read(
        url: URL,
        pages specification: String? = nil,
        maxCharacters: Int = 12_000,
        includeOutline: Bool = false
    ) throws -> ReadDocument {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SearchError.fileNotFound(url.path)
        }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            throw SearchError.fileNotFound(url.path)
        }
        let selection = try specification.map { try PageSelection.parse($0).pages }
        let loaded: LoadedPages
        if isPDF(url) {
            loaded = try readPDF(url, includeOutline: includeOutline)
        } else {
            loaded = try readPlainText(url)
        }
        let chosen = select(loaded.pages, pages: selection, maxCharacters: max(0, maxCharacters))
        return ReadDocument(
            path: url.path,
            pages: chosen.pages,
            outline: includeOutline ? loaded.outline : [],
            truncated: chosen.truncated
        )
    }

    /// Every page of text, with no character cap. Indexing uses this and lets ``Chunker`` trim pages.
    public static func pageTexts(at url: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SearchError.fileNotFound(url.path)
        }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            throw SearchError.fileNotFound(url.path)
        }
        if isPDF(url) {
            return try readPDF(url, includeOutline: false).pages.map(\.text)
        }
        return try readPlainText(url).pages.map(\.text)
    }

    private struct LoadedPages {
        var pages: [(number: Int, text: String)]
        var outline: [OutlineEntry]
    }

    private static func isPDF(_ url: URL) -> Bool {
        if url.pathExtension.lowercased() == "pdf" {
            return true
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let prefix = try? handle.read(upToCount: 5)
        return prefix == Data("%PDF-".utf8)
    }

    private static func readPlainText(_ url: URL) throws -> LoadedPages {
        let raw: String
        do {
            raw = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw SearchError.unreadableDocument(url.path)
        }
        var parts = raw.components(separatedBy: "\u{000C}")
        if parts.count > 1, parts.last?.isEmpty == true {
            parts.removeLast()
        }
        let pages = parts.enumerated().map { offset, text in
            (number: offset + 1, text: text)
        }
        return LoadedPages(pages: pages, outline: [])
    }

    private static func readPDF(_ url: URL, includeOutline: Bool) throws -> LoadedPages {
        guard let document = PDFDocument(url: url) else {
            throw SearchError.unreadableDocument(url.path)
        }
        var pages: [(number: Int, text: String)] = []
        for index in 0..<document.pageCount {
            let text = document.page(at: index)?.string ?? ""
            pages.append((number: index + 1, text: text))
        }
        let outline = includeOutline ? flatten(document.outlineRoot, document: document) : []
        return LoadedPages(pages: pages, outline: outline)
    }

    private static func flatten(_ node: PDFOutline?, document: PDFDocument) -> [OutlineEntry] {
        guard let node else { return [] }
        var entries: [OutlineEntry] = []
        for index in 0..<node.numberOfChildren {
            guard let child = node.child(at: index) else { continue }
            let page: Int?
            if let pdfPage = child.destination?.page {
                let index = document.index(for: pdfPage)
                page = index == NSNotFound ? nil : index + 1
            } else {
                page = nil
            }
            entries.append(OutlineEntry(
                title: child.label ?? "",
                page: page,
                children: flatten(child, document: document)
            ))
        }
        return entries
    }

    private static func select(
        _ pages: [(number: Int, text: String)],
        pages wanted: [Int]?,
        maxCharacters: Int
    ) -> (pages: [ReadPage], truncated: Bool) {
        let filtered: [(number: Int, text: String)]
        if let wanted {
            let allowed = Set(wanted)
            filtered = pages.filter { allowed.contains($0.number) }
        } else {
            filtered = pages
        }
        var kept: [ReadPage] = []
        var used = 0
        var truncated = false
        for page in filtered {
            if used >= maxCharacters {
                truncated = true
                break
            }
            let remaining = maxCharacters - used
            if page.text.count <= remaining {
                kept.append(ReadPage(page: page.number, text: page.text))
                used += page.text.count
            } else {
                let end = page.text.index(page.text.startIndex, offsetBy: remaining)
                kept.append(ReadPage(page: page.number, text: String(page.text[..<end])))
                truncated = true
                break
            }
        }
        return (kept, truncated)
    }
}
