import Foundation
import Testing
@testable import QuilloreCore

@Suite("Remote search server, client, and fallback")
struct RemoteSearchTests {
    @Test func loopbackServerAuthSearchIdleReleaseAndErrors() async throws {
        let root = try makeSampleVault()
        defer { try? FileManager.default.removeItem(at: root) }

        let dim = EmbeddingContract.vectorDimension
        var mutableVec = [Float](repeating: 0, count: dim)
        mutableVec[0] = 1
        let queryVec = mutableVec
        let embedder = StaticTestEmbedder(vector: queryVec)

        let service = QuilloreSearchService(
            loadTextEmbedder: { embedder },
            idle: .milliseconds(120),
            remoteConfigurationProvider: { nil }
        )
        let serverConfig = RemoteSearchServerConfiguration(
            host: "127.0.0.1",
            port: 0,
            vaultRoot: root,
            bearerToken: "secret-token-123",
            idleTimeout: .milliseconds(120)
        )
        let server = RemoteSearchServer(configuration: serverConfig, searchService: service)
        let port = try await server.start()
        defer {
            Task { await server.stop() }
        }

        let endpoint = URL(string: "http://127.0.0.1:\(port)")!
        let validConfig = RemoteSearchConfiguration(
            endpointURL: endpoint,
            token: "secret-token-123",
            policy: .remote,
            timeout: 3.0
        )
        let client = RemoteSearchClient(configuration: validConfig)

        let coldHealth = try await client.healthz()
        #expect(coldHealth.status == "ok")
        #expect(coldHealth.modelLoaded == false)
        #expect(coldHealth.matrixLoaded == false)

        // Missing / wrong token -> 401
        let wrongClient = RemoteSearchClient(
            configuration: RemoteSearchConfiguration(endpointURL: endpoint, token: "wrong-token", timeout: 3.0)
        )
        await #expect(throws: RemoteSearchError.unauthorized) {
            _ = try await wrongClient.search(RemoteSearchParams(query: "entropy", mode: .hybrid, top: 5))
        }

