import Foundation
import XCTest
@testable import QuilloreCore

enum SyncTestDirectory {
    static func make() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("QuilloreSync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

struct ScriptedTransportError: Error, CustomStringConvertible {
    var message: String
    var description: String { message }
}

final class ScriptedHTTPTransport: HTTPTransport, @unchecked Sendable {
    struct Step: Sendable {
        var status: Int
        var headers: [String: String]
        var body: Data

        init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
            self.status = status
            self.headers = headers
            self.body = body
        }

        init(status: Int, headers: [String: String] = [:], text: String) {
            self.init(status: status, headers: headers, body: Data(text.utf8))
        }
    }

    private let lock = NSLock()
    private var steps: [Step]
    private var requests: [HTTPRequest] = []

    init(_ steps: [Step]) {
        self.steps = steps
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try dequeue(request)
    }

    private func dequeue(_ request: HTTPRequest) throws -> HTTPResponse {
        lock.lock()
        defer { lock.unlock() }
        requests.append(request)
        guard !steps.isEmpty else {
            throw ScriptedTransportError(message: "unexpected \(request.method) \(request.url.absoluteString)")
        }
        let step = steps.removeFirst()
        return HTTPResponse(statusCode: step.status, headers: step.headers, body: step.body)
    }

    func recorded() -> [HTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }
}

final class RecordingSleeper: RetrySleeper, @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: [Int] = []

    func sleep(seconds: Int) async throws {
        record(seconds)
    }

    private func record(_ seconds: Int) {
        lock.lock()
        self.seconds.append(seconds)
        lock.unlock()
    }

    func recorded() -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        return seconds
    }
}

func syncFixedDate() -> Date {
    var components = DateComponents()
    components.calendar = Calendar(identifier: .gregorian)
    components.timeZone = TimeZone(secondsFromGMT: 0)
    components.year = 2015
    components.month = 8
    components.day = 30
    components.hour = 12
    components.minute = 36
    components.second = 0
    return components.date!
}

func syncSnapshot(
    title: String = "Tent",
    year: String? = "2021",
    tags: [String] = [],
    note: String = "",
    comment: String? = nil,
    modifiedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
) -> ItemFieldSnapshot {
    ItemFieldSnapshot(
        title: title,
        year: year,
        doi: "10.0000/example",
        venue: "arXiv",
        tags: tags,
        noteMarkdown: note,
        annotationComment: comment,
        modifiedAt: modifiedAt
    )
}
