import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// Sendable transfer box for moving a newly parsed `PDFDocument` from a background task
/// onto `@MainActor` without sharing it concurrently across threads.
public struct SendablePDFDocumentBox: @unchecked Sendable {
    public let document: PDFDocument?

    public init(document: PDFDocument?) {
        self.document = document
    }

    /// Parses a PDF file off the main thread using `Task.detached(priority: .userInitiated)`.
    public static func load(
        url: URL,
        onWorkerStart: (@Sendable () -> Void)? = nil
    ) async -> SendablePDFDocumentBox {
        await Task.detached(priority: .userInitiated) {
            onWorkerStart?()
            if Task.isCancelled {
                return SendablePDFDocumentBox(document: nil)
            }
            return SendablePDFDocumentBox(document: PDFDocument(url: url))
        }.value
    }
}

/// Sequence tokens guarding asynchronous macOS PDF open, search, and auto-crop workflows.
public struct PDFWorkflowGenerations: Equatable, Sendable {
    public private(set) var openGeneration: Int = 0
    public private(set) var findGeneration: Int = 0
    public private(set) var cropGeneration: Int = 0

    public init() {}

    /// Advances `openGeneration` and invalidates any in-flight search and auto-crop work.
    @discardableResult
    public mutating func beginOpen() -> Int {
        openGeneration += 1
        findGeneration += 1
        cropGeneration += 1
        return openGeneration
    }

    /// Invalidates all in-flight open, search, and auto-crop work when closing a document.
    public mutating func invalidateAll() {
        openGeneration += 1
        findGeneration += 1
        cropGeneration += 1
    }

    @discardableResult
    public mutating func beginFind() -> Int {
        findGeneration += 1
        return findGeneration
    }

    public mutating func invalidateFind() {
        findGeneration += 1
    }

    @discardableResult
    public mutating func beginCrop() -> Int {
        cropGeneration += 1
        return cropGeneration
    }

    public mutating func invalidateCrop() {
        cropGeneration += 1
    }

    public func isOpenValid(_ token: Int) -> Bool {
        token == openGeneration
    }

    public func isFindValid(_ token: Int, openToken: Int) -> Bool {
        token == findGeneration && openToken == openGeneration
    }

    public func isCropValid(_ token: Int, openToken: Int) -> Bool {
        token == cropGeneration && openToken == openGeneration
    }
}

/// A single page-local text range belonging to a PDF search match.
public struct PDFSearchSpan: Equatable, Sendable {
    public var pageIndex: Int
    public var location: Int
    public var length: Int
    public var fallbackBounds: CGRect?

    public init(pageIndex: Int, location: Int, length: Int, fallbackBounds: CGRect? = nil) {
        self.pageIndex = pageIndex
        self.location = location
        self.length = length
        self.fallbackBounds = fallbackBounds
    }
}

/// Thread-safe, `Sendable` representation of a PDFKit search hit that can be reconstructed
/// into a `PDFSelection` on the active `PDFDocument` on `@MainActor`.
public struct PDFSearchMatchDescriptor: Equatable, Sendable {
    public var spans: [PDFSearchSpan]

    public init(spans: [PDFSearchSpan]) {
        self.spans = spans
    }

    public var firstPageIndex: Int? {
        spans.first?.pageIndex
    }

    /// Reconstructs a `PDFSelection` belonging to `document`. Must be called on the thread
    /// owning `document` (typically `@MainActor` when `document` is attached to `PDFView`).
    public func materialize(in document: PDFDocument) -> PDFSelection? {
        let combined = PDFSelection(document: document)
        var addedAny = false
        for span in spans {
            guard span.pageIndex >= 0,
                  span.pageIndex < document.pageCount,
                  let page = document.page(at: span.pageIndex) else {
                continue
            }
            if span.length > 0,
               let sel = page.selection(for: NSRange(location: span.location, length: span.length)) {
                combined.add(sel)
                addedAny = true
            } else if let bounds = span.fallbackBounds,
                      let sel = page.selection(for: bounds) {
                combined.add(sel)
                addedAny = true
            }
        }
        return addedAny ? combined : nil
    }
}

