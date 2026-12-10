import Foundation
import GRDB

public enum VaultDoctorStatus: String, Codable, Sendable, Equatable {
    case ok
    case warn
    case error
}

public struct VaultDoctorCheck: Codable, Equatable, Sendable {
    public var name: String
    public var status: VaultDoctorStatus
    public var message: String

    public init(name: String, status: VaultDoctorStatus, message: String) {
        self.name = name
        self.status = status
        self.message = message
    }
}

public struct VaultDoctorReport: Codable, Equatable, Sendable {
    public var ok: Bool
    public var checks: [VaultDoctorCheck]

    public init(ok: Bool, checks: [VaultDoctorCheck]) {
        self.ok = ok
        self.checks = checks
    }

    public func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(self)
        data.append(0x0A)
        return data
    }

    public func textSummary() -> String {
        checks.map { "\($0.status.rawValue)\t\($0.name)\t\($0.message)" }.joined(separator: "\n")
    }
}

/// Read-only vault health check. `--fix` only reruns `VaultProjector.project`.
public enum VaultDoctor {
    public static func run(
        vaultRoot: URL,
        fix: Bool = false,
        keychain: any KeychainStore,
        modelDirectory: URL = EmbeddingContract.defaultModelDirectory
    ) throws -> VaultDoctorReport {
        if VaultGuard.isProductionVault(url: vaultRoot) {
            throw SyncCommandError.refusedProductionVault(VaultGuard.productionVaultPath)
        }
        var checks: [VaultDoctorCheck] = []
        let layout = VaultLayout(root: vaultRoot)
        let databaseURL = layout.databaseURL
        var queue: DatabaseQueue?
        if FileManager.default.fileExists(atPath: databaseURL.storagePath) {
            do {
                queue = try openRaw(databaseURL)
            } catch {
                checks.append(VaultDoctorCheck(name: "database.integrity", status: .error, message: "无法打开数据库"))
            }
        } else {
            checks.append(VaultDoctorCheck(name: "database.integrity", status: .error, message: "缺少 library.sqlite"))
        }

        if let queue {
            checks.append(integrity(queue))
            checks.append(schema(queue))
            checks.append(journal(queue))
            checks.append(folders(queue, vaultRoot: vaultRoot))
            checks.append(attachmentFiles(queue, vaultRoot: vaultRoot))
            checks.append(unknownDirectories(queue, vaultRoot: vaultRoot))
            if fix {
                do {
                    let store = try LibraryStore(vaultRoot: vaultRoot)
                    _ = try VaultProjector(vaultRoot: vaultRoot).project(store: store)
                } catch {
                    checks.append(VaultDoctorCheck(name: "symlinks", status: .error, message: "投影失败：\(error)"))
                }
            }
            if !checks.contains(where: { $0.name == "symlinks" }) {
                checks.append(symlinks(queue, vaultRoot: vaultRoot))
            }
            checks.append(coverage(queue, vaultRoot: vaultRoot))
            checks.append(freshness(queue))
            checks.append(syncState(queue))
        } else {
            checks.append(VaultDoctorCheck(name: "database.schema", status: .error, message: "数据库不可用"))
            checks.append(VaultDoctorCheck(name: "database.journal", status: .error, message: "数据库不可用"))
            checks.append(VaultDoctorCheck(name: "directories.folders", status: .error, message: "数据库不可用"))
            checks.append(VaultDoctorCheck(name: "directories.files", status: .error, message: "数据库不可用"))
            checks.append(VaultDoctorCheck(name: "directories.unknown", status: .warn, message: "数据库不可用，未扫描 library/"))
            checks.append(VaultDoctorCheck(name: "symlinks", status: .error, message: "数据库不可用"))
            checks.append(VaultDoctorCheck(name: "index.coverage", status: .warn, message: "数据库不可用"))
            checks.append(VaultDoctorCheck(name: "index.freshness", status: .warn, message: "数据库不可用"))
            checks.append(VaultDoctorCheck(name: "sync.outbox", status: .warn, message: "数据库不可用"))
        }
        checks.append(model(modelDirectory))
        checks.append(zoteroCredential(keychain))
        checks.append(driveCredential(keychain))
        let config = configChecks(vaultRoot: vaultRoot, keychain: keychain)
        checks.append(contentsOf: config)
        let ok = !checks.contains { $0.status == .error }
        return VaultDoctorReport(ok: ok, checks: checks)
    }

