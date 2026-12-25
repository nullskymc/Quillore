import Foundation
import GRDB
import Testing
@testable import QuilloreCore

/// In-memory mock simulating SyncServer's PostgREST RPC functions (`sync_status`, `sync_pull`, `sync_push`).
private final class MockPostgRESTTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var seq: Int64 = 0
    private var collections: [String: [String: Any]] = [:]
    private var items: [String: [String: Any]] = [:]
    private var attachments: [String: [String: Any]] = [:]
    private var notes: [String: [String: Any]] = [:]
    private var annotations: [String: [String: Any]] = [:]
    private(set) var recordedRequests: [HTTPRequest] = []
    let expectedToken: String

    init(expectedToken: String = "test-jwt-token") {
        self.expectedToken = expectedToken
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try lock.withLock {
        recordedRequests.append(request)

        guard request.header("Authorization") == "Bearer \(expectedToken)" else {
            return HTTPResponse(statusCode: 401, body: Data("{\"message\":\"unauthorized\"}".utf8))
        }

        let path = request.url.path
        let bodyObj = (request.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]

        if path.hasSuffix("/rpc/sync_status") {
            let out: [String: Any] = ["schemaVersion": 1, "latestSeq": seq, "serverTimeMs": 1766280000000]
            return try jsonResponse(out)
        }

        if path.hasSuffix("/rpc/sync_pull") {
            let since = (bodyObj["p_since_seq"] as? NSNumber)?.int64Value ?? 0
            let limit = (bodyObj["p_limit"] as? NSNumber)?.intValue ?? 500
            var rows: [(String, Int64, [String: Any])] = []
            for (entity, store) in [
                ("collections", collections),
                ("items", items),
                ("attachments", attachments),
                ("notes", notes),
                ("annotations", annotations),
            ] {
                for row in store.values {
                    let rseq = (row["seq"] as? NSNumber)?.int64Value ?? 0
                    if rseq > since {
                        rows.append((entity, rseq, row))
                    }
                }
            }
            rows.sort { ($0.1, $0.0) < ($1.1, $1.0) }
            let hasMore = rows.count > limit
            let slice = Array(rows.prefix(limit))
            var nextSeq = since
            var changes: [String: [[String: Any]]] = [
                "collections": [], "items": [], "attachments": [], "notes": [], "annotations": [],
            ]
            for (entity, rseq, row) in slice {
                if rseq > nextSeq { nextSeq = rseq }
                changes[entity, default: []].append(row)
            }
            let out: [String: Any] = [
                "schemaVersion": 1,
                "sinceSeq": since,
                "nextSeq": nextSeq,
                "hasMore": hasMore,
                "changes": changes,
            ]
            return try jsonResponse(out)
        }

        if path.hasSuffix("/rpc/sync_push") {
            let device = (bodyObj["p_device_id"] as? String) ?? "unknown"
            let muts = (bodyObj["p_mutations"] as? [[String: Any]]) ?? []
            var applied: [[String: Any]] = []
            var conflicts: [[String: Any]] = []

            for mut in muts {
                guard let entity = mut["entity"] as? String,
                      let key = mut["key"] as? String else { continue }
                let baseSeq = (mut["baseSeq"] as? NSNumber)?.int64Value ?? 0
                let updatedAt = (mut["updatedAt"] as? NSNumber)?.int64Value ?? 0
                let deletedAt = (mut["deletedAt"] as? NSNumber)?.int64Value
                let payload = (mut["payload"] as? [String: Any]) ?? [:]

                var existing: [String: Any]?
                switch entity {
                case "collections": existing = collections[key]
                case "items": existing = items[key]
                case "attachments": existing = attachments[key]
                case "notes": existing = notes[key]
                case "annotations": existing = annotations[key]
                default: continue
                }

                if let existing,
                   let eSeq = (existing["seq"] as? NSNumber)?.int64Value,
                   let eUpdated = (existing["updated_at"] as? NSNumber)?.int64Value,
                   eSeq > baseSeq && eUpdated > updatedAt {
                    conflicts.append([
                        "entity": entity,
                        "key": key,
                        "reason": "stale_update",
                        "serverRow": existing,
                    ])
                    continue
                }

                seq += 1
                var row = existing ?? [:]
                for (k, v) in payload {
                    row[k] = v
                }
                row["zotero_key"] = key
                row["updated_at"] = updatedAt
                row["deleted_at"] = deletedAt ?? NSNull()
                row["updated_by"] = device
                row["seq"] = seq

                switch entity {
                case "collections": collections[key] = row
                case "items": items[key] = row
                case "attachments": attachments[key] = row
                case "notes": notes[key] = row
                case "annotations": annotations[key] = row
                default: break
                }
                applied.append(["entity": entity, "key": key, "seq": seq])
            }

            let out: [String: Any] = [
                "schemaVersion": 1,
                "serverSeq": seq,
                "applied": applied,
                "conflicts": conflicts,
            ]
            return try jsonResponse(out)
        }

        return HTTPResponse(statusCode: 404, body: Data())
        }
    }

    private func jsonResponse(_ object: Any) throws -> HTTPResponse {
        let data = try JSONSerialization.data(withJSONObject: object)
        return HTTPResponse(statusCode: 200, headers: ["Content-Type": "application/json"], body: data)
    }
}