/// Dedicated background actor for full-document PDF text search.
///
/// Owns a separate file-backed `PDFDocument` handle so the live `PDFDocument` attached to
/// `PDFView` is never accessed concurrently from background threads.
public actor PDFBackgroundSearchWorker {
    private var cachedPath: String?
    private var cachedFingerprint: String?
    private var cachedDocument: PDFDocument?

    public init() {}

    /// Drops the cached worker `PDFDocument` (e.g., when closing the reader).
    public func invalidate() {
        cachedPath = nil
        cachedFingerprint = nil
        cachedDocument = nil
    }

    /// Searches `fileURL` off the main thread for `query` using case- and diacritic-insensitive
    /// matching, preserving PDFKit's native match ordering. Returns `nil` if cancelled.
    public func search(
        fileURL: URL,
        fingerprint: String,
        query: String,
        onWorkerStart: (@Sendable () -> Void)? = nil
    ) -> [PDFSearchMatchDescriptor]? {
        onWorkerStart?()
        if Task.isCancelled {
            return nil
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return []
        }
        guard let document = workerDocument(for: fileURL, fingerprint: fingerprint) else {
            return []
        }
        if Task.isCancelled {
            return nil
        }

        let options: NSString.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var matches: [PDFSearchMatchDescriptor] = []
        var cursor: PDFSelection?
        var previousDescriptor: PDFSearchMatchDescriptor?

        while !Task.isCancelled {
            guard let next = document.findString(trimmed, fromSelection: cursor, withOptions: options) else {
                break
            }
            if let descriptor = Self.descriptor(for: next, in: document) {
                if descriptor == previousDescriptor {
                    break
                }
                matches.append(descriptor)
                previousDescriptor = descriptor
            }
            cursor = next
        }

        if Task.isCancelled {
            return nil
        }
        return matches
    }

    private func workerDocument(for fileURL: URL, fingerprint: String) -> PDFDocument? {
        let path = fileURL.standardizedFileURL.path
        if cachedPath == path, cachedFingerprint == fingerprint, let existing = cachedDocument {
            return existing
        }
        guard let loaded = PDFDocument(url: fileURL) else {
            cachedPath = nil
            cachedFingerprint = nil
            cachedDocument = nil
            return nil
        }
        cachedPath = path
        cachedFingerprint = fingerprint
        cachedDocument = loaded
        return loaded
    }

    private static func descriptor(for selection: PDFSelection, in document: PDFDocument) -> PDFSearchMatchDescriptor? {
        var spans: [PDFSearchSpan] = []
        for page in selection.pages {
            let pageIndex = document.index(for: page)
            guard pageIndex != NSNotFound, pageIndex >= 0 else { continue }
            let rangeCount = selection.numberOfTextRanges(on: page)
            if rangeCount > 0 {
                for index in 0..<rangeCount {
                    let range = selection.range(at: index, on: page)
                    if range.location != NSNotFound, range.length > 0 {
                        spans.append(PDFSearchSpan(
                            pageIndex: pageIndex,
                            location: range.location,
                            length: range.length
                        ))
                    }
                }
            } else {
                let bounds = selection.bounds(for: page)
                if !bounds.isNull, !bounds.isEmpty {
                    spans.append(PDFSearchSpan(
                        pageIndex: pageIndex,
                        location: 0,
                        length: 0,
                        fallbackBounds: bounds
                    ))
                }
            }
        }
        return spans.isEmpty ? nil : PDFSearchMatchDescriptor(spans: spans)
    }
}

/// Precomputed per-page auto-crop geometry generated off the main thread.
public struct PDFAutoCropPlan: Equatable, Sendable {
    public var normalizedContentBounds: CGRect
    public var originalCropBoxes: [Int: CGRect]
    public var pageCropBoxes: [Int: CGRect]