    private static func openRaw(_ url: URL) throws -> DatabaseQueue {
        var configuration = Configuration()
        configuration.foreignKeysEnabled = false
        configuration.busyMode = .timeout(5)
        return try DatabaseQueue(path: url.storagePath, configuration: configuration)
    }

    private static func integrity(_ queue: DatabaseQueue) -> VaultDoctorCheck {
        do {
            let rows = try queue.read { db in
                try String.fetchAll(db, sql: "PRAGMA integrity_check")
            }
            if rows == ["ok"] {
                return VaultDoctorCheck(name: "database.integrity", status: .ok, message: "integrity_check ok")
            }
            return VaultDoctorCheck(name: "database.integrity", status: .error, message: rows.prefix(3).joined(separator: "; "))
        } catch {
            return VaultDoctorCheck(name: "database.integrity", status: .error, message: "integrity_check 失败")
        }
    }

    private static func schema(_ queue: DatabaseQueue) -> VaultDoctorCheck {
        let required: [String: [String]] = [
            "sync_state": ["key", "value", "updated_at"],
            "collections": ["zotero_key", "parent_key", "name", "version", "sync_state", "updated_at"],
            "items": ["zotero_key", "item_type", "title", "folder_rel_path", "raw_zotero_json", "version", "sync_state", "updated_at"],
            "collection_items": ["collection_key", "item_key"],
            "tags": ["name"],
            "item_tags": ["item_key", "tag_name", "tag_type"],
            "attachments": [
                "zotero_key", "parent_item_key", "filename", "content_type", "rel_path", "sha256", "size_bytes",
                "local_state", "remote_backend", "remote_object_key", "remote_provider_id", "remote_etag",
                "zotero_link_mode", "version", "sync_state", "last_accessed_at", "updated_at",
            ],
            "notes": ["zotero_key", "parent_item_key", "markdown", "version", "sync_state", "updated_at"],
            "annotations": ["zotero_key", "attachment_key", "parent_item_key", "annotation_type", "page_index", "position_json", "version", "sync_state", "updated_at"],
            "chunks": ["chunk_id", "item_key", "attachment_key", "attachment_sha256", "page_num", "chunk_index", "text_content", "embedding"],
            "fts_items": ["item_key", "title", "creators", "abstract", "notes", "tags"],
            "fts_chunks": ["chunk_id", "item_key", "text_segmented"],
            "sync_outbox": ["id", "entity_type", "entity_key", "operation", "write_token", "payload_json", "attempts", "last_error", "created_at"],
        ]
        do {
            let present = try queue.read { db -> Set<String> in
                Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type IN ('table', 'view')"))
            }
            var missing: [String] = []
            for (table, columns) in required.sorted(by: { $0.key < $1.key }) {
                guard present.contains(table) else {
                    missing.append(table)
                    continue
                }
                let names = try queue.read { db in
                    Set(try db.columns(in: table).map(\.name))
                }
                for column in columns where !names.contains(column) {
                    missing.append("\(table).\(column)")
                }
            }
            if missing.isEmpty {
                return VaultDoctorCheck(name: "database.schema", status: .ok, message: "表和列齐全")
            }
            return VaultDoctorCheck(name: "database.schema", status: .error, message: "缺少 " + missing.prefix(12).joined(separator: ", "))
        } catch {
            return VaultDoctorCheck(name: "database.schema", status: .error, message: "无法读取表结构")
        }
    }