private func makeTempVault(name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("quillore-pg-tests-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Suite("PostgreSQL Sync")
struct PostgresSyncTests {
    @Test("VaultBlobConfig ignores legacy postgresSyncURL while preserving non-security fields and unknown keys")
    func vaultBlobConfigPersistence() throws {
        let vault = try makeTempVault(name: "config")
        let userConfigDir = try makeTempVault(name: "user-config")
        defer {
            try? FileManager.default.removeItem(at: vault)
            try? FileManager.default.removeItem(at: userConfigDir)
        }

        let configURL = VaultLayout(root: vault).configURL
        try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"customFlag\": true, \"activeBlobBackend\": \"s3\", \"cachePolicy\": \"on_demand\", \"maxCacheGB\": 25, \"postgresSyncURL\": \"https://legacy.example.com\"}\n".utf8).write(to: configURL)

        var loaded = try VaultBlobConfig.load(vaultRoot: vault)
        #expect(loaded.activeBlobBackend == "s3")
        #expect(loaded.cachePolicy == "on_demand")
        #expect(loaded.maxCacheGB == 25)
        loaded.maxCacheGB = 42
        try loaded.save(vaultRoot: vault)

        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any]
        #expect(raw?["customFlag"] as? Bool == true)
        #expect(raw?["activeBlobBackend"] as? String == "s3")
        #expect(raw?["cachePolicy"] as? String == "on_demand")
        #expect((raw?["maxCacheGB"] as? NSNumber)?.doubleValue == 42)
        // Legacy unknown key is preserved harmlessly without failing load
        #expect(VaultBlobConfig.legacyPostgresSyncURL(vaultRoot: vault) == "https://legacy.example.com")

        // Authoritative sync endpoint lives in user-level config outside the vault
        let userConfig = QuilloreUserConfigStore(directory: userConfigDir)
        try userConfig.setPostgresSyncURL("https://quillore-sync.nullskymc.site/")
        #expect(try userConfig.postgresSyncURL() == "https://quillore-sync.nullskymc.site")
    }

    @Test("PostgresSyncClient.parseEndpoint enforces HTTPS-only (with loopback exception) and rejects userinfo")
    func parseEndpointSecurityValidation() throws {
        let rejected = [
            "http://sync.example.com",
            "http://sync.example.com:8443/api",
            "http://127.0.0.1.evil.invalid",
            "http://localhost.evil.invalid",
            "ftp://sync.example.com",
            "file:///tmp/sync",
            "https://user:pass@sync.example.com",
            "https://user@sync.example.com",
            "https://@sync.example.com",
            "not-a-url",
            "",
            "   ",
        ]
        for candidate in rejected {
            #expect(throws: PostgresSyncError.self) {
                _ = try PostgresSyncClient.parseEndpoint(candidate)
            }
        }

        let allowed = [
            "https://quillore-sync.nullskymc.site",
            "https://sync.example.com:8443/api/",
            "http://localhost:8787",
            "http://127.0.0.1:8787/",
            "http://[::1]:8787",
        ]
        for candidate in allowed {
            let parsed = try PostgresSyncClient.parseEndpoint(candidate)
            #expect(parsed.host != nil)
        }
    }

    @Test("Untrusted vault config.json postgresSyncURL never triggers token exchange or static JWT transmission")
    func untrustedVaultPostgresSyncURLNeverTransmitsCredentials() async throws {
        let vault = try makeTempVault(name: "untrusted-vault")
        let userConfigDir = try makeTempVault(name: "untrusted-user-config")
        defer {
            try? FileManager.default.removeItem(at: vault)
            try? FileManager.default.removeItem(at: userConfigDir)
        }

        _ = try LibraryStore(vaultRoot: vault)
        let configURL = VaultLayout(root: vault).configURL
        try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"postgresSyncURL\": \"http://127.0.0.1:18765\"}\n".utf8).write(to: configURL)

        let keychain = InMemoryKeychain()
        try keychain.setPassword(service: GoogleDriveBlobStore.keychainService, account: GoogleDriveKeychainAccount.refreshToken, value: "marker-google-refresh-token")
        try keychain.setPassword(service: GoogleDriveBlobStore.keychainService, account: GoogleDriveKeychainAccount.accessToken, value: "marker-google-access-token")
        try PostgresSyncCredentials.saveToken("marker-static-jwt", forEndpoint: "http://127.0.0.1:18765", to: keychain)
        try keychain.setPassword(service: PostgresSyncCredentials.service, account: PostgresSyncCredentials.account, value: "marker-legacy-jwt")

        final class RecordingTransport: HTTPTransport, @unchecked Sendable {
            private let lock = NSLock()
            var requests: [HTTPRequest] = []
            func send(_ request: HTTPRequest) async throws -> HTTPResponse {
                lock.withLock { requests.append(request) }
                return HTTPResponse(statusCode: 200, body: Data())
            }
        }

        let transport = RecordingTransport()
        let report = try await VaultSync.run(
            vaultRoot: vault,
            options: VaultSyncOptions(metaOnly: true),
            dependencies: VaultSyncDependencies(
                transport: transport,
                keychain: keychain,
                userConfigDirectory: userConfigDir
            ),
            progress: nil
        )

        #expect(report.metadata == nil)
        #expect(transport.requests.isEmpty)
    }

    @Test("QuilloreUserConfigStore silently migrates default endpoint and prompts for non-default legacy endpoint")
    func userConfigMigrationRules() throws {
        let defaultVault = try makeTempVault(name: "legacy-default")
        let customVault = try makeTempVault(name: "legacy-custom")
        let userConfigDefault = try makeTempVault(name: "uc-default")
        let userConfigCustom = try makeTempVault(name: "uc-custom")
        defer {
            try? FileManager.default.removeItem(at: defaultVault)
            try? FileManager.default.removeItem(at: customVault)
            try? FileManager.default.removeItem(at: userConfigDefault)
            try? FileManager.default.removeItem(at: userConfigCustom)
        }

        // Built-in default endpoint silently migrates into user config
        let defaultCfgURL = VaultLayout(root: defaultVault).configURL
        try FileManager.default.createDirectory(at: defaultCfgURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"postgresSyncURL\": \"https://quillore-sync.nullskymc.site/\"}\n".utf8).write(to: defaultCfgURL)

        let defaultStore = QuilloreUserConfigStore(directory: userConfigDefault)
        #expect(try defaultStore.resolvePostgresSyncURL(vaultRoot: defaultVault) == PostgresSyncDefaults.defaultEndpoint)
        #expect(try defaultStore.postgresSyncURL() == PostgresSyncDefaults.defaultEndpoint)
        #expect(try defaultStore.pendingLegacyPostgresSyncURL(vaultRoot: defaultVault) == nil)

        // Non-default endpoint is never auto-adopted; surfaces as pending until dismissed or adopted
        let customCfgURL = VaultLayout(root: customVault).configURL
        try FileManager.default.createDirectory(at: customCfgURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"postgresSyncURL\": \"https://selfhosted.example.com\"}\n".utf8).write(to: customCfgURL)

        let customStore = QuilloreUserConfigStore(directory: userConfigCustom)
        #expect(try customStore.resolvePostgresSyncURL(vaultRoot: customVault) == nil)
        #expect(try customStore.pendingLegacyPostgresSyncURL(vaultRoot: customVault) == "https://selfhosted.example.com")

        try customStore.dismissLegacyPostgresSyncURL(vaultRoot: customVault)
        #expect(try customStore.pendingLegacyPostgresSyncURL(vaultRoot: customVault) == nil)
        #expect(try customStore.resolvePostgresSyncURL(vaultRoot: customVault) == nil)
    }

    @Test("Static sync JWTs and cached exchanged JWTs are isolated by normalized endpoint origin")
    func originKeyedJwtIsolation() async throws {
        let keychain = InMemoryKeychain()
        try PostgresSyncCredentials.saveToken("token-a", forEndpoint: "https://a.example.com/path", to: keychain)
        #expect(try PostgresSyncCredentials.loadToken(from: keychain, forEndpoint: "https://A.EXAMPLE.COM:443/") == "token-a")
        #expect(try PostgresSyncCredentials.loadToken(from: keychain, forEndpoint: "https://b.example.com") == nil)
        #expect(try PostgresSyncCredentials.loadToken(from: keychain, forEndpoint: "https://a.example.com:8443") == nil)

        // Legacy unscoped "jwt" applies only to built-in default endpoint
        try keychain.setPassword(service: PostgresSyncCredentials.service, account: PostgresSyncCredentials.account, value: "legacy-default")
        #expect(try PostgresSyncCredentials.loadToken(from: keychain, forEndpoint: PostgresSyncDefaults.defaultEndpoint) == "legacy-default")
        #expect(try PostgresSyncCredentials.loadToken(from: keychain, forEndpoint: "https://b.example.com") == nil)

        actor StaticGoogleTokens: GoogleDriveAccessTokenProviding {
            func accessToken() async throws -> String { "ya29.test" }
            func forceRefresh() async throws -> String { "ya29.test" }
        }
        final class HostEchoTransport: HTTPTransport, @unchecked Sendable {
            private let lock = NSLock()
            var hosts: [String] = []
            func send(_ request: HTTPRequest) async throws -> HTTPResponse {
                let host = request.url.host ?? "unknown"
                lock.withLock { hosts.append(host) }
                let body = "{\"token\":\"jwt-\(host)\",\"expiresIn\":3600}"
                return HTTPResponse(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
            }
        }

        let transport = HostEchoTransport()
        let google = StaticGoogleTokens()
        let providerA = GoogleOAuthPostgresTokenProvider(
            endpoint: URL(string: "https://a.example.com")!,
            googleTokenProvider: google,
            transport: transport,
            keychain: keychain
        )
        let providerB = GoogleOAuthPostgresTokenProvider(
            endpoint: URL(string: "https://b.example.com")!,
            googleTokenProvider: google,
            transport: transport,
            keychain: keychain
        )
        #expect(try await providerA.bearerToken(forceRefresh: false) == "jwt-a.example.com")
        #expect(try await providerB.bearerToken(forceRefresh: false) == "jwt-b.example.com")
        #expect(transport.hosts == ["a.example.com", "b.example.com"])
    }

    @Test("Round-trip push, pull, FTS5 indexing, conflict resolution, and soft-delete")
    func fullRoundTrip() async throws {
        let vaultA = try makeTempVault(name: "vaultA")
        let vaultB = try makeTempVault(name: "vaultB")
        defer {
            try? FileManager.default.removeItem(at: vaultA)
            try? FileManager.default.removeItem(at: vaultB)
        }

        let transport = MockPostgRESTTransport()
        let client = try PostgresSyncClient(
            endpoint: "https://quillore-sync.nullskymc.site",
            token: "test-jwt-token",
            transport: transport
        )

        let storeA = try LibraryStore(vaultRoot: vaultA)
        try storeA.database.write { db in
            try db.execute(
                sql: "INSERT INTO collections (zotero_key, name, version, sync_state, updated_at) VALUES (?, ?, 0, 'dirty', 1000)",
                arguments: ["COL00001", "Transformers"]
            )
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, creators_json, year, folder_rel_path,
                    raw_zotero_json, starred, read_status, version, sync_state, created_at, updated_at
                ) VALUES (?, 'journalArticle', 'Attention Is All You Need', ?, 2017, 'library/ITM00001', '{}', 1, 'reading', 0, 'dirty', 1000, 1000)
                """,
                arguments: ["ITM00001", "[{\"firstName\":\"Ashish\",\"lastName\":\"Vaswani\",\"creatorType\":\"author\"}]"]
            )
            try db.execute(
                sql: "INSERT INTO collection_items (collection_key, item_key) VALUES ('COL00001', 'ITM00001')"
            )
            try db.execute(sql: "INSERT INTO tags (name) VALUES ('nlp')")
            try db.execute(sql: "INSERT INTO item_tags (item_key, tag_name, tag_type) VALUES ('ITM00001', 'nlp', 0)")
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, rel_path, sha256, size_bytes,
                    remote_backend, remote_object_key, last_read_page, version, sync_state, updated_at
                ) VALUES ('ATT00001', 'ITM00001', 'paper.pdf', 'library/ITM00001/paper.pdf', 'abc123', 42, 's3', 'blobs/ab/abc123', 4, 0, 'dirty', 1000)
                """
            )
            try db.execute(
                sql: "INSERT INTO notes (zotero_key, parent_item_key, title, markdown, version, sync_state, updated_at) VALUES ('NOT00001', 'ITM00001', 'Summary', 'Great paper', 0, 'dirty', 1000)"
            )
            try db.execute(
                sql: """
                INSERT INTO annotations (
                    zotero_key, attachment_key, parent_item_key, annotation_type, color,
                    page_index, text, position_json, sort_index, version, sync_state, updated_at
                ) VALUES ('ANN00001', 'ATT00001', 'ITM00001', 'highlight', '#ffd400', 1, 'scaled dot product', '{"rects":[[1,2,3,4]]}', '00001|000000|00002', 0, 'dirty', 1000)
                """
            )
        }

        // Push from Vault A
        let pushReport = try await PostgresMetadataSync.push(vaultRoot: vaultA, client: client)
        #expect(pushReport.pushed == 5)
        #expect(pushReport.localSeq == 5)

        // Vault A rows should now be marked synced
        let dirtyLeft = try storeA.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM items WHERE sync_state = 'dirty'") ?? -1
        }
        #expect(dirtyLeft == 0)

        // Pull into Vault B
        let pullReport = try await PostgresMetadataSync.pull(vaultRoot: vaultB, client: client)
        #expect(pullReport.pulled.collections == 1)
        #expect(pullReport.pulled.items == 1)
        #expect(pullReport.pulled.attachments == 1)
        #expect(pullReport.pulled.annotations == 1)
        #expect(pullReport.localSeq == 5)

        let storeB = try LibraryStore(vaultRoot: vaultB)
        let bCheck = try storeB.database.read { db -> (String?, Int?, Int, Int, String?) in
            let title = try String.fetchOne(db, sql: "SELECT title FROM items WHERE zotero_key = 'ITM00001'")
            let lastPage = try Int.fetchOne(db, sql: "SELECT last_read_page FROM attachments WHERE zotero_key = 'ATT00001'")
            let ftsHits = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fts_items WHERE fts_items MATCH 'attention'") ?? 0
            let tagCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item_tags WHERE item_key = 'ITM00001' AND tag_name = 'nlp'") ?? 0
            let noteMD = try String.fetchOne(db, sql: "SELECT markdown FROM notes WHERE zotero_key = 'NOT00001'")
            return (title, lastPage, ftsHits, tagCount, noteMD)
        }
        #expect(bCheck.0 == "Attention Is All You Need")
        #expect(bCheck.1 == 4)
        #expect(bCheck.2 == 1)
        #expect(bCheck.3 == 1)
        #expect(bCheck.4 == "Great paper")

        // Vault A updates item at t=2000; Vault B sends stale update at t=500 -> conflict resolves to Vault A's title
        try storeA.database.write { db in
            try db.execute(sql: "UPDATE items SET title = 'Updated Title', sync_state = 'dirty', updated_at = 2000 WHERE zotero_key = 'ITM00001'")
        }
        _ = try await PostgresMetadataSync.push(vaultRoot: vaultA, client: client)

        try storeB.database.write { db in
            try db.execute(sql: "UPDATE items SET title = 'Stale Title', version = 0, sync_state = 'dirty', updated_at = 500 WHERE zotero_key = 'ITM00001'")
        }
        let conflictPush = try await PostgresMetadataSync.push(vaultRoot: vaultB, client: client)
        #expect(conflictPush.pushed == 0)
        #expect(conflictPush.pulled.items == 1)
        let resolvedTitle = try storeB.database.read { db in
            try String.fetchOne(db, sql: "SELECT title FROM items WHERE zotero_key = 'ITM00001'")
        }
        #expect(resolvedTitle == "Updated Title")

        // Vault A soft-deletes note via sync_outbox -> Vault B pulls deletion
        try storeA.database.write { db in
            try db.execute(sql: "DELETE FROM notes WHERE zotero_key = 'NOT00001'")
            try db.execute(
                sql: "INSERT INTO sync_outbox (entity_type, entity_key, operation, write_token, created_at) VALUES ('note', 'NOT00001', 'delete', '0123456789abcdef0123456789abcdef', 3000)"
            )
        }
        let delPush = try await PostgresMetadataSync.push(vaultRoot: vaultA, client: client, clock: FixedSyncClock(instant: Date(timeIntervalSince1970: 3)))
        #expect(delPush.pushed == 1)

        let delPull = try await PostgresMetadataSync.pull(vaultRoot: vaultB, client: client)
        #expect(delPull.pulled.deleted == 1)
        let noteCountB = try storeB.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM notes WHERE zotero_key = 'NOT00001'") ?? -1
        }
        #expect(noteCountB == 0)
    }

    @Test("PostgresSyncClient surfaces HTTP 401 errors")
    func clientRejectsUnauthorized() async throws {
        let transport = MockPostgRESTTransport(expectedToken: "real-token")
        let client = try PostgresSyncClient(
            endpoint: "https://quillore-sync.nullskymc.site",
            token: "wrong-token",
            transport: transport
        )
        await #expect(throws: PostgresSyncError.self) {
            _ = try await client.status()
        }
    }

    @Test("GoogleOAuthPostgresTokenProvider exchanges token, caches JWT, and refreshes on 401")
    func googleOAuthExchangeAndRefresh() async throws {
        actor FakeGoogleTokens: GoogleDriveAccessTokenProviding {
            var count = 0
            func accessToken() async throws -> String {
                count += 1
                return "ya29.google-token-\(count)"
            }
            func forceRefresh() async throws -> String {
                count += 1
                return "ya29.google-token-\(count)"
            }
        }

        final class ExchangeMockTransport: HTTPTransport, @unchecked Sendable {
            private let lock = NSLock()
            var exchangeCount = 0
            var expiredFirstJWT = false

            func send(_ request: HTTPRequest) async throws -> HTTPResponse {
                lock.withLock {
                    if request.url.path.hasSuffix("/auth/google") {
                        exchangeCount += 1
                        let jwt = "minted-jwt-\(exchangeCount)"
                        let body = "{\"token\":\"\(jwt)\",\"expiresIn\":3600,\"userId\":\"google:12345\"}"
                        return HTTPResponse(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
                    }
                    if request.url.path.hasSuffix("/rpc/sync_status") {
                        let auth = request.header("Authorization") ?? ""
                        if auth == "Bearer minted-jwt-1" && !expiredFirstJWT {
                            expiredFirstJWT = true
                            return HTTPResponse(statusCode: 401, body: Data("{\"message\":\"jwt expired\"}".utf8))
                        }
                        let body = "{\"schemaVersion\":2,\"userId\":\"google:12345\",\"latestSeq\":9,\"serverTimeMs\":1766280000000}"
                        return HTTPResponse(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
                    }
                    return HTTPResponse(statusCode: 404, body: Data())
                }
            }
        }

        let transport = ExchangeMockTransport()
        let google = FakeGoogleTokens()
        let keychain = InMemoryKeychain()
        let provider = GoogleOAuthPostgresTokenProvider(
            endpoint: URL(string: "https://quillore-sync.nullskymc.site")!,
            googleTokenProvider: google,
            transport: transport,
            keychain: keychain
        )
        let client = PostgresSyncClient(
            baseURL: URL(string: "https://quillore-sync.nullskymc.site")!,
            tokenProvider: provider,
            transport: transport
        )
        #expect(client.authMode == "google")

        let status = try await client.status()
        #expect(status.schemaVersion == 2)
        #expect(status.userId == "google:12345")
        #expect(status.latestSeq == 9)
        #expect(transport.exchangeCount == 2)

        // Cached JWT is reused on subsequent call (no extra /auth/google round-trip)
        _ = try await client.status()
        #expect(transport.exchangeCount == 2)

        // A new provider instance sharing the same keychain reuses the persisted JWT
        let secondProvider = GoogleOAuthPostgresTokenProvider(
            endpoint: URL(string: "https://quillore-sync.nullskymc.site")!,
            googleTokenProvider: google,
            transport: transport,
            keychain: keychain
        )
        let secondClient = PostgresSyncClient(
            baseURL: URL(string: "https://quillore-sync.nullskymc.site")!,
            tokenProvider: secondProvider,
            transport: transport
        )
        _ = try await secondClient.status()
        #expect(transport.exchangeCount == 2)
    }

    @Test("GoogleOAuthPostgresTokenProvider does not retry on client_id_not_allowed (403 or 401)")
    func googleOAuthDoesNotRetryOnUnauthorizedClient() async throws {
        for statusCode in [403, 401] {
            actor CountingGoogleTokens: GoogleDriveAccessTokenProviding {
                var accessCalls = 0
                var forceRefreshCalls = 0
                func accessToken() async throws -> String {
                    accessCalls += 1
                    return "ya29.custom-client-token"
                }
                func forceRefresh() async throws -> String {
                    forceRefreshCalls += 1
                    return "ya29.refreshed-token"
                }
            }

            final class RejectClientTransport: HTTPTransport, @unchecked Sendable {
                private let lock = NSLock()
                let statusCode: Int
                var exchangeCount = 0

                init(statusCode: Int) {
                    self.statusCode = statusCode
                }

                func send(_ request: HTTPRequest) async throws -> HTTPResponse {
                    lock.withLock {
                        exchangeCount += 1
                        return HTTPResponse(
                            statusCode: statusCode,
                            headers: ["Content-Type": "application/json"],
                            body: Data("{\"error\":\"client_id_not_allowed\"}".utf8)
                        )
                    }
                }
            }

            let transport = RejectClientTransport(statusCode: statusCode)
            let google = CountingGoogleTokens()
            let provider = GoogleOAuthPostgresTokenProvider(
                endpoint: URL(string: "https://quillore-sync.nullskymc.site")!,
                googleTokenProvider: google,
                transport: transport
            )

            do {
                _ = try await provider.bearerToken(forceRefresh: false)
                Issue.record("Expected PostgresSyncError.unauthorizedOAuthClient for HTTP \(statusCode)")
            } catch let error as PostgresSyncError {
                #expect(error == .unauthorizedOAuthClient)
                #expect(error.description.contains("built-in"))
                #expect(error.description.contains("ALLOWED_GOOGLE_CLIENT_IDS"))
                #expect(error.description.contains("static sync token"))
            }

            #expect(await google.accessCalls == 1)
            #expect(await google.forceRefreshCalls == 0)
            #expect(transport.exchangeCount == 1)
        }
    }

    @Test("PostgresMetadataSync pull normalizes existing local attachments to present, preserves dirty/present, and projects symlinks")
    func pullNormalizesLocalStateAndProjectsSymlinks() async throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("quillore-pg-symlink-\(UUID().uuidString)", isDirectory: true)
        let vaultA = tempRoot.appendingPathComponent("vaultA", isDirectory: true)
        let vaultB = tempRoot.appendingPathComponent("vaultB", isDirectory: true)
        try fm.createDirectory(at: vaultA, withIntermediateDirectories: true)
        try fm.createDirectory(at: vaultB, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let transport = MockPostgRESTTransport()
        let client = try PostgresSyncClient(
            endpoint: "https://quillore-sync.nullskymc.site",
            token: "test-jwt-token",
            transport: transport
        )

        let storeA = try LibraryStore(vaultRoot: vaultA)
        let folder = "library/2026_Yao_TauBench [ITM00001]"
        let relPath = "\(folder)/paper.pdf"
        try storeA.database.write { db in
            try db.execute(
                sql: "INSERT INTO collections (zotero_key, name, version, sync_state, updated_at) VALUES ('COL00001', 'Benchmarks', 0, 'dirty', 1000)"
            )
            try db.execute(
                sql: """
                INSERT INTO items (zotero_key, item_type, title, year, creators_json, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
                VALUES ('ITM00001', 'conferencePaper', 'TauBench', 2026, '[{"creatorType":"author","firstName":"Shunyu","lastName":"Yao"}]', ?, '{}', 0, 'dirty', 1000, 1000)
                """,
                arguments: [folder]
            )
            try db.execute(
                sql: "INSERT INTO collection_items (collection_key, item_key) VALUES ('COL00001', 'ITM00001')"
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, local_state, zotero_link_mode, version, sync_state, updated_at)
                VALUES ('ATT00001', 'ITM00001', 'paper.pdf', 'application/pdf', ?, 'present', 'imported_file', 0, 'dirty', 1000)
                """,
                arguments: [relPath]
            )
        }
        _ = try await PostgresMetadataSync.push(vaultRoot: vaultA, client: client)

        // Pre-populate PDF on vaultB before first pull
        let pdfURL = vaultB.appendingPathComponent(relPath)
        try fm.createDirectory(at: pdfURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("%PDF-1.4\n".utf8).write(to: pdfURL)

        let firstPull = try await PostgresMetadataSync.pull(vaultRoot: vaultB, client: client)
        #expect(firstPull.pulled.attachments == 1)

        let storeB = try LibraryStore(vaultRoot: vaultB)
        let stateAfterFirstPull = try storeB.database.read { db in
            try String.fetchOne(db, sql: "SELECT local_state FROM attachments WHERE zotero_key = 'ATT00001'")
        }
        #expect(stateAfterFirstPull == "present")

        let doctorAfterFirstPull = try VaultDoctor.run(vaultRoot: vaultB, keychain: InMemoryKeychain())
        let symlinksCheck = doctorAfterFirstPull.checks.first { $0.name == "symlinks" }
        #expect(symlinksCheck?.status == .ok, "Expected projected collection symlink, got: \(symlinksCheck?.message ?? "nil")")

        // Subsequent pull must preserve 'dirty' and upgrade legacy 'local' to 'present'
        try storeB.database.write { db in
            try db.execute(sql: "UPDATE attachments SET local_state = 'dirty' WHERE zotero_key = 'ATT00001'")
        }
        try storeA.database.write { db in
            try db.execute(sql: "UPDATE attachments SET last_read_page = 3, sync_state = 'dirty', updated_at = 2000 WHERE zotero_key = 'ATT00001'")
        }
        _ = try await PostgresMetadataSync.push(vaultRoot: vaultA, client: client)
        _ = try await PostgresMetadataSync.pull(vaultRoot: vaultB, client: client)
        let stateAfterDirtyPull = try storeB.database.read { db in
            try String.fetchOne(db, sql: "SELECT local_state FROM attachments WHERE zotero_key = 'ATT00001'")
        }
        #expect(stateAfterDirtyPull == "dirty")

        try storeB.database.write { db in
            try db.execute(sql: "UPDATE attachments SET local_state = 'local' WHERE zotero_key = 'ATT00001'")
        }
        try storeA.database.write { db in
            try db.execute(sql: "UPDATE attachments SET last_read_page = 4, sync_state = 'dirty', updated_at = 3000 WHERE zotero_key = 'ATT00001'")
        }
        _ = try await PostgresMetadataSync.push(vaultRoot: vaultA, client: client)
        _ = try await PostgresMetadataSync.pull(vaultRoot: vaultB, client: client)
        let stateAfterLegacyPull = try storeB.database.read { db in
            try String.fetchOne(db, sql: "SELECT local_state FROM attachments WHERE zotero_key = 'ATT00001'")
        }
        #expect(stateAfterLegacyPull == "present")
    }
}