    public init(
        normalizedContentBounds: CGRect,
        originalCropBoxes: [Int: CGRect],
        pageCropBoxes: [Int: CGRect]
    ) {
        self.normalizedContentBounds = normalizedContentBounds
        self.originalCropBoxes = originalCropBoxes
        self.pageCropBoxes = pageCropBoxes
    }
}

/// Thread-safe auto-crop content bounds detector using CoreGraphics bitmap contexts
/// (never touching `NSGraphicsContext.current` or AppKit views).
public enum PDFAutoCropEngine {
    public static let defaultPageCountLimit = 5
    public static let defaultPadding: CGFloat = 18

    /// Computes a full `PDFAutoCropPlan` off the main thread on a dedicated file-backed `PDFDocument`.
    public static func computeAutoCropPlanAsync(
        fileURL: URL,
        pageCountLimit: Int = defaultPageCountLimit,
        padding: CGFloat = defaultPadding,
        onWorkerStart: (@Sendable () -> Void)? = nil
    ) async -> PDFAutoCropPlan? {
        await Task.detached(priority: .userInitiated) {
            onWorkerStart?()
            guard !Task.isCancelled else { return nil }
            return computeAutoCropPlan(
                fileURL: fileURL,
                pageCountLimit: pageCountLimit,
                padding: padding
            )
        }.value
    }

    /// Opens a dedicated `PDFDocument` for `fileURL` and computes normalized bounds + per-page crop boxes.
    public static func computeAutoCropPlan(
        fileURL: URL,
        pageCountLimit: Int = defaultPageCountLimit,
        padding: CGFloat = defaultPadding
    ) -> PDFAutoCropPlan? {
        guard !Task.isCancelled, let document = PDFDocument(url: fileURL) else {
            return nil
        }
        return computeAutoCropPlan(in: document, pageCountLimit: pageCountLimit, padding: padding)
    }

    public static func computeAutoCropPlan(
        in document: PDFDocument,
        pageCountLimit: Int = defaultPageCountLimit,
        padding: CGFloat = defaultPadding
    ) -> PDFAutoCropPlan? {
        guard !Task.isCancelled,
              let norm = detectContentBounds(in: document, pageCountLimit: pageCountLimit),
              !Task.isCancelled else {
            return nil
        }

        var originalCropBoxes: [Int: CGRect] = [:]
        var pageCropBoxes: [Int: CGRect] = [:]
        originalCropBoxes.reserveCapacity(document.pageCount)
        pageCropBoxes.reserveCapacity(document.pageCount)

        for index in 0..<document.pageCount {
            if Task.isCancelled {
                return nil
            }
            guard let page = document.page(at: index) else { continue }
            let media = page.bounds(for: .mediaBox)
            let base = page.bounds(for: .cropBox)
            originalCropBoxes[index] = base

            let rawX = media.minX + norm.minX * media.width - padding
            let rawY = media.minY + norm.minY * media.height - padding
            let rawW = norm.width * media.width + padding * 2
            let rawH = norm.height * media.height + padding * 2
            let cropped = CGRect(x: rawX, y: rawY, width: rawW, height: rawH).intersection(base)
            if !cropped.isNull, cropped.width >= 80, cropped.height >= 80 {
                pageCropBoxes[index] = cropped
            }
        }

        return PDFAutoCropPlan(
            normalizedContentBounds: norm,
            originalCropBoxes: originalCropBoxes,
            pageCropBoxes: pageCropBoxes
        )
    }

    public static func detectContentBounds(
        fileURL: URL,
        pageCountLimit: Int = defaultPageCountLimit
    ) -> CGRect? {
        guard !Task.isCancelled, let document = PDFDocument(url: fileURL) else {
            return nil
        }
        return detectContentBounds(in: document, pageCountLimit: pageCountLimit)
    }