    private static func journal(_ queue: DatabaseQueue) -> VaultDoctorCheck {
        do {
            let mode = try queue.read { db in
                try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? ""
            }
            if mode.lowercased() == "wal" {
                return VaultDoctorCheck(name: "database.journal", status: .ok, message: "journal_mode=wal")
            }
            return VaultDoctorCheck(name: "database.journal", status: .error, message: "journal_mode=\(mode)")
        } catch {
            return VaultDoctorCheck(name: "database.journal", status: .error, message: "无法读取 journal_mode")
        }
    }

    private static func folders(_ queue: DatabaseQueue, vaultRoot: URL) -> VaultDoctorCheck {
        do {
            let paths = try queue.read { db in
                try String.fetchAll(db, sql: "SELECT folder_rel_path FROM items ORDER BY zotero_key")
            }
            var missing: [String] = []
            for path in paths {
                let url = try? VaultLayout(root: vaultRoot).url(relativePath: path)
                var isDirectory = ObjCBool(false)
                if url == nil || !FileManager.default.fileExists(atPath: url!.storagePath, isDirectory: &isDirectory) || !isDirectory.boolValue {
                    missing.append(path)
                }
            }
            if missing.isEmpty {
                return VaultDoctorCheck(name: "directories.folders", status: .ok, message: "\(paths.count) 个条目目录都在")
            }
            return VaultDoctorCheck(name: "directories.folders", status: .error, message: "缺少目录 " + missing.prefix(8).joined(separator: ", "))
        } catch {
            return VaultDoctorCheck(name: "directories.folders", status: .error, message: "无法读取条目目录")
        }
    }

    private static func attachmentFiles(_ queue: DatabaseQueue, vaultRoot: URL) -> VaultDoctorCheck {
        do {
            let rows = try queue.read { db in
                try Row.fetchAll(
                    db,
                    sql: """
                    SELECT zotero_key, rel_path FROM attachments
                    WHERE local_state IN ('present', 'dirty')
                    ORDER BY zotero_key
                    """
                )
            }
            var missing: [String] = []
            for row in rows {
                let key: String = row["zotero_key"]
                let rel: String = row["rel_path"]
                let url = try? VaultLayout(root: vaultRoot).url(relativePath: rel)
                var isDirectory = ObjCBool(false)
                let exists = url != nil && FileManager.default.fileExists(atPath: url!.storagePath, isDirectory: &isDirectory)
                if !exists || isDirectory.boolValue {
                    missing.append(key)
                }
            }
            if missing.isEmpty {
                return VaultDoctorCheck(name: "directories.files", status: .ok, message: "\(rows.count) 个 present/dirty 附件文件都在")
            }
            return VaultDoctorCheck(name: "directories.files", status: .error, message: "缺少文件 " + missing.prefix(8).joined(separator: ", "))
        } catch {
            return VaultDoctorCheck(name: "directories.files", status: .error, message: "无法读取附件")
        }
    }

