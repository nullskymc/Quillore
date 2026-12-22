import Foundation
import QuilloreCore

struct FixedIngestKeys: IngestKeyGenerator {
    var key = "8WZPBSM7"
    func nextKey() -> String { key }
}

func ingestService(
    _ transport: any HTTPTransport,
    sleeper: any RetrySleeper = ImmediateRetrySleeper(),
    clock: any SyncClock = FixedSyncClock(instant: syncFixedDate()),
    options: IngestOptions = IngestOptions(),
    hostValidator: IngestPublicHostValidator = IngestPublicHostValidator(resolveHost: { _ in ["93.184.216.34"] })
) -> IngestService {
    IngestService(
        transport: transport,
        sleeper: sleeper,
        clock: clock,
        keys: FixedIngestKeys(),
        options: options,
        hostValidator: hostValidator
    )
}

func ingestObject(_ item: ZoteroItemData) throws -> [String: Any] {
    let data = try item.encodedJSON()
    let object = try JSONSerialization.jsonObject(with: data)
    return object as? [String: Any] ?? [:]
}

struct IngestRoute: Sendable {
    var contains: String
    var status: Int
    var headers: [String: String]
    var body: Data

    init(_ contains: String, status: Int = 200, headers: [String: String] = [:], text: String) {
        self.contains = contains
        self.status = status
        self.headers = headers
        self.body = Data(text.utf8)
    }

    init(_ contains: String, status: Int = 200, headers: [String: String] = [:], body: Data) {
        self.contains = contains
        self.status = status
        self.headers = headers
        self.body = body
    }
}

final class IngestRouter: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var routes: [IngestRoute]
    private var requests: [HTTPRequest] = []

    init(_ routes: [IngestRoute]) {
        self.routes = routes
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let routes = remember(request)
        for route in routes where request.url.absoluteString.contains(route.contains) {
            return HTTPResponse(statusCode: route.status, headers: route.headers, body: route.body)
        }
        throw IngestRouterError("unexpected \(request.method) \(request.url.absoluteString)")
    }

    private func remember(_ request: HTTPRequest) -> [IngestRoute] {
        lock.lock()
        defer { lock.unlock() }
        requests.append(request)
        return routes
    }

    func recorded() -> [HTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }
}

struct IngestRouterError: Error, CustomStringConvertible {
    var message: String
    var description: String { message }
    init(_ message: String) { self.message = message }
}

func ingestTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("quillore-ingest-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
