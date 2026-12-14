import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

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

    public init(title: String, page: Int?, children: [OutlineEntry] = []) {
        self.title = title
        self.page = page
        self.children = children
    }
}

public enum OutlineSource: String, Equatable, Sendable, Codable {
    case pdf
    case inferred
    case none
}

public struct ReadPage: Equatable, Sendable, Codable {
    public var page: Int
    public var text: String

    public init(page: Int, text: String) {
        self.page = page
        self.text = text
    }
}

public struct ReadDocument: Equatable, Sendable, Codable {
    public var path: String
    public var pages: [ReadPage]
    public var outline: [OutlineEntry]
    public var outlineSource: OutlineSource?
    public var truncated: Bool

    public init(
        path: String,
        pages: [ReadPage],
        outline: [OutlineEntry],
        outlineSource: OutlineSource? = nil,
        truncated: Bool
    ) {
        self.path = path
        self.pages = pages
        self.outline = outline
        self.outlineSource = outlineSource
        self.truncated = truncated
    }
}

public struct RenderedPage: Equatable, Sendable, Codable {
    public var page: Int
    public var imagePath: String
    public var width: Int
    public var height: Int

    public init(page: Int, imagePath: String, width: Int, height: Int) {
        self.page = page
        self.imagePath = imagePath
        self.width = width
        self.height = height
    }

    enum CodingKeys: String, CodingKey {
        case page
        case imagePath = "image_path"
        case width
        case height
    }
}

public struct RenderDocument: Equatable, Sendable, Codable {
    public var path: String
    public var dpi: Int
    public var pages: [RenderedPage]

