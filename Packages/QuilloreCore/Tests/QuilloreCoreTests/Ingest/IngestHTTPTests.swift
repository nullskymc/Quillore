import Foundation
import Testing
@testable import QuilloreCore

private let tinyAtom = """
<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom"><entry>
  <id>http://arxiv.org/abs/2006.10726v1</id>
  <published>2020-06-18T00:00:00Z</published>
  <title>Denoising Diffusion Probabilistic Models</title>
  <summary>Short.</summary>
  <author><name>Jonathan Ho</name></author>
</entry></feed>
"""

@Test func ingestRetries429And5xx() async throws {
    let transport = ScriptedHTTPTransport([
        .init(status: 429, headers: ["Retry-After": "3"], text: "slow"),
        .init(status: 500, text: "down"),
        .init(status: 200, text: tinyAtom),
    ])
    let sleeper = RecordingSleeper()
    let candidate = try await ingestService(transport, sleeper: sleeper).fetch("2006.10726")
    #expect(candidate.itemData.title == "Denoising Diffusion Probabilistic Models")
    #expect(sleeper.recorded() == [3, 2])
    #expect(transport.recorded().count == 3)
}

@Test func ingestStopsAfterRetryBudget() async throws {
    let transport = ScriptedHTTPTransport([
        .init(status: 503, text: "a"),
        .init(status: 503, text: "b"),
        .init(status: 503, text: "c"),
        .init(status: 503, text: "d"),
    ])
    let sleeper = RecordingSleeper()
    let options = IngestOptions(maxAttempts: 4)
    await #expect(throws: IngestError.httpStatus(code: 503, url: "https://export.arxiv.org/api/query?id_list=2006.10726", detail: "d")) {
        try await ingestService(transport, sleeper: sleeper, options: options).fetch("2006.10726")
    }
    #expect(transport.recorded().count == 4)
    #expect(sleeper.recorded() == [1, 2, 4])
}

@Test func ingestTimesOutAnAttempt() async throws {
    let options = IngestOptions(timeout: 0.05, maxAttempts: 1)
    do {
        _ = try await ingestService(HangingIngestTransport(), options: options).fetch("2006.10726")
        Issue.record("expected a timeout")
    } catch let error as IngestError {
        guard case .timedOut(let url) = error else {
            Issue.record("unexpected \(error)")
            return
        }
        #expect(url.contains("export.arxiv.org"))
    }
}

@Test func ingestRejectsNonPDFAndOversizedDownloads() async throws {
    let directory = try ingestTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let destination = directory.appendingPathComponent("paper.pdf")
    let remote = URL(string: "https://files.example/paper.pdf")!

    let text = ScriptedHTTPTransport([.init(status: 200, text: "hello")])
    await #expect(throws: IngestError.notPDFContent(remote.absoluteString)) {
        try await ingestService(text).downloadPDF(from: remote, to: destination)
    }
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    let leftovers = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    #expect(leftovers.allSatisfy { !$0.lastPathComponent.contains(".partial") })

    let tooBig = Data("%PDF-1.4 extra".utf8)
    let oversized = ScriptedHTTPTransport([.init(status: 200, body: tooBig)])
    let small = IngestOptions(maxPDFBytes: 8)
    await #expect(throws: IngestError.payloadTooLarge(limit: 8, actual: tooBig.count)) {
        try await ingestService(oversized, options: small).downloadPDF(from: remote, to: destination)
    }

    let header = ScriptedHTTPTransport([
        .init(status: 200, headers: ["Content-Length": "50000000"], body: Data("%PDF-1.4".utf8)),
    ])
    await #expect(throws: IngestError.payloadTooLarge(limit: 1024, actual: 50_000_000)) {
        try await ingestService(header, options: IngestOptions(maxPDFBytes: 1024)).downloadPDF(from: remote, to: destination)
    }
}

