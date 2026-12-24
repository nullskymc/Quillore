import Foundation
import GRDB
import PDFKit

/// One PDF annotation, stored in `annotations` and pushed as a Zotero `annotation` item.
public struct StoredAnnotation: Codable, Equatable, Sendable {
    public var key: String
    public var attachmentKey: String
    public var parentItemKey: String
    public var type: String
    public var color: String
    public var pageIndex: Int
    public var rects: [[Double]]
    public var text: String?
    public var comment: String?
    public var pageLabel: String
    public var sortIndex: String
    public var version: Int
    public var syncState: String
    public var updatedAt: Int64

    public init(
        key: String,
        attachmentKey: String,
        parentItemKey: String,
        type: String,
        color: String,
        pageIndex: Int,
        rects: [[Double]],
        text: String?,
        comment: String?,
        pageLabel: String,
        sortIndex: String,
        version: Int,
        syncState: String,
        updatedAt: Int64
    ) {
        self.key = key
        self.attachmentKey = attachmentKey
        self.parentItemKey = parentItemKey
        self.type = type
        self.color = color
        self.pageIndex = pageIndex
        self.rects = rects
        self.text = text
        self.comment = comment
        self.pageLabel = pageLabel
        self.sortIndex = sortIndex
        self.version = version
        self.syncState = syncState
        self.updatedAt = updatedAt
    }
}

public struct AnnotationQuoteLocation: Equatable, Sendable {
    public var pageIndex: Int
    public var rects: [[Double]]
    public var textOffset: Int
    public var pageHeight: Double

    public init(pageIndex: Int, rects: [[Double]], textOffset: Int, pageHeight: Double) {
        self.pageIndex = pageIndex
        self.rects = rects
        self.textOffset = textOffset
        self.pageHeight = pageHeight
    }
}

public enum AnnotationError: Error, Equatable, Sendable, CustomStringConvertible {
    case notFound(String)
    case attachmentNotFound(String)
    case notPDF(String)
    case fileMissing(String)
    case quoteNotFound(page: Int, text: String)
    case invalid(String)

    public var description: String {
        switch self {
        case .notFound(let key):
            return "annotation not found: \(key)"
        case .attachmentNotFound(let key):
            return "PDF attachment not found: \(key)"
        case .notPDF(let key):
            return "attachment is not a PDF: \(key)"
        case .fileMissing(let path):
            return "PDF file is missing: \(path)"
        case .quoteNotFound(let page, let text):
            return "quote not found on page \(page): \(text)"
        case .invalid(let message):
            return message
        }
    }
}

/// Zotero `annotationSortIndex`: `PPPPP|OOOOOO|TTTTT`.
///
/// `top` is the distance in PDF points from the top of the page to the top of the
/// annotation, `round(pageHeight - max(y2))`. Rounding matches JavaScript `Math.round`.
public enum AnnotationSortIndex {
    public static func make(pageIndex: Int, textOffset: Int, top: Int) -> String {
        String(
            format: "%05d|%06d|%05d",
            clamp(pageIndex, 0, 99_999),
            clamp(textOffset, 0, 999_999),
            clamp(top, 0, 99_999)
        )
    }

    public static func top(pageHeight: Double, rects: [[Double]]) -> Int {
        let maxY = rects.compactMap { $0.count >= 4 ? $0[3] : nil }.max() ?? 0
        return jsRound(pageHeight - maxY)
    }

    /// Half toward +∞, same as JavaScript `Math.round` (`floor(x + 0.5)`).
    public static func jsRound(_ value: Double) -> Int {
        if value.isNaN || value.isInfinite { return 0 }
        return Int((value + 0.5).rounded(.down))
    }

    private static func clamp(_ value: Int, _ lower: Int, _ upper: Int) -> Int {
        min(upper, max(lower, value))
    }
}

enum AnnotationGeometry {
    static let defaultColor = "#ffd400"
    static let noteSize = 22.0
    static let allowedTypes: Set<String> = ["highlight", "underline", "note", "image"]

    static func normalizeColor(_ raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if trimmed.isEmpty { return defaultColor }
        let hex = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard hex.count == 6, hex.allSatisfy({ $0.isHexDigit }) else { return defaultColor }
        return "#" + hex
    }

