import Foundation
import QuilloreCore

struct AnnotationCreateRequest: Sendable {
    var attachmentKey: String
    var type: String
    var color: String
    var pageIndex: Int
    var rects: [[Double]]
    var text: String?
    var comment: String?
    var pageLabel: String?
    var textOffset: Int
    var pageHeight: Double?

    init(_ params: [String: Any]) {
        attachmentKey = params["attachmentKey"] as? String ?? ""
        type = (params["type"] as? String) ?? (params["annotationType"] as? String) ?? "highlight"
        color = params["color"] as? String ?? "#ffd400"
        pageIndex = Self.int(params["pageIndex"]) ?? 0
        rects = Self.rects(params["rects"])
        text = Self.optionalText(params["text"])
        comment = Self.optionalText(params["comment"])
        pageLabel = Self.optionalText(params["pageLabel"])
        textOffset = Self.int(params["textOffset"]) ?? 0
        pageHeight = Self.double(params["pageHeight"])
    }

    private static func int(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }

    private static func double(_ value: Any?) -> Double? {
        if value == nil || value is NSNull { return nil }
        if let number = value as? Double { return number }
        if let number = value as? Int { return Double(number) }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.doubleValue }
        if let text = value as? String { return Double(text) }
        return nil
    }

    private static func optionalText(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func rects(_ value: Any?) -> [[Double]] {
        let rows: [Any]
        if let list = value as? [Any] {
            rows = list
        } else if let list = value as? NSArray {
            rows = list.map { $0 }
        } else {
            return []
        }
        return rows.compactMap { row in
            let values: [Any]
            if let list = row as? [Any] {
                values = list
            } else if let list = row as? NSArray {
                values = list.map { $0 }
            } else {
                return nil
            }
            let numbers = values.compactMap { double($0) }
            guard numbers.count >= 4 else { return nil }
            return [numbers[0], numbers[1], numbers[2], numbers[3]]
        }
    }
}

struct AnnotationUpdateRequest: Sendable {
    var key: String
    var color: String?
    var comment: String?

    init(_ params: [String: Any]) {
        key = params["key"] as? String ?? ""
        if params["color"] == nil || params["color"] is NSNull {
            color = nil
        } else {
            color = params["color"] as? String
        }
        if params["comment"] == nil || params["comment"] is NSNull {
            comment = nil
        } else {
            comment = params["comment"] as? String ?? ""
        }
    }
}

private struct AnnotationDTO: Encodable {
    var key: String
    var type: String
    var color: String
    var pageIndex: Int
    var rects: [[Double]]
    var text: String?
    var comment: String?
    var pageLabel: String
    var syncState: String
    var updatedAt: Int64
    var sortIndex: String

    init(_ annotation: StoredAnnotation) {
        key = annotation.key
        type = annotation.type
        color = annotation.color
        pageIndex = annotation.pageIndex
        rects = annotation.rects
        text = annotation.text
        comment = annotation.comment
        pageLabel = annotation.pageLabel
        syncState = annotation.syncState
        updatedAt = annotation.updatedAt
        sortIndex = annotation.sortIndex
    }
}

private struct AnnotationListDTO: Encodable {
    var annotations: [AnnotationDTO]
}

private struct AnnotationDeleteDTO: Encodable {
    var ok: Bool
    var key: String
}

enum AnnotationBridge {
    static func list(attachmentKey: String) -> SettingsReply {
        do {
            let records = try listRecords(attachmentKey: attachmentKey)
            return .success(AnnotationListDTO(annotations: records.map(AnnotationDTO.init)))
        } catch {
            return failure(error)
        }
    }

    static func create(_ request: AnnotationCreateRequest) -> SettingsReply {
        do {
            let created = try createRecord(request)
            return .success(AnnotationDTO(created))
        } catch {
            return failure(error)
        }
    }

    static func update(_ request: AnnotationUpdateRequest) -> SettingsReply {
        do {
            let updated = try updateRecord(request)
            return .success(AnnotationDTO(updated))
        } catch {
            return failure(error)
        }
    }

    static func delete(key: String) -> SettingsReply {
        do {
            try deleteRecord(key: key)
            return .success(AnnotationDeleteDTO(ok: true, key: key))
        } catch {
            return failure(error)
        }
    }

    static func listRecords(attachmentKey: String) throws -> [StoredAnnotation] {
        let store = try open()
        return try store.list(attachmentKey: attachmentKey)
    }

    static func createRecord(_ request: AnnotationCreateRequest) throws -> StoredAnnotation {
        let store = try open()
        return try store.create(
            attachmentKey: request.attachmentKey,
            type: request.type,
            color: request.color,
            pageIndex: request.pageIndex,
            rects: request.rects,
            text: request.text,
            comment: request.comment,
            pageLabel: request.pageLabel,
            textOffset: request.textOffset,
            pageHeight: request.pageHeight
        )
    }

    static func updateRecord(_ request: AnnotationUpdateRequest) throws -> StoredAnnotation {
        let store = try open()
        return try store.update(key: request.key, color: request.color, comment: request.comment)
    }

    static func deleteRecord(key: String) throws {
        let store = try open()
        try store.delete(key: key)
    }

    static func errorMessage(for error: Error) -> String {
        if let localized = error as? LocalizedBridgeError {
            return localized.message
        }
        if let annotationError = error as? AnnotationError {
            return message(annotationError)
        }
        if error is SyncCommandError {
            return "不能写入受保护的文献库"
        }
        return "操作失败"
    }

    private static func open() throws -> AnnotationStore {
        guard let path = QuilloreVaultRoot.currentPath() else {
            throw LocalizedBridgeError(message: "尚未连接文献库", category: "vault")
        }
        return try AnnotationStore(vaultRoot: URL(fileURLWithPath: path, isDirectory: true))
    }

    private static func failure(_ error: Error) -> SettingsReply {
        if let error = error as? AnnotationError {
            return .failure(LocalizedBridgeError(message: message(error), category: category(error)))
        }
        if error is SyncCommandError {
            return .failure(LocalizedBridgeError(message: "不能写入受保护的文献库", category: "unexpected"))
        }
        return .failure(error)
    }

    private static func category(_ error: AnnotationError) -> String {
        switch error {
        case .notFound, .attachmentNotFound, .fileMissing, .quoteNotFound:
            return "notFound"
        case .invalid, .notPDF:
            return "invalidFormat"
        }
    }

    private static func message(_ error: AnnotationError) -> String {
        switch error {
        case .notFound:
            return "找不到这条批注"
        case .attachmentNotFound:
            return "找不到这个 PDF 附件"
        case .notPDF:
            return "只能给 PDF 添加批注"
        case .fileMissing:
            return "PDF 文件不在本地"
        case .quoteNotFound:
            return "这一页找不到这段引文"
        case .invalid(let text):
            return text
        }
    }
}