@Test func ingestDownloadsAPDFAtomically() async throws {
    let directory = try ingestTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let destination = directory.appendingPathComponent("paper.pdf")
    try Data("old".utf8).write(to: destination)
    let body = Data("%PDF-1.4\nhello\n".utf8)
    let transport = ScriptedHTTPTransport([
        .init(status: 429, headers: ["Retry-After": "1"], text: "later"),
        .init(status: 200, body: body),
    ])
    let sleeper = RecordingSleeper()
    let remote = URL(string: "https://files.example/paper.pdf")!
    let downloaded = try await ingestService(transport, sleeper: sleeper).downloadPDF(from: remote, to: destination)
    #expect(sleeper.recorded() == [1])
    #expect(downloaded.byteCount == Int64(body.count))
    #expect(downloaded.sha256 == ContentHash.sha256Hex(data: body))
    #expect(try Data(contentsOf: destination) == body)
    let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    #expect(names == ["paper.pdf"])
}

@Test func ingestStreamingDownloadUsesTheFileProtocol() async throws {
    let directory = try ingestTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let destination = directory.appendingPathComponent("stream.pdf")
    let body = Data("%PDF-1.4\nstream\n".utf8)
    let downloaded = try await ingestService(StreamingPDFTransport(body: body)).downloadPDF(
        from: URL(string: "https://files.example/stream.pdf")!,
        to: destination
    )
    #expect(downloaded.sha256 == ContentHash.sha256Hex(data: body))
    #expect(try Data(contentsOf: destination) == body)
}

@Test func ingestRefusesProtectedWriteTargets() async throws {
    let service = ingestService(ExplodingIngestTransport())
    let remote = URL(string: "https://example.test/a.pdf")!
    let vault = URL(fileURLWithPath: "/Volumes/Data/QuilloreVault/paper.pdf")
    let academic = URL(fileURLWithPath: "/Volumes/Data/AcademicService/paper.pdf")
    VaultGuard.withEnabled(true) {
        #expect(IngestPathGuard.refusesWrite(vault))
        #expect(IngestPathGuard.refusesWrite(academic))
    }
    VaultGuard.withEnabled(false) {
        #expect(!IngestPathGuard.refusesWrite(vault))
        #expect(!IngestPathGuard.refusesWrite(academic))
    }
    let zotero = URL(fileURLWithPath: (NSHomeDirectory() as NSString).appendingPathComponent("Zotero/paper.pdf"))
    await #expect(throws: IngestError.refusedPath(VaultGuard.standardized(url: zotero))) {
        try await service.downloadPDF(from: remote, to: zotero)
    }
}

@Test func ingestRejectsOversizedHTML() async throws {
    let html = String(repeating: "a", count: 40)
    let page = "<html><title>\(html)</title></html>"
    let transport = IngestRouter([IngestRoute("publisher.example", text: page)])
    let options = IngestOptions(maxHTMLBytes: 20, maxPDFBytes: 1_000)
    await #expect(throws: IngestError.payloadTooLarge(limit: 20, actual: page.utf8.count)) {
        try await ingestService(transport, options: options).fetch("https://publisher.example/big")
    }
}

@Test func ingestDefaultKeyIsLegal() {
    #expect(ZoteroKey.isValid(ZoteroKeyGenerator().nextKey()))
}

private final class HangingIngestTransport: HTTPTransport, @unchecked Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await Task.sleep(nanoseconds: 5_000_000_000)
        return HTTPResponse(statusCode: 200)
    }
}

private final class ExplodingIngestTransport: HTTPTransport, @unchecked Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        throw IngestRouterError("transport should not be called")
    }
}

private final class StreamingPDFTransport: IngestFileDownloading, @unchecked Sendable {
    var body: Data
    init(body: Data) { self.body = body }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        throw IngestRouterError("buffered send should not be used")
    }

    func downloadFile(_ request: HTTPRequest, to destination: URL, maximumBytes: Int) async throws -> IngestFileDownload {
        if body.count > maximumBytes {
            throw IngestError.payloadTooLarge(limit: maximumBytes, actual: body.count)
        }
        try body.write(to: destination)
        return IngestFileDownload(statusCode: 200, headers: [:], byteCount: Int64(body.count))
    }
}