    public init(path: String, dpi: Int, pages: [RenderedPage]) {
        self.path = path
        self.dpi = dpi
        self.pages = pages
    }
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
            loaded = try readPDF(url, selectedPages: selection, includeOutline: includeOutline)
        } else {
            loaded = try readPlainText(url)
        }
        let chosen = select(loaded.pages, pages: selection, maxCharacters: max(0, maxCharacters))
        return ReadDocument(
            path: url.path,
            pages: chosen.pages,
            outline: includeOutline ? loaded.outline : [],
            outlineSource: includeOutline ? loaded.outlineSource : nil,
            truncated: chosen.truncated
        )
    }

    /// Renders the requested 1-based PDF pages into PNG images inside `outputDirectory`.
    public static func render(
        url: URL,
        pages specification: String,
        dpi: Int = 150,
        outputDirectory: URL
    ) throws -> RenderDocument {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SearchError.fileNotFound(url.path)
        }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            throw SearchError.fileNotFound(url.path)
        }
        let requestedPages = try PageSelection.parse(specification).pages
        guard isPDF(url), let document = PDFDocument(url: url), document.pageCount > 0 else {
            throw SearchError.unreadableDocument(url.path)
        }

        var orderedUniquePages: [Int] = []
        var seenPages = Set<Int>()
        for pageNumber in requestedPages {
            guard pageNumber >= 1 && pageNumber <= document.pageCount else {
                throw SearchError.invalidPageRange(specification)
            }
            if seenPages.insert(pageNumber).inserted {
                orderedUniquePages.append(pageNumber)
            }
        }

        let clampedDPI = min(300, max(72, dpi))
        let scale = CGFloat(clampedDPI) / 72.0
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        var rendered: [RenderedPage] = []
        rendered.reserveCapacity(orderedUniquePages.count)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        for pageNumber in orderedUniquePages {
            guard let page = document.page(at: pageNumber - 1) else {
                throw SearchError.unreadableDocument(url.path)
            }
            let box = page.bounds(for: .mediaBox)
            let pixelWidth = max(1, Int((box.width * scale).rounded()))
            let pixelHeight = max(1, Int((box.height * scale).rounded()))
            guard let context = CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                throw SearchError.unreadableDocument(url.path)
            }

            context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -box.minX, y: -box.minY)
            page.draw(with: .mediaBox, to: context)

            guard let image = context.makeImage() else {
                throw SearchError.unreadableDocument(url.path)
            }
            let imageURL = outputDirectory.appendingPathComponent("page-\(pageNumber).png")
            guard let destination = CGImageDestinationCreateWithURL(
                imageURL as CFURL,
                UTType.png.identifier as CFString,
                1,
                nil
            ) else {
                throw SearchError.unreadableDocument(url.path)
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else {
                throw SearchError.unreadableDocument(url.path)
            }

            rendered.append(RenderedPage(
                page: pageNumber,
                imagePath: imageURL.path,
                width: pixelWidth,
                height: pixelHeight
            ))
        }

        return RenderDocument(path: url.path, dpi: clampedDPI, pages: rendered)
    }

    /// Extracts outline entries from the PDF bookmark tree, falling back to layout-based
    /// academic heading detection when the PDF contains no outline tree.
    public static func extractOutline(from document: PDFDocument) -> (entries: [OutlineEntry], source: OutlineSource) {
        var visited = Set<ObjectIdentifier>()
        let pdfEntries = flatten(document.outlineRoot, document: document, depth: 0, visited: &visited)
        if !pdfEntries.isEmpty {
            return (pdfEntries, .pdf)
        }
        let inferred = inferOutline(from: document)
        return (inferred, inferred.isEmpty ? .none : .inferred)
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
            return try readPDF(url, selectedPages: nil, includeOutline: false).pages.map(\.text)
        }
        return try readPlainText(url).pages.map(\.text)
    }

    private struct LoadedPages {
        var pages: [(number: Int, text: String)]
        var outline: [OutlineEntry]
        var outlineSource: OutlineSource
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
        return LoadedPages(pages: pages, outline: [], outlineSource: .none)
    }

    private static func readPDF(
        _ url: URL,
        selectedPages: [Int]?,
        includeOutline: Bool
    ) throws -> LoadedPages {
        guard let document = PDFDocument(url: url) else {
            throw SearchError.unreadableDocument(url.path)
        }
        let wantedSet = selectedPages.map(Set.init)
        var pages: [(number: Int, text: String)] = []
        pages.reserveCapacity(wantedSet?.count ?? document.pageCount)
        for index in 0..<document.pageCount {
            let pageNumber = index + 1
            if let wantedSet, !wantedSet.contains(pageNumber) {
                continue
            }
            let text = document.page(at: index).map { extractLayoutText(from: $0) } ?? ""
            pages.append((number: pageNumber, text: text))
        }
        let extractedOutline: (entries: [OutlineEntry], source: OutlineSource)
        if includeOutline {
            extractedOutline = extractOutline(from: document)
        } else {
            extractedOutline = ([], .none)
        }
        return LoadedPages(
            pages: pages,
            outline: extractedOutline.entries,
            outlineSource: extractedOutline.source
        )
    }

    private static func flatten(
        _ node: PDFOutline?,
        document: PDFDocument,
        depth: Int,
        visited: inout Set<ObjectIdentifier>
    ) -> [OutlineEntry] {
        guard let node, depth <= 8 else { return [] }
        var entries: [OutlineEntry] = []
        for index in 0..<node.numberOfChildren {
            guard let child = node.child(at: index) else { continue }
            guard visited.insert(ObjectIdentifier(child)).inserted else { continue }
            let destination = child.destination ?? (child.action as? PDFActionGoTo)?.destination
            let page: Int?
            if let pdfPage = destination?.page {
                let pageIndex = document.index(for: pdfPage)
                page = pageIndex == NSNotFound ? nil : pageIndex + 1
            } else {
                page = nil
            }
            let label = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let children = flatten(child, document: document, depth: depth + 1, visited: &visited)
            if label.isEmpty && page == nil && children.isEmpty {
                continue
            }
            entries.append(OutlineEntry(
                title: label,
                page: page,
                children: children
            ))
        }
        return entries
    }

    // MARK: - Layout-Aware PDF Extraction

    private struct LineFragment {
        var rect: CGRect
        var text: String

        var isVertical: Bool {
            rect.height > rect.width * 2.2 && rect.height > 20 && text.count >= 4
        }
    }

    private enum ColumnSpan {
        case left
        case right
        case full
    }

    /// Reconstructs reading order and horizontal table/equation alignment from PDFKit line geometry.
    /// Avoids `PDFPage.attributedString` because macOS PDFKit logs noisy `attributedStringScaled` messages to stderr.
    static func extractLayoutText(from page: PDFPage) -> String {
        let layout = extractLayout(from: page)
        guard !layout.rows.isEmpty else {
            return cleanRawFallback(page.string ?? "")
        }
        return attachVerticalLabels(layout.rows, labels: layout.verticalLabels).joined(separator: "\n")
    }

    private static func cleanRawFallback(_ raw: String) -> String {
        guard raw.unicodeScalars.contains(where: { $0.value < 0x20 && $0.value != 0x09 && $0.value != 0x0A && $0.value != 0x0D || $0.value == 0x7F || $0.value == 0xFFFD }) else {
            return raw
        }
        return raw
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .compactMap { line -> String? in
                let s = String(line)
                if EmbeddingContract.isGarbledControlText(s) {
                    return nil
                }
                return EmbeddingContract.stripControlCharacters(s)
            }
            .joined(separator: "\n")
    }

    private static func attachVerticalLabels(
        _ rows: [(rect: CGRect, text: String)],
        labels: [LineFragment]
    ) -> [String] {
        guard !labels.isEmpty else { return rows.map(\.text) }
        var used = Set<Int>()
        var lines: [String] = []
        lines.reserveCapacity(rows.count + labels.count)
        for row in rows {
            for (labelIdx, label) in labels.enumerated() where !used.contains(labelIdx) {
                if row.rect.midY <= label.rect.maxY + 4 && row.rect.midY >= label.rect.minY - 4 {
                    lines.append("[\(label.text)]")
                    used.insert(labelIdx)
                }
            }
            lines.append(row.text)
        }
        return lines
    }

    private static func extractLayout(
        from page: PDFPage
    ) -> (rows: [(rect: CGRect, text: String)], verticalLabels: [LineFragment]) {
        let media = page.bounds(for: .mediaBox)
        guard let fullSelection = page.selection(for: media) else {
            return ([], [])
        }
        let rawLines = fullSelection.selectionsByLine()
        guard !rawLines.isEmpty else {
            return ([], [])
        }

        var fragments: [LineFragment] = []
        fragments.reserveCapacity(rawLines.count)
        for lineSelection in rawLines {
            let rawText = lineSelection.string ?? ""
            if EmbeddingContract.isGarbledControlText(rawText) {
                continue
            }
            let cleaned = EmbeddingContract.stripControlCharacters(rawText)
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespaces)
            guard !cleaned.isEmpty else { continue }
            let bounds = lineSelection.bounds(for: page)
            guard bounds.width > 0 || bounds.height > 0 else { continue }
            fragments.append(LineFragment(rect: bounds, text: cleaned))
        }
        guard !fragments.isEmpty else {
            return ([], [])
        }

        let nonVertical = fragments.filter { !$0.isVertical }
        guard !nonVertical.isEmpty else {
            return ([], [])
        }

        // Keep vertical labels inside the main content area (e.g. rotated table group labels),
        // skipping left-margin arXiv stamp lines near media.minX.
        let verticalLabels = fragments
            .filter { $0.isVertical && $0.rect.minX >= media.minX + 45 }
            .sorted { $0.rect.maxY > $1.rect.maxY }

        let midX = media.midX
        let gutterMargin: CGFloat = 12.0

        func classify(_ fragment: LineFragment) -> ColumnSpan {
            if fragment.rect.maxX <= midX + gutterMargin { return .left }
            if fragment.rect.minX >= midX - gutterMargin { return .right }
            return .full
        }

        func isTrulyFullWidth(_ fragment: LineFragment) -> Bool {
            fragment.rect.minX < midX - 15 && fragment.rect.maxX > midX + 15
        }

        func yOverlaps(_ a: CGRect, _ b: CGRect) -> Bool {
            let overlap = min(a.maxY, b.maxY) - max(a.minY, b.minY)
            let minH = max(1, min(a.height, b.height))
            return overlap / minH >= 0.45 || abs(a.midY - b.midY) <= 3.0
        }

        let fullFragments = nonVertical.filter { isTrulyFullWidth($0) }
        var isFullBand = [Bool](repeating: false, count: nonVertical.count)
        for idx in nonVertical.indices {
            if isTrulyFullWidth(nonVertical[idx]) {
                isFullBand[idx] = true
            } else if fullFragments.contains(where: { yOverlaps(nonVertical[idx].rect, $0.rect) }) {
                isFullBand[idx] = true
            }
        }

        let leftCount = nonVertical.indices.filter { !isFullBand[$0] && classify(nonVertical[$0]) == .left }.count
        let rightCount = nonVertical.indices.filter { !isFullBand[$0] && classify(nonVertical[$0]) == .right }.count
        let hasTwoColumns = leftCount >= 5 && rightCount >= 5

        func buildRows(_ items: [LineFragment]) -> [(rect: CGRect, text: String)] {
            guard !items.isEmpty else { return [] }
            let sorted = items.sorted {
                if abs($0.rect.midY - $1.rect.midY) > 2.5 {
                    return $0.rect.midY > $1.rect.midY
                }
                return $0.rect.minX < $1.rect.minX
            }

            struct RowBucket {
                var fragments: [LineFragment]
                var anchorRect: CGRect // tallest fragment defines baseline Y so tiny superscripts don't drift it
                var unionRect: CGRect
            }

            var buckets: [RowBucket] = []
            for item in sorted {
                if var last = buckets.last {
                    let overlap = min(last.anchorRect.maxY, item.rect.maxY) - max(last.anchorRect.minY, item.rect.minY)
                    let minH = max(1, min(last.anchorRect.height, item.rect.height))
                    let midDelta = abs(item.rect.midY - last.anchorRect.midY)
                    if midDelta <= 3.0 || (overlap / minH >= 0.40 && midDelta <= 8.5) {
                        last.fragments.append(item)
                        if item.rect.height > last.anchorRect.height {
                            last.anchorRect = item.rect
                        }
                        last.unionRect = last.unionRect.union(item.rect)
                        buckets[buckets.count - 1] = last
                        continue
                    }
                }
                buckets.append(RowBucket(fragments: [item], anchorRect: item.rect, unionRect: item.rect))
            }

            // Merge isolated tiny superscript/subscript fragments into the neighboring equation row.
            var mergedBuckets: [RowBucket] = []
            var idx = 0
            while idx < buckets.count {
                let current = buckets[idx]
                if current.fragments.count == 1,
                   let solo = current.fragments.first,
                   solo.text.count <= 6,
                   solo.rect.height <= 9.0,
                   idx + 1 < buckets.count {
                    let next = buckets[idx + 1]
                    let verticallyClose = next.anchorRect.maxY >= solo.rect.minY - 3.5 && abs(solo.rect.midY - next.anchorRect.midY) <= 12.0
                    let horizontallyNear = solo.rect.minX >= next.unionRect.minX - 12.0 && solo.rect.maxX <= next.unionRect.maxX + 32.0
                    if verticallyClose && horizontallyNear {
                        var combined = next
                        combined.fragments.append(solo)
                        combined.unionRect = combined.unionRect.union(solo.rect)
                        buckets[idx + 1] = combined
                        idx += 1
                        continue
                    }
                }
                mergedBuckets.append(current)
                idx += 1
            }

            return mergedBuckets.map { bucket in
                let ordered = bucket.fragments.sorted { $0.rect.minX < $1.rect.minX }
                var line = ""
                for (fragIndex, frag) in ordered.enumerated() {
                    if fragIndex == 0 {
                        line = frag.text
                    } else {
                        let prev = ordered[fragIndex - 1]
                        let gap = frag.rect.minX - prev.rect.maxX
                        if gap > 14 {
                            line += "\t" + frag.text
                        } else if gap > 1.5 {
                            line += " " + frag.text
                        } else {
                            let needsSpace = gap > 0.5 && !(line.hasSuffix(" ") || frag.text.hasPrefix(" "))
                            line += (needsSpace ? " " : "") + frag.text
                        }
                    }
                }
                return (bucket.unionRect, line)
            }
        }

        if !hasTwoColumns {
            return (buildRows(nonVertical), verticalLabels)
        }

        let byTop = nonVertical.indices.sorted { nonVertical[$0].rect.midY > nonVertical[$1].rect.midY }
        var outputRows: [(rect: CGRect, text: String)] = []
        var currentModeFull: Bool?
        var bucket: [LineFragment] = []

        func flushBucket(isFull: Bool) {
            guard !bucket.isEmpty else { return }
            if isFull {
                outputRows.append(contentsOf: buildRows(bucket))
            } else {
                let left = bucket.filter { classify($0) == .left }
                let right = bucket.filter { classify($0) == .right }
                outputRows.append(contentsOf: buildRows(left))
                outputRows.append(contentsOf: buildRows(right))
            }
            bucket.removeAll(keepingCapacity: true)
        }

        for idx in byTop {
            let mode = isFullBand[idx]
            if let cur = currentModeFull, cur != mode {
                flushBucket(isFull: cur)
            }
            currentModeFull = mode
            bucket.append(nonVertical[idx])
        }
        if let cur = currentModeFull {
            flushBucket(isFull: cur)
        }

        return (outputRows, verticalLabels)
    }

    // MARK: - Heuristic Outline Fallback

    private struct DetectedHeading {
        var title: String
        var page: Int
        var level: Int
    }

    private final class OutlineNodeBuilder {
        var title: String
        var page: Int
        var level: Int
        var children: [OutlineNodeBuilder] = []

        init(title: String, page: Int, level: Int) {
            self.title = title
            self.page = page
            self.level = level
        }

        func build() -> OutlineEntry {
            OutlineEntry(title: title, page: page, children: children.map { $0.build() })
        }
    }

    private static func inferOutline(from document: PDFDocument) -> [OutlineEntry] {
        guard document.pageCount > 0 else { return [] }

        var pageRows: [[(rect: CGRect, text: String)]] = []
        pageRows.reserveCapacity(document.pageCount)
        var sampleHeights: [CGFloat] = []
        for pageIndex in 0..<document.pageCount {
            guard let page = document.page(at: pageIndex) else {
                pageRows.append([])
                continue
            }
            let rows = extractLayout(from: page).rows
            pageRows.append(rows)
            if pageIndex < 5 {
                for row in rows where row.text.count >= 25 && row.rect.height > 2 {
                    sampleHeights.append(row.rect.height)
                }
            }
        }
        sampleHeights.sort()
        let medianHeight: CGFloat = sampleHeights.isEmpty ? 10.0 : sampleHeights[sampleHeights.count / 2]

        guard let numberedRegex = try? NSRegularExpression(
            pattern: #"^(?:(\d+(?:\.\d+){0,2})\.?|([A-Z](?:\.\d+){1,2})\.?|([A-Z])\.?)\s+([A-Z][^\n]{1,90})$"#
        ),
        let namedRegex = try? NSRegularExpression(
            pattern: #"^(?:Abstract|Introduction|Related\s+Work|Background|Preliminaries|Method(?:ology|s)?|Experiments?|Evaluation|Results?|Discussion|Limitations?|Conclusion(?:s)?|Acknowledgm?ents?|References|Bibliography|Appendix(?:\s+[A-Z0-9](?:[:.\-–—\s].{0,60})?)?)$"#,
            options: .caseInsensitive
        ) else {
            return []
        }

        let mathOrCodeSymbols = CharacterSet(charactersIn: "←⊆⊇∈∉∪∩→\\=≈≤≥;\t")
        var detected: [DetectedHeading] = []
        var inReferences = false
        var seenBodyStart = false
        var seenTopNumbers = Set<Int>()

        for pageIndex in 0..<document.pageCount {
            let rows = pageRows[pageIndex]
            for (idx, row) in rows.enumerated() {
                let raw = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard raw.count >= 3, raw.count <= 95 else { continue }
                if raw.hasSuffix(".") && raw.count > 22 { continue }
                if raw.hasSuffix("-") || raw.hasSuffix(").") { continue }
                if raw.rangeOfCharacter(from: mathOrCodeSymbols) != nil { continue }

                let lower = raw.lowercased()
                if lower.contains("http://") || lower.contains("https://") || lower.contains("**") { continue }
                let blockedPrefixes = ["table ", "figure ", "fig.", "algorithm ", "theorem ", "lemma ", "proposition ", "corollary ", "definition "]
                if blockedPrefixes.contains(where: { lower.hasPrefix($0) }) { continue }

                let bounds = row.rect
                guard bounds.height >= medianHeight * 0.94,
                      bounds.height <= medianHeight * 2.2 else {
                    continue
                }

                var gapAbove: CGFloat = idx == 0 ? 12 : 0
                if idx > 0 {
                    let prev = rows[idx - 1].rect
                    if abs(prev.minX - bounds.minX) < 60, prev.minY > bounds.maxY - 2 {
                        gapAbove = prev.minY - bounds.maxY
                    } else if prev.minY < bounds.minY {
                        // Start of right column
                        gapAbove = 12
                    }
                }

                let nsRange = NSRange(raw.startIndex..<raw.endIndex, in: raw)
                if namedRegex.firstMatch(in: raw, range: nsRange) != nil {
                    if lower == "references" || lower == "bibliography" {
                        inReferences = true
                        seenBodyStart = true
                        detected.append(DetectedHeading(title: raw, page: pageIndex + 1, level: 1))
                        continue
                    }
                    if lower.hasPrefix("appendix") {
                        let proseWords = [" details ", " provides ", " shows ", " presents ", " summarizes ", " contains "]
                        if proseWords.contains(where: { lower.contains($0) }) && bounds.height < medianHeight * 1.02 {
                            continue
                        }
                        inReferences = false
                        seenBodyStart = true
                        detected.append(DetectedHeading(title: raw, page: pageIndex + 1, level: 1))
                        continue
                    }
                    guard !inReferences else { continue }
                    if lower == "abstract" || lower == "introduction" {
                        seenBodyStart = true
                    }
                    let singleWord = !raw.contains(" ")
                    let requiredScale: CGFloat = singleWord ? 1.02 : 0.96
                    if bounds.height >= medianHeight * requiredScale || (idx > 0 && gapAbove >= 6.0) {
                        detected.append(DetectedHeading(title: raw, page: pageIndex + 1, level: 1))
                    }
                    continue
                }

                if let match = numberedRegex.firstMatch(in: raw, range: nsRange) {
                    let digitCount = raw.filter(\.isNumber).count
                    if digitCount > 6 { continue }

                    let isSingleLetter = match.range(at: 3).location != NSNotFound
                    let isDottedLetter = match.range(at: 2).location != NSNotFound
                    let firstToken = raw.split(separator: " ").first.map(String.init) ?? ""
                    let cleanPrefix = firstToken.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    let dotParts = cleanPrefix.split(separator: ".")

                    if isSingleLetter {
                        if !inReferences && bounds.height < medianHeight * 1.05 { continue }
                        if raw.contains(", ") || lower.contains(" et al") ||
                            raw.range(of: #"\b(?:19|20)\d{2}\b"#, options: .regularExpression) != nil {
                            continue
                        }
                        if inReferences { inReferences = false }
                    } else if isDottedLetter {
                        if inReferences { inReferences = false }
                    } else {
                        guard !inReferences else { continue }
                        guard let topNum = Int(dotParts.first ?? ""), topNum >= 1, topNum <= 20 else { continue }
                        if pageIndex == 0 && !seenBodyStart {
                            // Ignore author affiliations like "1 University of ..." before Abstract/Introduction.
                            let titleWords = raw.dropFirst(firstToken.count).trimmingCharacters(in: .whitespaces).lowercased()
                            let startsMain = titleWords.hasPrefix("introduction") || titleWords.hasPrefix("overview") || titleWords.hasPrefix("background")
                            if !startsMain { continue }
                        }
                        // Guard against numbered bullet lists ("1. We propose ..."):
                        // bullet lists have a trailing period on the number, body-sized font, or repeat a seen section number.
                        if dotParts.count == 1 {
                            let hasTrailingDot = firstToken.hasSuffix(".")
                            if hasTrailingDot && bounds.height < medianHeight * 1.04 { continue }
                            if seenTopNumbers.contains(topNum) && bounds.height < medianHeight * 1.04 { continue }
                            seenTopNumbers.insert(topNum)
                        }
                    }

                    let prominent = bounds.height >= medianHeight * 1.04 || gapAbove >= 4.0
                    guard prominent else { continue }

                    seenBodyStart = true
                    let level = min(3, max(1, dotParts.count))
                    detected.append(DetectedHeading(title: raw, page: pageIndex + 1, level: level))
                }
            }
        }

        // Deduplicate consecutive identical entries (e.g., running headers)
        var deduped: [DetectedHeading] = []
        for item in detected {
            if let last = deduped.last, last.title == item.title && abs(last.page - item.page) <= 1 {
                continue
            }
            deduped.append(item)
        }

        // Build hierarchy
        var roots: [OutlineNodeBuilder] = []
        var stack: [OutlineNodeBuilder] = []
        for item in deduped {
            let node = OutlineNodeBuilder(title: item.title, page: item.page, level: item.level)
            while let last = stack.last, last.level >= item.level {
                stack.removeLast()
            }
            if let parent = stack.last {
                parent.children.append(node)
            } else {
                roots.append(node)
            }
            stack.append(node)
        }
        return roots.map { $0.build() }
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