    public static func detectContentBounds(
        in document: PDFDocument,
        pageCountLimit: Int = defaultPageCountLimit
    ) -> CGRect? {
        let limit = min(document.pageCount, pageCountLimit)
        guard limit > 0 else { return nil }

        var unionNorm: CGRect?
        for pageIndex in 0..<limit {
            if Task.isCancelled {
                return nil
            }
            guard let page = document.page(at: pageIndex) else { continue }
            let media = page.bounds(for: .mediaBox)
            guard media.width > 10, media.height > 10 else { continue }
            let norm = sampleTextLayerBounds(page: page, media: media)
                ?? sampleNormalizedContentBounds(page: page, media: media)
            if let norm {
                unionNorm = unionNorm?.union(norm) ?? norm
            }
        }
        return unionNorm
    }

    public static func sampleTextLayerBounds(page: PDFPage, media: CGRect) -> CGRect? {
        guard let selection = page.selection(for: media) else { return nil }
        let lineRects = selection.selectionsByLine().compactMap { line -> CGRect? in
            let rect = line.bounds(for: page).intersection(media)
            guard !rect.isNull, rect.width > 0.5, rect.height > 0.5 else { return nil }
            let relMinX = (rect.minX - media.minX) / media.width
            let relMaxX = (rect.maxX - media.minX) / media.width
            let relMinY = (rect.minY - media.minY) / media.height
            let relMaxY = (rect.maxY - media.minY) / media.height
            let nearSideEdge = relMaxX <= 0.12 || relMinX >= 0.88
            let aspectRatio = rect.height / max(0.5, rect.width)
            if nearSideEdge && aspectRatio > 4.0 {
                return nil
            }
            let nearTopOrBottom = relMaxY <= 0.05 || relMinY >= 0.95
            let narrowWidth = rect.width < media.width * 0.25
            if nearTopOrBottom && narrowWidth {
                return nil
            }
            return rect
        }
        guard let first = lineRects.first else { return nil }
        let content = lineRects.dropFirst().reduce(first) { $0.union($1) }
        return CGRect(
            x: max(0, (content.minX - media.minX) / media.width),
            y: max(0, (content.minY - media.minY) / media.height),
            width: min(1, content.width / media.width),
            height: min(1, content.height / media.height)
        )
    }

    public static func sampleNormalizedContentBounds(page: PDFPage, media: CGRect) -> CGRect? {
        let scale: CGFloat = 0.5
        let width = max(16, min(600, Int((media.width * scale).rounded())))
        let height = max(16, min(800, Int((media.height * scale).rounded())))
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 255, count: height * bytesPerRow)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        let rendered: Bool = pixels.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress,
                  let cg = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            cg.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            cg.fill(CGRect(x: 0, y: 0, width: width, height: height))
            cg.scaleBy(x: CGFloat(width) / media.width, y: CGFloat(height) / media.height)
            cg.translateBy(x: -media.minX, y: -media.minY)
            page.draw(with: .mediaBox, to: cg)
            return true
        }
        guard rendered else { return nil }

        let threshold: UInt8 = 242
        var minX = width
        var maxX = -1
        var minTopY = height
        var maxTopY = -1

        for row in 0..<height {
            let rowOffset = row * bytesPerRow
            for col in 0..<width {
                let px = rowOffset + col * 4
                let r = pixels[px]
                let g = pixels[px + 1]
                let b = pixels[px + 2]
                if r < threshold || g < threshold || b < threshold {
                    if col < minX { minX = col }
                    if col > maxX { maxX = col }
                    if row < minTopY { minTopY = row }
                    if row > maxTopY { maxTopY = row }
                }
            }
        }

        guard maxX >= minX, maxTopY >= minTopY else { return nil }
        let normMinX = CGFloat(minX) / CGFloat(width)
        let normMaxX = CGFloat(maxX + 1) / CGFloat(width)
        // Bitmap row 0 is top of image; PDF y increases upward.
        let normMinY = CGFloat(height - 1 - maxTopY) / CGFloat(height)
        let normMaxY = CGFloat(height - minTopY) / CGFloat(height)
        return CGRect(
            x: max(0, normMinX),
            y: max(0, normMinY),
            width: min(1, normMaxX - normMinX),
            height: min(1, normMaxY - normMinY)
        )
    }
}