    private static func unknownDirectories(_ queue: DatabaseQueue, vaultRoot: URL) -> VaultDoctorCheck {
        do {
            let known = try queue.read { db -> Set<String> in
                Set(try String.fetchAll(db, sql: "SELECT folder_rel_path FROM items"))
            }
            let library = vaultRoot.appendingPathComponent("library", isDirectory: true)
            guard FileManager.default.fileExists(atPath: library.storagePath) else {
                return VaultDoctorCheck(name: "directories.unknown", status: .ok, message: "没有 library/ 目录")
            }
            let names = try FileManager.default.contentsOfDirectory(atPath: library.storagePath)
            var unknown: [String] = []
            for name in names where !name.hasPrefix(".") {
                var isDirectory = ObjCBool(false)
                let url = library.appendingPathComponent(name)
                guard FileManager.default.fileExists(atPath: url.storagePath, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
                let relative = "library/\(name)"
                if !known.contains(relative) {
                    unknown.append(relative)
                }
            }
            if unknown.isEmpty {
                return VaultDoctorCheck(name: "directories.unknown", status: .ok, message: "library/ 下没有未知条目目录")
            }
            return VaultDoctorCheck(name: "directories.unknown", status: .warn, message: "未知目录 " + unknown.sorted().prefix(8).joined(separator: ", "))
        } catch {
            return VaultDoctorCheck(name: "directories.unknown", status: .warn, message: "无法扫描 library/")
        }
    }

    private static func symlinks(_ queue: DatabaseQueue, vaultRoot: URL) -> VaultDoctorCheck {
        do {
            let planned = try queue.read { db in
                try VaultProjector(vaultRoot: vaultRoot).collectionLinks(db)
            }
            var problems: [String] = []
            let root = vaultRoot.appendingPathComponent("collections", isDirectory: true)
            var found: [String: String] = [:]
            if FileManager.default.fileExists(atPath: root.storagePath) {
                try walkLinks(at: root, relative: "collections", vaultRoot: vaultRoot, into: &found, problems: &problems)
            }
            for (path, target) in found where planned[path] != target {
                problems.append("不一致 \(path)")
            }
            for path in planned.keys where found[path] == nil {
                problems.append("缺少 \(path)")
            }
            if problems.isEmpty {
                return VaultDoctorCheck(name: "symlinks", status: .ok, message: "\(planned.count) 个分类链接与投影一致")
            }
            return VaultDoctorCheck(name: "symlinks", status: .error, message: problems.prefix(8).joined(separator: "; "))
        } catch {
            return VaultDoctorCheck(name: "symlinks", status: .error, message: "无法检查软链")
        }
    }

    private static func walkLinks(
        at url: URL,
        relative: String,
        vaultRoot: URL,
        into found: inout [String: String],
        problems: inout [String]
    ) throws {
        let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        for child in children {
            let rel = relative.isEmpty ? child.lastPathComponent : relative + "/" + child.lastPathComponent
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: child.storagePath) {
                found[rel] = target
                if target.hasPrefix("/") || target.hasPrefix("~") {
                    problems.append("绝对路径 \(rel)")
                }
                let resolved = URL(fileURLWithPath: target, relativeTo: child.deletingLastPathComponent()).standardizedFileURL
                if !FileManager.default.fileExists(atPath: resolved.storagePath) {
                    problems.append("悬空 \(rel)")
                }
                _ = vaultRoot
                continue
            }
            var isDirectory = ObjCBool(false)
            if FileManager.default.fileExists(atPath: child.storagePath, isDirectory: &isDirectory), isDirectory.boolValue {
                try walkLinks(at: child, relative: rel, vaultRoot: vaultRoot, into: &found, problems: &problems)
            }
        }
    }

    private static func coverage(_ queue: DatabaseQueue, vaultRoot: URL) -> VaultDoctorCheck {
        do {
            let rows = try queue.read { db in
                try Row.fetchAll(
                    db,
                    sql: """
                    SELECT a.zotero_key, a.rel_path, a.content_type, a.filename,
                           (SELECT COUNT(*) FROM chunks c WHERE c.attachment_key = a.zotero_key) AS chunks
                    FROM attachments a
                    WHERE a.local_state IN ('present', 'dirty')
                    """
                )
            }
            var pdfs = 0
            var covered = 0
            for row in rows {
                let filename: String = row["filename"]
                let contentType: String = row["content_type"]
                guard LibraryStore.isPDF(contentType: contentType, filename: filename) else { continue }
                let rel: String = row["rel_path"]
                guard let url = try? VaultLayout(root: vaultRoot).url(relativePath: rel),
                      FileManager.default.fileExists(atPath: url.storagePath) else { continue }
                pdfs += 1
                let chunks: Int64 = row["chunks"]
                if chunks > 0 { covered += 1 }
            }
            if pdfs == 0 {
                return VaultDoctorCheck(name: "index.coverage", status: .ok, message: "没有本地 PDF")
            }
            if covered == pdfs {
                return VaultDoctorCheck(name: "index.coverage", status: .ok, message: "\(covered)/\(pdfs) 个本地 PDF 有 chunks")
            }
            return VaultDoctorCheck(name: "index.coverage", status: .warn, message: "\(covered)/\(pdfs) 个本地 PDF 有 chunks")
        } catch {
            return VaultDoctorCheck(name: "index.coverage", status: .warn, message: "无法统计索引覆盖")
        }
    }

