import Foundation

// MARK: - Errors

public enum PostgresSyncError: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    case invalidEndpoint(String)
    case httpStatus(Int, String)
    case invalidResponse(String)
    case missingToken

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .invalidEndpoint(let value):
            return "Invalid PostgreSQL sync endpoint: \(value)"
        case .httpStatus(let code, let body):
            return "PostgreSQL sync HTTP \(code): \(body)"
        case .invalidResponse(let detail):
            return "Invalid PostgreSQL sync response: \(detail)"
        case .missingToken:
            return "PostgreSQL sync JWT token is not configured"
        }
    }
}

// MARK: - Wire DTOs (matching SyncServer/init/01_schema.sql)

public struct PostgresSyncStatus: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var latestSeq: Int64
    public var serverTimeMs: Int64

    public init(schemaVersion: Int, latestSeq: Int64, serverTimeMs: Int64) {
        self.schemaVersion = schemaVersion
        self.latestSeq = latestSeq
        self.serverTimeMs = serverTimeMs
    }
}

public struct PostgresCollectionRow: Codable, Equatable, Sendable {
    public var zotero_key: String
    public var parent_key: String?
    public var name: String
    public var updated_at: Int64
    public var deleted_at: Int64?
    public var updated_by: String
    public var seq: Int64
}

public struct PostgresItemRow: Codable, Equatable, Sendable {
    public var zotero_key: String
    public var item_type: String
    public var title: String
    public var creators_json: VaultJSONValue
    public var year: Int?
    public var date_raw: String?
    public var venue: String?
    public var doi: String?
    public var arxiv_id: String?
    public var url: String?
    public var abstract: String?
    public var cite_key: String?
    public var folder_rel_path: String
    public var extra: String?
    public var raw_zotero_json: VaultJSONValue
    public var starred: Bool
    public var read_status: String?
    public var trashed_at: Int64?
    public var cover_annotation_key: String?
    public var primary_attachment_key: String?
    public var collection_keys: [String]
    public var tags: [VaultJSONValue]
    public var created_at: Int64
    public var updated_at: Int64
    public var deleted_at: Int64?
    public var updated_by: String
    public var seq: Int64
}

public struct PostgresAttachmentRow: Codable, Equatable, Sendable {
    public var zotero_key: String
    public var parent_item_key: String
    public var filename: String
    public var content_type: String
    public var rel_path: String
    public var sha256: String?
    public var size_bytes: Int64?
    public var page_count: Int?
    public var remote_backend: String?
    public var remote_object_key: String?
    public var remote_provider_id: String?
    public var remote_etag: String?
    public var zotero_link_mode: String
    public var title: String?
    public var url: String?
    public var linked_path: String?
    public var last_read_page: Int?
    public var last_read_scale: Double?
    public var last_read_zoom_mode: String?
    public var last_read_dest_y: Double?
    public var auto_crop: Bool?
    public var updated_at: Int64
    public var deleted_at: Int64?
    public var updated_by: String
    public var seq: Int64
}

public struct PostgresNoteRow: Codable, Equatable, Sendable {
    public var zotero_key: String
    public var parent_item_key: String
    public var title: String?
    public var markdown: String
    public var html_raw: String?
    public var updated_at: Int64
    public var deleted_at: Int64?
    public var updated_by: String
    public var seq: Int64
}

public struct PostgresAnnotationRow: Codable, Equatable, Sendable {
    public var zotero_key: String
    public var attachment_key: String
    public var parent_item_key: String
    public var annotation_type: String
    public var color: String
    public var page_index: Int
    public var text: String?
    public var comment: String?
    public var position_json: VaultJSONValue
    public var sort_index: String?
    public var updated_at: Int64
    public var deleted_at: Int64?
    public var updated_by: String
    public var seq: Int64
}

public struct PostgresSyncChanges: Codable, Equatable, Sendable {
    public var collections: [PostgresCollectionRow]
    public var items: [PostgresItemRow]
    public var attachments: [PostgresAttachmentRow]
    public var notes: [PostgresNoteRow]
    public var annotations: [PostgresAnnotationRow]

    public init(
        collections: [PostgresCollectionRow] = [],
        items: [PostgresItemRow] = [],
        attachments: [PostgresAttachmentRow] = [],
        notes: [PostgresNoteRow] = [],
        annotations: [PostgresAnnotationRow] = []
    ) {
        self.collections = collections
        self.items = items
        self.attachments = attachments
        self.notes = notes
        self.annotations = annotations
    }
}

public struct PostgresSyncPullResponse: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var sinceSeq: Int64
    public var nextSeq: Int64
    public var hasMore: Bool
    public var changes: PostgresSyncChanges
}

