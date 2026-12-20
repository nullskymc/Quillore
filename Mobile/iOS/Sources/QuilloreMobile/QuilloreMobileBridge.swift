import CQuilloreMobile
import Foundation

public struct MobilePaper: Identifiable, Codable, Hashable, Sendable {
    public let key: String
    public let itemType: String
    public let title: String
    public let year: Int?
    public let venue: String?
    public let tags: [String]
    public var id: String { key }
}

public struct MobileNote: Identifiable, Codable, Hashable, Sendable {
    public let key: String
    public let title: String?
    public let markdown: String
    public var id: String { key }
}

public struct MobileAnnotationRecord: Codable, Hashable, Sendable {
    public let key: String
    public let annotationType: String
    public let color: String
    public let pageIndex: Int
    public let text: String?
    public let comment: String?
}

public struct MobileAnnotationEntry: Identifiable, Codable, Hashable, Sendable {
    public let annotation: MobileAnnotationRecord
    public let normalizedUnitRectsTopLeft: [[Double]]
    public var id: String { annotation.key }
}

public struct MobileItemDetail: Codable, Sendable {
    public let ok: Bool
    public let item: MobilePaper
    public let notes: [MobileNote]
    public let annotations: [MobileAnnotationEntry]
}

public struct MobileSearchHit: Identifiable, Codable, Hashable, Sendable {
    public let itemKey: String
    public let title: String
    public let year: Int?
    public let venue: String?
    public let bm25Score: Double
    public var id: String { itemKey }
}

public struct MobileSyncResult: Codable, Sendable {
    public let ok: Bool
    public let readOnly: Bool?
    public let pulledCollections: Int?
    public let pulledItems: Int?
    public let pulledNotes: Int?
    public let error: String?
}

/// Safe Swift wrapper around `quillore-mobile-ffi` C-ABI (read-only mobile reader).
public final class QuilloreMobileBridge: @unchecked Sendable {
    private var handle: OpaquePointer?

    public init?(vaultPath: String, cacheDir: String) {
        self.handle = vaultPath.withCString { vPtr in
            cacheDir.withCString { cPtr in
                quillore_mobile_open_readonly(vPtr, cPtr)
            }
        }
        if self.handle == nil {
            return nil
        }
    }

    deinit {
        if let handle {
            quillore_mobile_close(handle)
        }
    }

    private func decodeAndFree<T: Decodable>(_ ptr: UnsafeMutablePointer<CChar>?, as type: T.Type) -> T? {
        guard let ptr else { return nil }
        defer { quillore_mobile_free_string(ptr) }
        let json = String(cString: ptr)
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    public func syncPull(remoteConfigJSON: String) -> MobileSyncResult? {
        guard let handle else { return nil }
        let ptr = remoteConfigJSON.withCString { quillore_mobile_sync_pull(handle, $0) }
        return decodeAndFree(ptr, as: MobileSyncResult.self)
    }

    public func listItems(queryJSON: String = "{}") -> [MobilePaper] {
        guard let handle else { return [] }
        struct Resp: Decodable { let ok: Bool; let items: [MobilePaper]? }
        let ptr = queryJSON.withCString { quillore_mobile_list_items(handle, $0) }
        return decodeAndFree(ptr, as: Resp.self)?.items ?? []
    }

    public func search(query: String, limit: UInt32 = 30) -> [MobileSearchHit] {
        guard let handle else { return [] }
        struct Resp: Decodable { let ok: Bool; let hits: [MobileSearchHit]? }
        let ptr = query.withCString { quillore_mobile_search(handle, $0, limit) }
        return decodeAndFree(ptr, as: Resp.self)?.hits ?? []
    }

    public func itemDetail(itemKey: String) -> MobileItemDetail? {
        guard let handle else { return nil }
        let ptr = itemKey.withCString { quillore_mobile_get_item_detail(handle, $0) }
        return decodeAndFree(ptr, as: MobileItemDetail.self)
    }

    public func fetchPdfBlobPath(itemKey: String) -> String? {
        guard let handle else { return nil }
        struct Resp: Decodable { let ok: Bool; let path: String? }
        let ptr = itemKey.withCString { quillore_mobile_fetch_pdf_blob(handle, $0) }
        return decodeAndFree(ptr, as: Resp.self)?.path
    }
}