    private static func freshness(_ queue: DatabaseQueue) -> VaultDoctorCheck {
        do {
            let stale = try queue.read { db in
                try Int.fetchOne(
                    db,
                    sql: """
                    SELECT COUNT(DISTINCT c.attachment_key)
                    FROM chunks c
                    JOIN attachments a ON a.zotero_key = c.attachment_key
                    WHERE c.attachment_sha256 != IFNULL(lower(a.sha256), '')
                    """
                ) ?? 0
            }
            if stale == 0 {
                return VaultDoctorCheck(name: "index.freshness", status: .ok, message: "没有 sha 过期的 chunks")
            }
            return VaultDoctorCheck(name: "index.freshness", status: .warn, message: "\(stale) 个附件的 chunks sha 已过期")
        } catch {
            return VaultDoctorCheck(name: "index.freshness", status: .warn, message: "无法比较 chunk sha")
        }
    }

    private static func model(_ directory: URL) -> VaultDoctorCheck {
        let model = directory.appendingPathComponent("qwen3-embedding-0.6b-s128-int8.mlmodelc", isDirectory: true)
        let tokenizer = directory.appendingPathComponent("tokenizer.json")
        let modelOK = FileManager.default.fileExists(atPath: model.storagePath)
        let tokenizerOK = FileManager.default.fileExists(atPath: tokenizer.storagePath)
        if modelOK && tokenizerOK {
            return VaultDoctorCheck(name: "index.model", status: .ok, message: "嵌入模型可用")
        }
        return VaultDoctorCheck(name: "index.model", status: .warn, message: "未安装语义检索模型（可选：运行 quillore model install 或在设置中按需安装）")
    }