/// Thread-safe CoreGraphics/ImageIO figure PNG renderer and disk cache helper.
public enum PDFFigureRasterizer {
    public static let defaultScale: CGFloat = 2.5
    public static let maxPixelDimension = 4096

    public static func cacheURL(vaultRoot: URL, annotationKey: String) -> URL {
        vaultRoot
            .appendingPathComponent(".quillore", isDirectory: true)
            .appendingPathComponent("cache", isDirectory: true)
            .appendingPathComponent("figures", isDirectory: true)
            .appendingPathComponent("\(annotationKey).png")
    }

    public static func saveCache(data: Data, vaultRoot: URL, annotationKey: String) throws {
        let url = cacheURL(vaultRoot: vaultRoot, annotationKey: annotationKey)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    public static func renderPNG(page: PDFPage, pdfRect: CGRect, scale: CGFloat = defaultScale) -> Data? {
        let media = page.bounds(for: .mediaBox)
        let clipped = pdfRect.intersection(media)
        guard !clipped.isNull, clipped.width >= 2, clipped.height >= 2 else { return nil }

        let pixelWidth = max(4, min(maxPixelDimension, Int((clipped.width * scale).rounded(.up))))
        let pixelHeight = max(4, min(maxPixelDimension, Int((clipped.height * scale).rounded(.up))))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard let cg = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        cg.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        cg.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        cg.scaleBy(x: CGFloat(pixelWidth) / clipped.width, y: CGFloat(pixelHeight) / clipped.height)
        cg.translateBy(x: -clipped.minX, y: -clipped.minY)
        page.draw(with: .mediaBox, to: cg)

        guard let image = cg.makeImage() else { return nil }
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            encoded as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return encoded as Data
    }

    /// Opens a dedicated `PDFDocument` for `fileURL` and rasterizes the requested figure area to PNG.
    public static func renderPNG(
        fileURL: URL,
        pageIndex: Int,
        pdfRect: CGRect,
        scale: CGFloat = defaultScale
    ) -> Data? {
        guard pageIndex >= 0,
              let document = PDFDocument(url: fileURL),
              pageIndex < document.pageCount,
              let page = document.page(at: pageIndex) else {
            return nil
        }
        return renderPNG(page: page, pdfRect: pdfRect, scale: scale)
    }

    /// Rasterizes a PDF area to PNG off the main thread on a dedicated `PDFDocument`.
    public static func renderPNGAsync(
        fileURL: URL,
        pageIndex: Int,
        pdfRect: CGRect,
        scale: CGFloat = defaultScale,
        onWorkerStart: (@Sendable () -> Void)? = nil
    ) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            onWorkerStart?()
            guard !Task.isCancelled else { return nil }
            return renderPNG(fileURL: fileURL, pageIndex: pageIndex, pdfRect: pdfRect, scale: scale)
        }.value
    }

    /// Rasterizes a PDF area to PNG and writes it to `.quillore/cache/figures/<annotationKey>.png`
    /// off the main thread on a dedicated `PDFDocument`.
    public static func renderAndSaveCacheAsync(
        fileURL: URL,
        pageIndex: Int,
        pdfRect: CGRect,
        vaultRoot: URL,
        annotationKey: String,
        scale: CGFloat = defaultScale,
        onWorkerStart: (@Sendable () -> Void)? = nil
    ) async throws -> Data? {
        try await Task.detached(priority: .userInitiated) {
            onWorkerStart?()
            guard !Task.isCancelled else { return nil }
            guard let data = renderPNG(fileURL: fileURL, pageIndex: pageIndex, pdfRect: pdfRect, scale: scale) else {
                return nil
            }
            guard !Task.isCancelled else { return nil }
            try saveCache(data: data, vaultRoot: vaultRoot, annotationKey: annotationKey)
            return data
        }.value
    }
}