        let noAuthRequest = HTTPRequest(
            method: "POST",
            url: validConfig.rpcURL,
            headers: ["Content-Type": "application/json"],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"health.ping\"}".utf8)
        )
        let noAuthResp = try await URLSessionHTTPTransport(timeout: 3, resourceTimeout: 3).send(noAuthRequest)
        #expect(noAuthResp.statusCode == 401)

        // Valid hybrid & semantic queries
        let hybrid = try await client.search(RemoteSearchParams(query: "entropy", mode: .hybrid, top: 5))
        #expect(hybrid.mode == "hybrid")
        #expect(hybrid.results.first?.itemKey == "ITEM0001")
        #expect(hybrid.results.first?.passages.isEmpty == false)

        let semantic = try await client.search(RemoteSearchParams(query: "entropy", mode: .semantic, top: 5))
        #expect(semantic.mode == "semantic")
        #expect(semantic.results.first?.itemKey == "ITEM0001")

        let warmHealth = try await client.healthz()
        #expect(warmHealth.modelLoaded == true)
        #expect(warmHealth.matrixLoaded == true)

        // Wait for idle timeout to unload model and matrix
        try await Task.sleep(for: .milliseconds(250))
        let releasedHealth = try await client.healthz()
        #expect(releasedHealth.modelLoaded == false)
        #expect(releasedHealth.matrixLoaded == false)

        // Unknown method -> -32601
        let transport = URLSessionHTTPTransport(timeout: 3, resourceTimeout: 3)
        let unknownMethodResp = try await transport.send(
            HTTPRequest(
                method: "POST",
                url: validConfig.rpcURL,
                headers: [
                    "Content-Type": "application/json",
                    "Authorization": "Bearer secret-token-123",
                ],
                body: Data("{\"jsonrpc\":\"2.0\",\"id\":\"abc\",\"method\":\"unknown.method\"}".utf8)
            )
        )
        #expect(unknownMethodResp.statusCode == 200)
        let unknownDecoded = try JSONDecoder().decode(JSONRPCResponse<RemoteSearchResult>.self, from: unknownMethodResp.body)
        #expect(unknownDecoded.error?.code == JSONRPCErrorObject.methodNotFound)
        #expect(unknownDecoded.id == .string("abc"))

        // Invalid JSON -> -32700
        let invalidJSONResp = try await transport.send(
            HTTPRequest(
                method: "POST",
                url: validConfig.rpcURL,
                headers: [
                    "Content-Type": "application/json",
                    "Authorization": "Bearer secret-token-123",
                ],
                body: Data("{not-json".utf8)
            )
        )
        #expect(invalidJSONResp.statusCode == 200)
        let parseDecoded = try JSONDecoder().decode(JSONRPCResponse<RemoteSearchResult>.self, from: invalidJSONResp.body)
        #expect(parseDecoded.error?.code == JSONRPCErrorObject.parseError)

        await server.stop()
    }

    @Test func searchServiceRoutesHybridSemanticRemotelyAndKeepsLexicalLocal() async throws {
        let clientRoot = try makeSampleVault()
        defer { try? FileManager.default.removeItem(at: clientRoot) }

        let remoteRoot = try makeSampleVault(folderPrefix: "remote-host")
        defer { try? FileManager.default.removeItem(at: remoteRoot) }

        let dim = EmbeddingContract.vectorDimension
        var mutableVec = [Float](repeating: 0, count: dim)
        mutableVec[0] = 1
        let queryVec = mutableVec

        let serverService = QuilloreSearchService(
            loadTextEmbedder: { StaticTestEmbedder(vector: queryVec) },
            idle: .seconds(60),
            remoteConfigurationProvider: { nil }
        )
        let server = RemoteSearchServer(
            configuration: RemoteSearchServerConfiguration(
                host: "127.0.0.1",
                port: 0,
                vaultRoot: remoteRoot,
                bearerToken: "tok-route"
            ),
            searchService: serverService
        )
        let port = try await server.start()
        defer {
            Task { await server.stop() }
        }

        let localEmbedderCounter = RemoteTestCounter()
        let remoteConfig = RemoteSearchConfiguration(
            endpointURL: URL(string: "http://127.0.0.1:\(port)")!,
            token: "tok-route",
            policy: .remote,
            timeout: 3.0
        )
        let countingTransport = CountingHTTPTransport(inner: URLSessionHTTPTransport(timeout: 3, resourceTimeout: 3))

        let clientService = QuilloreSearchService(
            loadTextEmbedder: {
                await localEmbedderCounter.increment()
                return StaticTestEmbedder(vector: queryVec)
            },
            idle: .seconds(60),
            remoteConfigurationProvider: { remoteConfig },
            remoteTransportFactory: { _ in countingTransport }
        )

        // Hybrid routes remotely and localizes folderPath to clientRoot
        let hybrid = try await clientService.search(vaultRoot: clientRoot, query: "entropy", mode: .hybrid, top: 5)
        #expect(hybrid.source == .remote)
        #expect(hybrid.response.mode == "hybrid")
        #expect(hybrid.response.results.first?.itemKey == "ITEM0001")
        let expectedLocalFolder = clientRoot.appendingPathComponent("library/ITEM0001").standardizedFileURL.path
        #expect(hybrid.response.results.first?.folderPath == expectedLocalFolder)
        #expect(await countingTransport.callCount == 1)
        #expect(await localEmbedderCounter.count == 0)

        // Semantic routes remotely too (also verify App query() path)
        let appResponse = try await clientService.query(vaultRoot: clientRoot, query: "entropy", mode: .semantic, top: 5)
        #expect(appResponse.mode == "semantic")
        #expect(appResponse.results.first?.itemKey == "ITEM0001")
        #expect(appResponse.results.first?.attachmentKey == "ATT00001")
        #expect(await countingTransport.callCount == 2)
        #expect(await localEmbedderCounter.count == 0)

        // Lexical never hits remote server
        let lexical = try await clientService.search(vaultRoot: clientRoot, query: "entropy", mode: .lexical, top: 5)
        #expect(lexical.source == .local)
        #expect(lexical.response.mode == "lexical")
        #expect(lexical.response.results.first?.itemKey == "ITEM0001")
        #expect(await countingTransport.callCount == 2)
        #expect(await localEmbedderCounter.count == 0)

        await server.stop()
    }

    @Test func searchServiceFallsBackToLocalLexicalOnTimeoutOrUnreachable() async throws {
        let root = try makeSampleVault()
        defer { try? FileManager.default.removeItem(at: root) }

        let localEmbedderCounter = RemoteTestCounter()
        let remoteConfig = RemoteSearchConfiguration(
            endpointURL: URL(string: "http://127.0.0.1:19999")!,
            token: "tok-fallback",
            policy: .remote,
            timeout: 3.0
        )

        let timeoutService = QuilloreSearchService(
            loadTextEmbedder: {
                await localEmbedderCounter.increment()
                throw EmbedderError.modelNotFound("/should-not-be-called")
            },
            idle: .seconds(60),
            remoteConfigurationProvider: { remoteConfig },
            remoteTransportFactory: { _ in FailingHTTPTransport(error: URLError(.timedOut)) }
        )

        let cliResult = try await timeoutService.search(
            vaultRoot: root,
            query: "entropy",
            mode: .hybrid,
            top: 5,
            fallbackToLocalLexicalOnEmbedderError: false
        )
        #expect(cliResult.source == .localLexicalFallback)
        #expect(cliResult.response.mode == "lexical")
        #expect(cliResult.response.results.first?.itemKey == "ITEM0001")
        #expect(cliResult.warning?.contains("超时") == true)
        #expect(await localEmbedderCounter.count == 0)

        let unreachableService = QuilloreSearchService(
            loadTextEmbedder: {
                await localEmbedderCounter.increment()
                throw EmbedderError.modelNotFound("/should-not-be-called")
            },
            idle: .seconds(60),
            remoteConfigurationProvider: { remoteConfig },
            remoteTransportFactory: { _ in FailingHTTPTransport(error: URLError(.cannotConnectToHost)) }
        )

        let bridgeResult = try await unreachableService.query(
            vaultRoot: root,
            query: "entropy",
            mode: .semantic,
            top: 5
        )
        #expect(bridgeResult.mode == "lexical")
        #expect(bridgeResult.results.first?.itemKey == "ITEM0001")
        #expect(bridgeResult.warning?.contains("不可达") == true)
        #expect(await localEmbedderCounter.count == 0)
    }

    @Test func configLoadAndEnvOverrides() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-remote-config-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let configStore = QuilloreUserConfigStore(directory: dir)
        let credentials = FileCredentialStore(directory: dir)
        try credentials.setPassword(
            service: RemoteSearchConfiguration.credentialService,
            account: RemoteSearchConfiguration.credentialAccount,
            value: "stored-secret"
        )

        let configObject: [String: Any] = [
            "vaultRoot": "/tmp/vault",
            "remoteSearch": [
                "url": "http://100.64.0.10:7420",
                "policy": "remote",
                "timeoutSeconds": 3.5,
            ],
        ]
        let configData = try JSONSerialization.data(withJSONObject: configObject, options: [.prettyPrinted])
        try configData.write(to: configStore.fileURL)

        let loaded = RemoteSearchConfiguration.load(
            configStore: configStore,
            credentials: credentials,
            environment: [:]
        )
        #expect(loaded != nil)
        #expect(loaded?.rpcURL.absoluteString == "http://100.64.0.10:7420/rpc")
        #expect(loaded?.healthzURL.absoluteString == "http://100.64.0.10:7420/healthz")
        #expect(loaded?.token == "stored-secret")
        #expect(loaded?.policy == .remote)
        #expect(loaded?.timeout == 3.5)
        #expect(loaded?.isEnabled == true)

        let overridden = RemoteSearchConfiguration.load(
            configStore: configStore,
            credentials: credentials,
            environment: [
                "QUILLORE_REMOTE_URL": "http://100.64.0.99:8000/rpc",
                "QUILLORE_REMOTE_TOKEN": "env-secret",
                "QUILLORE_REMOTE_TIMEOUT": "2.0",
            ]
        )
        #expect(overridden?.rpcURL.absoluteString == "http://100.64.0.99:8000/rpc")
        #expect(overridden?.healthzURL.absoluteString == "http://100.64.0.99:8000/healthz")
        #expect(overridden?.token == "env-secret")
        #expect(overridden?.timeout == 2.0)

        let disabled = RemoteSearchConfiguration.load(
            configStore: configStore,
            credentials: credentials,
            environment: ["QUILLORE_REMOTE_POLICY": "off"]
        )
        #expect(disabled == nil)
    }

    @Test func userConfigStoreRoundTripsRemoteSearchWithoutDroppingVaultRootOrWritingSecrets() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillore-remote-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = QuilloreUserConfigStore(directory: dir)
        try store.setVaultRoot("/tmp/my-vault")
        try store.setRemoteSearchSettings(RemoteSearchStoredSettings(
            url: "http://10.1.1.5:7420",
            policy: .remote,
            timeoutSeconds: 3.0
        ))

        #expect(try store.vaultRoot() == "/tmp/my-vault")
        let loaded = try store.remoteSearchSettings()
        #expect(loaded == RemoteSearchStoredSettings(url: "http://10.1.1.5:7420", policy: .remote, timeoutSeconds: 3.0))

        let rawText = try String(contentsOf: store.fileURL, encoding: .utf8)
        #expect(!rawText.contains("token"))
    }

    @Test func launchAgentPlistRoundTripPreservesServeArguments() throws {
        let config = ServeLaunchAgentConfig(
            host: "10.1.1.5",
            port: 7420,
            idleTimeoutSeconds: 600,
            vaultPath: "/Volumes/Data/Quillore"
        )
        let data = try ServeLaunchAgentManager.plistData(
            executablePath: "/Applications/Quillore.app/Contents/Helpers/quillore",
            config: config,
            logPath: "/Users/test/Library/Logs/Quillore/serve.log"
        )
        let parsed = ServeLaunchAgentManager.parsePlist(data: data)
        #expect(parsed?.executablePath == "/Applications/Quillore.app/Contents/Helpers/quillore")
        #expect(parsed?.config == config)
    }

    private func makeSampleVault(folderPrefix: String = "quillore-remote-test") throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(folderPrefix)-\(UUID().uuidString)", isDirectory: true)
        let store = try LibraryStore(vaultRoot: root)
        let dim = EmbeddingContract.vectorDimension
        var vec = [Float](repeating: 0, count: dim)
        vec[0] = 1
        try store.database.write { db in
            try db.execute(
                sql: """
                INSERT INTO items (
                    zotero_key, item_type, title, year, folder_rel_path, raw_zotero_json, created_at, updated_at
                ) VALUES ('ITEM0001', 'preprint', 'Entropy Minimization Study', 2025, 'library/ITEM0001', '{}', 1, 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO attachments (
                    zotero_key, parent_item_key, filename, content_type, rel_path, updated_at
                ) VALUES ('ATT00001', 'ITEM0001', 'paper.pdf', 'application/pdf', 'library/ITEM0001/paper.pdf', 1)
                """
            )
            try db.execute(
                sql: """
                INSERT INTO chunks (
                    chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding
                ) VALUES ('chunk-1', 'ITEM0001', 'ATT00001', 'sha1', 4, 0, 'Entropy minimization improves test-time adaptation.', ?)
                """,
                arguments: [VectorMath.float32Data(vec)]
            )
            try db.execute(
                sql: """
                INSERT INTO fts_items (item_key, title, creators, abstract, notes, tags)
                VALUES ('ITEM0001', 'entropy minimization study', '', 'entropy minimization improves test-time adaptation', '', '')
                """
            )
            try db.execute(
                sql: """
                INSERT INTO fts_chunks (chunk_id, item_key, text_segmented)
                VALUES ('chunk-1', 'ITEM0001', 'entropy minimization improves test time adaptation')
                """
            )
        }
        return root
    }
}

private struct StaticTestEmbedder: TextEmbedder {
    let vector: [Float]

    func embed(text: String, purpose: EmbeddingPurpose) throws -> [Float] {
        vector
    }
}

private actor RemoteTestCounter {
    private(set) var count = 0

    func increment() {
        count += 1
    }
}

private actor CountingHTTPTransport: HTTPTransport {
    private let inner: any HTTPTransport
    private(set) var callCount = 0

    init(inner: any HTTPTransport) {
        self.inner = inner
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        callCount += 1
        return try await inner.send(request)
    }
}

private struct FailingHTTPTransport: HTTPTransport {
    let error: any Error

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        throw error
    }
}