public struct PostgresSyncMutation: Encodable, Equatable, Sendable {
    public var entity: String
    public var key: String
    public var baseSeq: Int64
    public var updatedAt: Int64
    public var deletedAt: Int64?
    public var payload: [String: VaultJSONValue]

    public init(
        entity: String,
        key: String,
        baseSeq: Int64,
        updatedAt: Int64,
        deletedAt: Int64? = nil,
        payload: [String: VaultJSONValue] = [:]
    ) {
        self.entity = entity
        self.key = key
        self.baseSeq = baseSeq
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.payload = payload
    }

    enum CodingKeys: String, CodingKey {
        case entity
        case key
        case baseSeq
        case updatedAt
        case deletedAt
        case payload
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entity, forKey: .entity)
        try container.encode(key, forKey: .key)
        try container.encode(baseSeq, forKey: .baseSeq)
        try container.encode(updatedAt, forKey: .updatedAt)
        if let deletedAt {
            try container.encode(deletedAt, forKey: .deletedAt)
        } else {
            try container.encodeNil(forKey: .deletedAt)
        }
        try container.encode(payload, forKey: .payload)
    }
}

public struct PostgresSyncApplied: Codable, Equatable, Sendable {
    public var entity: String
    public var key: String
    public var seq: Int64
}

public struct PostgresSyncConflict: Codable, Equatable, Sendable {
    public var entity: String
    public var key: String
    public var reason: String
    public var serverRow: VaultJSONValue
}

public struct PostgresSyncPushResponse: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var serverSeq: Int64
    public var applied: [PostgresSyncApplied]
    public var conflicts: [PostgresSyncConflict]
}

// MARK: - Client

/// Thin HTTP client for the self-hosted PostgREST sync RPC endpoints (`/rpc/sync_{status,pull,push}`).
public final class PostgresSyncClient: Sendable {
    public let baseURL: URL
    private let token: String
    private let client: ResilientHTTPClient

    public init(
        baseURL: URL,
        token: String,
        transport: any HTTPTransport,
        sleeper: any RetrySleeper = ImmediateRetrySleeper()
    ) {
        let trimmed = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.baseURL = URL(string: trimmed) ?? baseURL
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        self.client = ResilientHTTPClient(transport: transport, sleeper: sleeper, policy: .blob)
    }

    public convenience init(
        endpoint: String,
        token: String,
        transport: any HTTPTransport,
        sleeper: any RetrySleeper = ImmediateRetrySleeper()
    ) throws {
        let cleaned = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: cleaned),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host != nil else {
            throw PostgresSyncError.invalidEndpoint(endpoint)
        }
        self.init(baseURL: url, token: token, transport: transport, sleeper: sleeper)
    }

    public func status() async throws -> PostgresSyncStatus {
        try await postRPC(path: "rpc/sync_status", body: EmptyRPCBody())
    }

    public func pull(sinceSeq: Int64, limit: Int = 500) async throws -> PostgresSyncPullResponse {
        struct PullBody: Encodable {
            var p_since_seq: Int64
            var p_limit: Int
        }
        return try await postRPC(
            path: "rpc/sync_pull",
            body: PullBody(p_since_seq: sinceSeq, p_limit: limit)
        )
    }

    public func push(deviceID: String, mutations: [PostgresSyncMutation]) async throws -> PostgresSyncPushResponse {
        struct PushBody: Encodable {
            var p_device_id: String
            var p_mutations: [PostgresSyncMutation]
        }
        return try await postRPC(
            path: "rpc/sync_push",
            body: PushBody(p_device_id: deviceID, p_mutations: mutations)
        )
    }

    private struct EmptyRPCBody: Encodable {}

    private func postRPC<Body: Encodable, Response: Decodable>(
        path: String,
        body: Body
    ) async throws -> Response {
        guard !token.isEmpty else {
            throw PostgresSyncError.missingToken
        }
        let url = baseURL.appendingPathComponent(path)
        let encoded = try JSONEncoder().encode(body)
        let request = HTTPRequest(
            method: "POST",
            url: url,
            headers: [
                "Authorization": "Bearer \(token)",
                "Content-Type": "application/json",
                "Accept": "application/json",
            ],
            body: encoded
        )
        let response = try await client.send(request)
        guard (200...299).contains(response.statusCode) else {
            let text = String(data: response.body, encoding: .utf8) ?? ""
            throw PostgresSyncError.httpStatus(response.statusCode, text)
        }
        do {
            return try JSONDecoder().decode(Response.self, from: response.body)
        } catch {
            throw PostgresSyncError.invalidResponse(String(describing: error))
        }
    }
}