    static func isAllowedColor(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let hex = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        return hex.count == 6 && hex.allSatisfy { $0.isHexDigit }
    }

    static func normalizeRects(_ rects: [[Double]], type: String, pageHeight: Double?) -> [[Double]] {
        let cleaned = rects.compactMap { row -> [Double]? in
            guard row.count >= 4 else { return nil }
            var x1 = row[0]
            var y1 = row[1]
            var x2 = row[2]
            var y2 = row[3]
            if x1 > x2 { swap(&x1, &x2) }
            if y1 > y2 { swap(&y1, &y2) }
            guard x2 - x1 > 0, y2 - y1 > 0 else { return nil }
            return [round3(x1), round3(y1), round3(x2), round3(y2)]
        }
        if type == "note", cleaned.isEmpty {
            let top = pageHeight ?? noteSize
            let y2 = round3(top)
            let y1 = round3(max(0, top - noteSize))
            return [[0, y1, noteSize, y2]]
        }
        return cleaned
    }

    static func round3(_ value: Double) -> Double {
        (value * 1000).rounded() / 1000
    }

    static func parsePosition(_ text: String) -> (pageIndex: Int?, rects: [[Double]], pageLabel: String?) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            return (nil, [], nil)
        }
        if let inner = json as? String {
            return parsePosition(inner)
        }
        guard let object = json as? [String: Any] else { return (nil, [], nil) }
        let page = intValue(object["pageIndex"])
        let label = object["pageLabel"] as? String
        let rects = array(object["rects"]).compactMap { row -> [Double]? in
            let numbers = array(row).compactMap(doubleValue)
            guard numbers.count >= 4 else { return nil }
            return [numbers[0], numbers[1], numbers[2], numbers[3]]
        }
        return (page, rects, label)
    }

    static func zoteroPositionObject(pageIndex: Int, rects: [[Double]]) -> [String: Any] {
        ["pageIndex": pageIndex, "rects": rects]
    }

    static func array(_ value: Any?) -> [Any] {
        if let list = value as? [Any] { return list }
        if let list = value as? NSArray { return list.map { $0 } }
        return []
    }

    static func doubleValue(_ value: Any?) -> Double? {
        switch value {
        case let number as Double:
            return number
        case let number as Int:
            return Double(number)
        case let number as NSNumber:
            return number.doubleValue
        default:
            return nil
        }
    }

    static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let number as Int:
            return number
        case let number as NSNumber:
            return number.intValue
        default:
            return nil
        }
    }
}

/// PDFKit quote lookup. Page coordinates are PDF user space (origin at the bottom left).
public enum AnnotationQuoteLocator {
    public static func locate(pdfURL: URL, page pageNumber: Int, quote: String) throws -> AnnotationQuoteLocation {
        let needle = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pageNumber >= 1 else {
            throw AnnotationError.invalid("--page must be >= 1")
        }
        guard !needle.isEmpty else {
            throw AnnotationError.invalid("--text is required")
        }
        guard FileManager.default.fileExists(atPath: pdfURL.path) else {
            throw AnnotationError.fileMissing(pdfURL.path)
        }
        guard let document = PDFDocument(url: pdfURL) else {
            throw AnnotationError.fileMissing(pdfURL.path)
        }
        guard pageNumber <= document.pageCount, let page = document.page(at: pageNumber - 1) else {
            throw AnnotationError.invalid("page \(pageNumber) is outside the PDF")
        }
        let pageText = page.string ?? ""
        let ns = pageText as NSString
        var range = ns.range(of: needle)
        if range.location == NSNotFound {
            range = ns.range(of: needle, options: .caseInsensitive)
        }
        guard range.location != NSNotFound else {
            throw AnnotationError.quoteNotFound(page: pageNumber, text: needle)
        }
        guard let selection = page.selection(for: range) else {
            throw AnnotationError.quoteNotFound(page: pageNumber, text: needle)
        }
        var rects = selection.selectionsByLine().map { line -> [Double] in
            let bounds = line.bounds(for: page)
            return [bounds.minX, bounds.minY, bounds.maxX, bounds.maxY].map(Double.init)
        }
        if rects.isEmpty {
            let bounds = selection.bounds(for: page)
            rects = [[bounds.minX, bounds.minY, bounds.maxX, bounds.maxY].map(Double.init)]
        }
        let normalized = AnnotationGeometry.normalizeRects(rects, type: "highlight", pageHeight: nil)
        guard !normalized.isEmpty else {
            throw AnnotationError.quoteNotFound(page: pageNumber, text: needle)
        }
        let height = Double(page.bounds(for: .mediaBox).height)
        return AnnotationQuoteLocation(
            pageIndex: pageNumber - 1,
            rects: normalized,
            textOffset: range.location,
            pageHeight: height
        )
    }
}