    private static func syncState(_ queue: DatabaseQueue) -> VaultDoctorCheck {
        do {
            let counts = try queue.read { db -> (Int, Int, Int, String) in
                let pending = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM sync_outbox WHERE last_error IS NULL OR last_error NOT LIKE 'conflict:%'"
                ) ?? 0
                let conflicts = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM sync_outbox WHERE last_error LIKE 'conflict:%'"
                ) ?? 0
                let errors = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM sync_outbox WHERE last_error IS NOT NULL AND last_error != ''"
                ) ?? 0
                let version = try String.fetchOne(
                    db,
                    sql: "SELECT value FROM sync_state WHERE key = 'zotero_library_version'"
                ) ?? "0"
                return (pending, conflicts, errors, version)
            }
            let message = "outbox 待推送 \(counts.0)，conflict \(counts.1)，last_error \(counts.2)，library version \(counts.3)"
            if counts.1 > 0 || counts.2 > 0 {
                return VaultDoctorCheck(name: "sync.outbox", status: .warn, message: message)
            }
            return VaultDoctorCheck(name: "sync.outbox", status: .ok, message: message)
        } catch {
            return VaultDoctorCheck(name: "sync.outbox", status: .warn, message: "无法读取同步状态")
        }
    }

    private static func zoteroCredential(_ keychain: any KeychainStore) -> VaultDoctorCheck {
        do {
            let service = KeychainPersonalKeyAuthProvider.keychainService
            let user = try keychain.copyPassword(service: service, account: KeychainPersonalKeyAuthProvider.userIDAccount) ?? ""
            let key = try keychain.copyPassword(service: service, account: KeychainPersonalKeyAuthProvider.apiKeyAccount) ?? ""
            if !user.isEmpty && !key.isEmpty {
                return VaultDoctorCheck(name: "credentials.zotero", status: .ok, message: "Zotero 已配置")
            }
            return VaultDoctorCheck(name: "credentials.zotero", status: .warn, message: "Zotero 未配置")
        } catch {
            return VaultDoctorCheck(name: "credentials.zotero", status: .warn, message: "Zotero 未配置")
        }
    }

    private static func driveCredential(_ keychain: any KeychainStore) -> VaultDoctorCheck {
        let clientId = (try? keychain.copyPassword(
            service: GoogleDriveBlobStore.keychainService,
            account: GoogleDriveKeychainAccount.clientId
        )) ?? ""
        let refresh = (try? keychain.copyPassword(
            service: GoogleDriveBlobStore.keychainService,
            account: GoogleDriveKeychainAccount.refreshToken
        )) ?? ""
        let mode = GoogleDriveOAuth.mode(storedClientId: clientId) == .custom ? "自定义模式" : "内置模式"
        if refresh.isEmpty {
            return VaultDoctorCheck(name: "credentials.gdrive", status: .warn, message: "无 refresh token（\(mode)）")
        }
        return VaultDoctorCheck(name: "credentials.gdrive", status: .ok, message: "有 refresh token（\(mode)）")
    }

    private static func configChecks(vaultRoot: URL, keychain: any KeychainStore) -> [VaultDoctorCheck] {
        let url = VaultLayout(root: vaultRoot).configURL
        guard FileManager.default.fileExists(atPath: url.storagePath) else {
            return [
                VaultDoctorCheck(name: "config.file", status: .warn, message: "没有 config.json，使用缺省"),
                VaultDoctorCheck(name: "config.backend", status: .ok, message: "未配置 Blob 后端"),
            ]
        }
        let config: VaultBlobConfig
        do {
            config = try VaultBlobConfig.load(vaultRoot: vaultRoot)
        } catch {
            return [
                VaultDoctorCheck(name: "config.file", status: .error, message: "config.json 无法解析"),
                VaultDoctorCheck(name: "config.backend", status: .error, message: "配置无法解析"),
            ]
        }
        var file = VaultDoctorCheck(name: "config.file", status: .ok, message: "config.json 可解析")
        if config.cachePolicy != "full" && config.cachePolicy != "on_demand" {
            file = VaultDoctorCheck(name: "config.file", status: .warn, message: "cachePolicy 不是 full 或 on_demand")
        }
        let backend = configBackend(config, keychain: keychain)
        return [file, backend]
    }

    private static func configBackend(_ config: VaultBlobConfig, keychain: any KeychainStore) -> VaultDoctorCheck {
        guard let backend = config.activeBlobBackend else {
            return VaultDoctorCheck(name: "config.backend", status: .ok, message: "未配置 Blob 后端")
        }
        switch backend {
        case "local":
            if let path = config.localBlobPath, !path.isEmpty {
                return VaultDoctorCheck(name: "config.backend", status: .ok, message: "local 后端已配置路径")
            }
            return VaultDoctorCheck(name: "config.backend", status: .error, message: "local 后端缺少 localBlobPath")
        case "gdrive":
            let refresh = (try? keychain.copyPassword(
                service: GoogleDriveBlobStore.keychainService,
                account: GoogleDriveKeychainAccount.refreshToken
            )) ?? ""
            if refresh.isEmpty {
                return VaultDoctorCheck(name: "config.backend", status: .error, message: "activeBlobBackend 是 gdrive，但没有 refresh token")
            }
            return VaultDoctorCheck(name: "config.backend", status: .ok, message: "gdrive 后端与凭据匹配")
        case "s3":
            let fields = ["endpoint", "region", "bucket", "accessKeyId", "secretAccessKey"]
            var missing: [String] = []
            for field in fields {
                let value = (try? keychain.copyPassword(service: S3BlobStore.keychainService, account: field)) ?? ""
                if value.isEmpty { missing.append(field) }
            }
            if missing.isEmpty {
                return VaultDoctorCheck(name: "config.backend", status: .ok, message: "s3 后端与凭据匹配")
            }
            return VaultDoctorCheck(name: "config.backend", status: .error, message: "缺少 s3 凭据字段 " + missing.joined(separator: ", "))
        default:
            return VaultDoctorCheck(name: "config.backend", status: .error, message: "未知 activeBlobBackend")
        }
    }
}