/// Reads and writes `annotations`, enqueues Zotero outbox rows, and refreshes `annotations.json`.
public struct AnnotationStore: Sendable {
    public let library: LibraryStore
    private let notifier: any VaultChangeNotifying

    public init(library: LibraryStore, notifier: (any VaultChangeNotifying)? = nil) {
        self.library = library
        self.notifier = notifier ?? VaultChangeNotifier.shared
    }

    public init(vaultRoot: URL, notifier: (any VaultChangeNotifying)? = nil) throws {
        self.library = try LibraryStore.shared(vaultRoot: vaultRoot)
        self.notifier = notifier ?? VaultChangeNotifier.shared
    }

    public func annotation(key: String) throws -> StoredAnnotation? {
        try library.database.read { db in
            try Self.fetch(db, key: key)
        }
    }

    public func list(attachmentKey: String) throws -> [StoredAnnotation] {
        try library.database.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT zotero_key, attachment_key, parent_item_key, annotation_type, color, page_index,
                       text, comment, position_json, sort_index, version, sync_state, updated_at
                FROM annotations
                WHERE attachment_key = ?
                ORDER BY COALESCE(sort_index, '99999|999999|99999'), page_index, zotero_key
                """,
                arguments: [attachmentKey]
            )
            return rows.map(Self.record(from:))
        }
    }

    public func create(
        attachmentKey: String,
        type: String,
        color: String,
        pageIndex: Int,
        rects: [[Double]],
        text: String?,
        comment: String?,
        pageLabel: String?,
        textOffset: Int = 0,
        pageHeight: Double? = nil
    ) throws -> StoredAnnotation {
        try refuseProduction()
        let kind = type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard AnnotationGeometry.allowedTypes.contains(kind) else {
            throw AnnotationError.invalid("unsupported annotation type \(type)")
        }
        guard pageIndex >= 0 else {
            throw AnnotationError.invalid("pageIndex must be >= 0")
        }
        guard AnnotationGeometry.isAllowedColor(color) || color.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AnnotationError.invalid("color must be a #rrggbb value")
        }
        let tint = AnnotationGeometry.normalizeColor(color)
        let parent = try pdfAttachment(attachmentKey)
        let measuredHeight = pageHeight ?? pageHeightOfAttachment(parent, pageIndex: pageIndex)
        let normalized = AnnotationGeometry.normalizeRects(rects, type: kind, pageHeight: measuredHeight)
        guard !normalized.isEmpty else {
            throw AnnotationError.invalid("annotation rects are empty")
        }
        let label = pageLabel?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? String(pageIndex + 1)
        let top = measuredHeight.map { AnnotationSortIndex.top(pageHeight: $0, rects: normalized) } ?? 0
        let sort = AnnotationSortIndex.make(pageIndex: pageIndex, textOffset: max(0, textOffset), top: top)
        let record = try library.database.write { db -> StoredAnnotation in
            let key = try Self.allocateKey(db)
            let now = Self.now()
            let positionJSON = try Self.positionJSON(pageIndex: pageIndex, rects: normalized, pageLabel: label)
            try db.execute(
                sql: """
                INSERT INTO annotations (
                    zotero_key, attachment_key, parent_item_key, annotation_type, color, page_index,
                    text, comment, position_json, sort_index, version, sync_state, last_synced_json, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 'dirty', NULL, ?)
                """,
                arguments: [
                    key, parent.key, parent.itemKey, kind, tint, pageIndex,
                    text?.nilIfEmpty, comment?.nilIfEmpty, positionJSON, sort, now,
                ]
            )
            let stored = StoredAnnotation(
                key: key,
                attachmentKey: parent.key,
                parentItemKey: parent.itemKey,
                type: kind,
                color: tint,
                pageIndex: pageIndex,
                rects: normalized,
                text: text?.nilIfEmpty,
                comment: comment?.nilIfEmpty,
                pageLabel: label,
                sortIndex: sort,
                version: 0,
                syncState: "dirty",
                updatedAt: now
            )
            let payload = try Self.zoteroPayload(stored)
            try Self.replaceUpsert(db, key: key, payload: payload, now: now)
            try LibraryStore.refreshSearchIndex(db, itemKey: parent.itemKey)
            return stored
        }
        try project(itemKey: record.parentItemKey)
        return record
    }

    public func update(key: String, color: String?, comment: String?) throws -> StoredAnnotation {
        try refuseProduction()
        let record = try library.database.write { db -> StoredAnnotation in
            guard var current = try Self.fetch(db, key: key) else {
                throw AnnotationError.notFound(key)
            }
            let now = Self.now()
            var changed = false
            if let color {
                let trimmed = color.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.isEmpty || AnnotationGeometry.isAllowedColor(trimmed) else {
                    throw AnnotationError.invalid("color must be a #rrggbb value")
                }
                let tint = AnnotationGeometry.normalizeColor(trimmed)
                if tint != current.color {
                    current.color = tint
                    changed = true
                }
            }
            if let comment {
                let next = comment.nilIfEmpty
                if next != current.comment {
                    current.comment = next
                    changed = true
                }
            }
            guard changed else { return current }
            current.syncState = "dirty"
            current.updatedAt = now
            try db.execute(
                sql: "UPDATE annotations SET color = ?, comment = ?, sync_state = 'dirty', updated_at = ? WHERE zotero_key = ?",
                arguments: [current.color, current.comment, now, key]
            )
            let payload = try Self.zoteroPayload(current)
            try Self.replaceUpsert(db, key: key, payload: payload, now: now)
            try LibraryStore.refreshSearchIndex(db, itemKey: current.parentItemKey)
            return current
        }
        try project(itemKey: record.parentItemKey)
        return record
    }

    public func delete(key: String) throws {
        try refuseProduction()
        let parent = try library.database.write { db -> String in
            guard let current = try Self.fetch(db, key: key) else {
                throw AnnotationError.notFound(key)
            }
            let synced = current.version > 0
            try db.execute(
                sql: """
                DELETE FROM sync_outbox
                WHERE entity_type = 'annotation' AND entity_key = ? AND operation = 'upsert'
                  AND (last_error IS NULL OR last_error NOT LIKE 'conflict:%')
                """,
                arguments: [key]
            )
            if synced {
                let payload = try StableJSON.string(from: [
                    "itemType": "annotation",
                    "key": key,
                    "parentItem": current.attachmentKey,
                    "version": current.version,
                ], pretty: false)
                try db.execute(
                    sql: """
                    INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, payload_json, created_at)
                    VALUES ('annotation', ?, 'delete', ?, ?, ?)
                    """,
                    arguments: [key, WriteToken.make(), payload, Self.now()]
                )
            }
            try db.execute(sql: "DELETE FROM annotations WHERE zotero_key = ?", arguments: [key])
            let coverRows = try String.fetchAll(
                db,
                sql: "SELECT zotero_key FROM items WHERE cover_annotation_key = ?",
                arguments: [key]
            )
            if !coverRows.isEmpty {
                try db.execute(
                    sql: "UPDATE items SET cover_annotation_key = NULL WHERE cover_annotation_key = ?",
                    arguments: [key]
                )
                for itemKey in coverRows {
                    if let rawJSON = try String.fetchOne(
                        db,
                        sql: "SELECT raw_zotero_json FROM items WHERE zotero_key = ?",
                        arguments: [itemKey]
                    ) {
                        try LibraryStore.markDirty(db, entityType: "item", entityKey: itemKey, table: "items", payload: rawJSON, now: Self.now())
                    }
                }
            }
            try LibraryStore.refreshSearchIndex(db, itemKey: current.parentItemKey)
            return current.parentItemKey
        }
        try project(itemKey: parent)
    }

    /// Item key or attachment key → the PDF attachment the command should use.
    public func resolvePDF(id: String) throws -> (attachmentKey: String, itemKey: String, fileURL: URL?) {
        if let attachment = try attachment(key: id) {
            guard Self.isPDF(contentType: attachment.contentType, filename: attachment.filename) else {
                throw AnnotationError.notPDF(id)
            }
            return (attachment.key, attachment.itemKey, fileURL(attachment.relPath))
        }
        let itemKey = try library.database.read { db -> String in
            guard let key = try LibraryStore.resolveItemKey(id, db: db) else {
                throw AnnotationError.attachmentNotFound(id)
            }
            return key
        }
        guard let pdf = try primaryPDF(itemKey: itemKey) else {
            throw AnnotationError.attachmentNotFound(id)
        }
        return (pdf.key, pdf.itemKey, fileURL(pdf.relPath))
    }

    private func pdfAttachment(_ key: String) throws -> AttachmentHead {
        guard let attachment = try attachment(key: key) else {
            throw AnnotationError.attachmentNotFound(key)
        }
        guard Self.isPDF(contentType: attachment.contentType, filename: attachment.filename) else {
            throw AnnotationError.notPDF(key)
        }
        return attachment
    }

    private func attachment(key: String) throws -> AttachmentHead? {
        try library.database.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT zotero_key, parent_item_key, filename, content_type, rel_path
                FROM attachments WHERE zotero_key = ?
                """,
                arguments: [key]
            ) else {
                return nil
            }
            return AttachmentHead(row: row)
        }
    }

    private func primaryPDF(itemKey: String) throws -> AttachmentHead? {
        try library.database.read { db in
            let primaryKey: String? = (try db.columns(in: "items").contains(where: { $0.name == "primary_attachment_key" }))
                ? try String.fetchOne(db, sql: "SELECT primary_attachment_key FROM items WHERE zotero_key = ?", arguments: [itemKey])
                : nil
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT zotero_key, parent_item_key, filename, content_type, rel_path
                FROM attachments WHERE parent_item_key = ?
                ORDER BY CASE WHEN zotero_key = ? THEN 0 WHEN filename = 'paper.pdf' THEN 1 ELSE 2 END, zotero_key
                """,
                arguments: [itemKey, primaryKey ?? ""]
            )
            return rows.map(AttachmentHead.init).first {
                Self.isPDF(contentType: $0.contentType, filename: $0.filename)
            }
        }
    }

    private func pageHeightOfAttachment(_ attachment: AttachmentHead, pageIndex: Int) -> Double? {
        guard let url = fileURL(attachment.relPath),
              let document = PDFDocument(url: url),
              pageIndex >= 0, pageIndex < document.pageCount,
              let page = document.page(at: pageIndex) else {
            return nil
        }
        return Double(page.bounds(for: .mediaBox).height)
    }

    private func fileURL(_ relative: String) -> URL? {
        let trimmed = relative.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.hasPrefix("~") else { return nil }
        let url = library.vaultRoot.appendingPathComponent(trimmed)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    private func project(itemKey: String) throws {
        _ = try VaultProjector(vaultRoot: library.vaultRoot).project(
            store: library,
            itemKeys: [itemKey],
            reconcileSymlinks: false
        )
        notifier.vaultDidChange()
    }

    private func refuseProduction() throws {
        if VaultGuard.isProductionVault(url: library.vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
    }

    private static func replaceUpsert(_ db: Database, key: String, payload: String, now: Int64) throws {
        try db.execute(
            sql: """
            DELETE FROM sync_outbox
            WHERE entity_type = 'annotation' AND entity_key = ? AND operation = 'upsert'
              AND (last_error IS NULL OR last_error NOT LIKE 'conflict:%')
            """,
            arguments: [key]
        )
        try LibraryStore.markDirty(
            db,
            entityType: OutboxEntityType.annotation.rawValue,
            entityKey: key,
            table: "annotations",
            payload: payload,
            now: now
        )
    }

    static func zoteroPayload(_ annotation: StoredAnnotation) throws -> String {
        let position = try StableJSON.string(
            from: AnnotationGeometry.zoteroPositionObject(pageIndex: annotation.pageIndex, rects: annotation.rects),
            pretty: false
        )
        var object: [String: Any] = [
            "annotationColor": annotation.color,
            "annotationComment": annotation.comment ?? "",
            "annotationPageLabel": annotation.pageLabel,
            "annotationPosition": position,
            "annotationSortIndex": annotation.sortIndex,
            "annotationType": annotation.type,
            "collections": [String](),
            "dateAdded": iso8601(annotation.updatedAt),
            "dateModified": iso8601(annotation.updatedAt),
            "itemType": "annotation",
            "key": annotation.key,
            "parentItem": annotation.attachmentKey,
            "relations": [String: String](),
            "tags": [[String: Any]](),
            "version": annotation.version,
        ]
        if let text = annotation.text {
            object["annotationText"] = text
        } else {
            object["annotationText"] = ""
        }
        return try StableJSON.string(from: object, pretty: false)
    }

    private static func positionJSON(pageIndex: Int, rects: [[Double]], pageLabel: String) throws -> String {
        var object = AnnotationGeometry.zoteroPositionObject(pageIndex: pageIndex, rects: rects)
        object["pageLabel"] = pageLabel
        return try StableJSON.string(from: object, pretty: false)
    }

    private static func fetch(_ db: Database, key: String) throws -> StoredAnnotation? {
        guard let row = try Row.fetchOne(
            db,
            sql: """
            SELECT zotero_key, attachment_key, parent_item_key, annotation_type, color, page_index,
                   text, comment, position_json, sort_index, version, sync_state, updated_at
            FROM annotations WHERE zotero_key = ?
            """,
            arguments: [key]
        ) else {
            return nil
        }
        return record(from: row)
    }

    private static func record(from row: Row) -> StoredAnnotation {
        let positionText: String = row["position_json"]
        let parsed = AnnotationGeometry.parsePosition(positionText)
        let page: Int = row["page_index"]
        let text: String? = row["text"]
        let comment: String? = row["comment"]
        let sort: String? = row["sort_index"]
        let version: Int = row["version"]
        let updated: Int64 = row["updated_at"]
        let label = parsed.pageLabel?.nilIfEmpty ?? String(page + 1)
        return StoredAnnotation(
            key: row["zotero_key"],
            attachmentKey: row["attachment_key"],
            parentItemKey: row["parent_item_key"],
            type: row["annotation_type"],
            color: row["color"],
            pageIndex: parsed.pageIndex ?? page,
            rects: parsed.rects,
            text: text,
            comment: comment,
            pageLabel: label,
            sortIndex: sort ?? "",
            version: version,
            syncState: row["sync_state"],
            updatedAt: updated
        )
    }

    private static func allocateKey(_ db: Database) throws -> String {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<64 {
            let key = ZoteroKey.generate(using: &generator)
            let used = try Int.fetchOne(
                db,
                sql: """
                SELECT
                    (SELECT COUNT(*) FROM items WHERE zotero_key = ?)
                  + (SELECT COUNT(*) FROM collections WHERE zotero_key = ?)
                  + (SELECT COUNT(*) FROM notes WHERE zotero_key = ?)
                  + (SELECT COUNT(*) FROM attachments WHERE zotero_key = ?)
                  + (SELECT COUNT(*) FROM annotations WHERE zotero_key = ?)
                """,
                arguments: [key, key, key, key, key]
            ) ?? 1
            if used == 0 { return key }
        }
        throw AnnotationError.invalid("could not allocate a Zotero key")
    }

    private static func isPDF(contentType: String, filename: String) -> Bool {
        LibraryStore.isPDF(contentType: contentType, filename: filename)
    }

    private static func now() -> Int64 {
        Int64(Date().timeIntervalSince1970)
    }

    private static func iso8601(_ unix: Int64) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(unix)))
    }

    private struct AttachmentHead {
        var key: String
        var itemKey: String
        var filename: String
        var contentType: String
        var relPath: String

        init(row: Row) {
            key = row["zotero_key"]
            itemKey = row["parent_item_key"]
            filename = row["filename"]
            contentType = row["content_type"]
            relPath = row["rel_path"]
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
