import Foundation

/// Resolves an arXiv id, DOI, URL, or local PDF into a Zotero item plus a PDF source.
///
/// The service does not archive files, write the library database, or enqueue sync.
public struct IngestService: Sendable {
    private let http: IngestHTTPClient
    private let clock: any SyncClock
    private let keys: any IngestKeyGenerator
    private let options: IngestOptions

    public init(
        transport: any HTTPTransport,
        sleeper: any RetrySleeper = TaskRetrySleeper(),
        clock: any SyncClock = SystemSyncClock(),
        keys: any IngestKeyGenerator = ZoteroKeyGenerator(),
        options: IngestOptions = IngestOptions(),
        hostValidator: IngestPublicHostValidator = .live
    ) {
        self.http = IngestHTTPClient(
            transport: transport,
            sleeper: sleeper,
            options: options,
            hostValidator: hostValidator
        )
        self.clock = clock
        self.keys = keys
        self.options = options
    }

    public func fetch(_ raw: String) async throws -> IngestCandidate {
        try await fetch(try IngestSource.parse(raw))
    }

    /// Queries Crossref / arXiv for an existing item without touching user collections, tags, notes, or attachments.
    /// When the item is missing an abstract and the primary source omits it, falls back to arXiv (if `item.arxiv` is set).
    public func proposeMetadataRefresh(for item: AppLibraryItem) async throws -> MetadataRefreshProposal {
        let candidate: IngestCandidate
        let cleanDOI = item.doi?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArxiv = item.arxiv?.trimmingCharacters(in: .whitespacesAndNewlines)
        var fallbackAbstract: String?
        var sourceLabel: String

        if let doi = cleanDOI, !doi.isEmpty, !IngestText.isDataCiteArxivDOI(doi) {
            candidate = try await fetch(.doi(doi))
            sourceLabel = candidate.provenance.source.rawValue
        } else if let arxivID = cleanArxiv, !arxivID.isEmpty {
            let parsed = IngestSource.canonicalArxivID(in: arxivID)
            let arxivCand = try await fetch(.arxiv(id: parsed?.id ?? arxivID, version: parsed?.version))
            if let discoveredDOI = arxivCand.identifiers.doi,
               !IngestText.isDataCiteArxivDOI(discoveredDOI) {
                if let doiCand = try? await fetch(.doi(discoveredDOI)) {
                    candidate = doiCand
                    sourceLabel = doiCand.provenance.source.rawValue
                    fallbackAbstract = IngestText.nilIfEmpty(arxivCand.itemData.abstractNote)
                } else {
                    candidate = arxivCand
                    sourceLabel = arxivCand.provenance.source.rawValue
                }
            } else {
                candidate = arxivCand
                sourceLabel = arxivCand.provenance.source.rawValue
            }
        } else if let doi = cleanDOI, !doi.isEmpty {
            candidate = try await fetch(.doi(doi))
            sourceLabel = candidate.provenance.source.rawValue
        } else {
            throw IngestError.invalidResponse("该文献缺少 DOI 或 arXiv ID，无法自动匹配正式发表信息")
        }

        let fetched = candidate.itemData
        var resolvedAbstract = IngestText.nilIfEmpty(fetched.abstractNote)
        let needsAbstract = item.abstract.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        if needsAbstract && resolvedAbstract == nil {
            if let fallbackAbstract {
                resolvedAbstract = fallbackAbstract
                if !sourceLabel.contains("arxiv") {
                    sourceLabel += "+arxiv"
                }
            } else if let arxivID = cleanArxiv, !arxivID.isEmpty, candidate.provenance.source != .arxiv {
                let parsed = IngestSource.canonicalArxivID(in: arxivID)
                if let arxivCand = try? await fetch(.arxiv(id: parsed?.id ?? arxivID, version: parsed?.version)),
                   let arxivAbstract = IngestText.nilIfEmpty(arxivCand.itemData.abstractNote) {
                    resolvedAbstract = arxivAbstract
                    sourceLabel += "+arxiv"
                }
            }
        }

        var patch = UpdateItemInput()
        var changes: [MetadataFieldDiff] = []

        func consider(_ field: String, current: String?, next: String?, assign: (String) -> Void) {
            let currTrim = current?.trimmingCharacters(in: .whitespacesAndNewlines)
            let nextTrim = next?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let nextVal = nextTrim, !nextVal.isEmpty else { return }
            if let currVal = currTrim, !currVal.isEmpty {
                if currVal == nextVal { return }
                let currLower = currVal.lowercased()
                let canUpgradeVenue = field == "venue" && (currLower == "arxiv" || currLower == "biorxiv" || currLower == "preprint")
                let canUpgradeType = field == "itemType" && currLower == "preprint" && nextVal != "preprint"
                let canUpgradeDOI = field == "doi" && IngestText.isDataCiteArxivDOI(currVal) && !IngestText.isDataCiteArxivDOI(nextVal)
                guard canUpgradeVenue || canUpgradeType || canUpgradeDOI else { return }
            }
            changes.append(MetadataFieldDiff(field: field, oldValue: currTrim, newValue: nextVal))
            assign(nextVal)
        }

        let fetchedVenue = fetched.publicationTitle ?? fetched.proceedingsTitle ?? fetched.bookTitle
        consider("itemType", current: item.kind, next: fetched.itemType) { patch.itemType = $0 }
        consider("venue", current: item.venue, next: fetchedVenue) { patch.venue = $0 }
        consider("doi", current: item.doi, next: fetched.DOI) { patch.doi = $0 }
        consider("publisher", current: item.publisher, next: fetched.publisher) { patch.publisher = $0 }
        consider("volume", current: item.volume, next: fetched.volume) { patch.volume = $0 }
        consider("issue", current: item.issue, next: fetched.issue) { patch.issue = $0 }
        consider("pages", current: item.pages, next: fetched.pages) { patch.pages = $0 }
        consider("url", current: item.url, next: fetched.url) { patch.url = $0 }
        consider("abstract", current: item.abstract, next: resolvedAbstract) { patch.abstract = $0 }

        if let fetchedDate = fetched.date,
           let parsedYear = PublicationYear.parse(fetchedDate),
           parsedYear > 0,
           (item.year <= 0 || (item.year != parsedYear && candidate.provenance.source == .crossref)) {
            let oldText = item.year > 0 ? String(item.year) : nil
            let newText = String(parsedYear)
            if oldText != newText {
                changes.append(MetadataFieldDiff(field: "year", oldValue: oldText, newValue: newText))
                patch.year = parsedYear
                patch.dateRaw = fetchedDate
            }
        }

        return MetadataRefreshProposal(
            itemKey: item.key,
            source: sourceLabel,
            changes: changes,
            patch: patch
        )
    }

    public func proposeMetadataRefresh(vaultRoot: URL, itemKey: String) async throws -> MetadataRefreshProposal {
        let snapshot = try LibraryStore.appSnapshot(vaultRoot: vaultRoot)
        guard let item = snapshot.items.first(where: { $0.key == itemKey }) else {
            throw LibraryError.itemNotFound(itemKey)
        }
        let needsAbstract = item.abstract.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        do {
            var proposal = try await proposeMetadataRefresh(for: item)
            if needsAbstract, proposal.patch.abstract == nil,
               let pdfAbstract = Self.extractPDFAbstract(vaultRoot: vaultRoot, item: item) {
                proposal.patch.abstract = pdfAbstract
                proposal.changes.append(MetadataFieldDiff(field: "abstract", oldValue: nil, newValue: pdfAbstract))
                if !proposal.source.contains("pdf") {
                    proposal.source += "+pdf"
                }
            }
            return proposal
        } catch {
            if needsAbstract, let pdfAbstract = Self.extractPDFAbstract(vaultRoot: vaultRoot, item: item) {
                return MetadataRefreshProposal(
                    itemKey: item.key,
                    source: "pdf",
                    changes: [MetadataFieldDiff(field: "abstract", oldValue: nil, newValue: pdfAbstract)],
                    patch: UpdateItemInput(abstract: pdfAbstract)
                )
            }
            throw error
        }
    }

    private static func extractPDFAbstract(vaultRoot: URL, item: AppLibraryItem) -> String? {
        guard let attachment = item.attachments.first(where: {
            $0.contentType == "application/pdf" && $0.localState == "present"
        }) else {
            return nil
        }
        let layout = VaultLayout(root: vaultRoot)
        guard let location = try? LibraryStore.pdfAttachment(vaultRoot: vaultRoot, key: attachment.key),
              let pdfURL = try? layout.url(relativePath: location.relativePath),
              let document = try? DocumentReader.read(url: pdfURL, pages: "1-2", maxCharacters: 20_000) else {
            return nil
        }
        return IngestPDFText.abstract(pages: document.pages.map(\.text))
    }

    public func fetch(_ source: IngestSource) async throws -> IngestCandidate {
        if options.offline {
            guard case .localPDF = source else {
                throw IngestError.invalidResponse("Offline mode only reads a local PDF")
            }
        }
        let key = keys.nextKey()
        guard ZoteroKey.isValid(key) else {
            throw IngestError.invalidResponse("Generated an illegal Zotero key")
        }
        switch source {
        case .arxiv(let id, let version):
            return try await fetchArxiv(id: id, version: version, key: key, hint: Hint(version: version))
        case .doi(let doi):
            return try await fetchDOI(doi, key: key, hint: Hint())
        case .localPDF(let url):
            return try await fetchLocalPDF(url, key: key)
        case .url(let url):
            return try await fetchRemoteURL(url, key: key)
        }
    }

    /// Downloads a remote PDF to `destination`, replacing it atomically after the bytes check out.
    public func downloadPDF(from remote: URL, to destination: URL) async throws -> IngestPDFFile {
        if IngestPathGuard.refusesWrite(destination) {
            throw IngestError.refusedPath(VaultGuard.standardized(url: destination))
        }
        try http.hostValidator.validate(remote)
        let directory = destination.deletingLastPathComponent()
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw IngestError.invalidResponse("Destination directory does not exist: \(directory.path)")
        }
        let temp = directory.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).partial")
        defer {
            if FileManager.default.fileExists(atPath: temp.path) {
                try? FileManager.default.removeItem(at: temp)
            }
        }
        try await writePDF(from: remote, to: temp)
        guard Self.startsWithPDF(temp) else {
            throw IngestError.notPDFContent(remote.absoluteString)
        }
        let size = try Self.byteCount(temp)
        if size > options.maxPDFBytes {
            throw IngestError.payloadTooLarge(limit: options.maxPDFBytes, actual: size)
        }
        let hash = try ContentHash.sha256Hex(file: temp)
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: destination)
        }
        return IngestPDFFile(url: destination, byteCount: Int64(size), sha256: hash)
    }

    private struct Hint: Sendable {
        var chain: [String] = []
        var handoff = false
        var version: String?
        var pdf: IngestPDFSource?
        var pdfHint: URL?
        var alternateDOI: String?
        var seenArxiv: Set<String> = []
        var seenDOI: Set<String> = []
    }

    private func fetchArxiv(id: String, version: String?, key: String, hint: Hint) async throws -> IngestCandidate {
        var hint = hint
        if hint.seenArxiv.contains(id.lowercased()) {
            throw IngestError.invalidResponse("Repeated arXiv lookup for \(id)")
        }
        hint.seenArxiv.insert(id.lowercased())
        guard let url = IngestEndpoints.arxivQuery(id: id, version: version ?? hint.version) else {
            throw IngestError.invalidResponse("Could not build the arXiv query for \(id)")
        }
        let response = try await http.get(url, accept: "application/atom+xml, application/xml, text/xml", maxBytes: options.maxHTMLBytes)
        let record = try IngestArxiv.parse(data: response.body, requestedID: id)
        let mapped = IngestArxiv.item(
            record: record,
            key: key,
            version: version ?? hint.version,
            alternateDOI: hint.alternateDOI
        )
        var chain = hint.chain
        chain.append("arxiv")
        let pdf = preferredPDF(mapped: mapped.pdf, hint: hint)
        return candidate(
            item: mapped.item,
            pdf: pdf,
            arxivID: record.id,
            source: .arxiv,
            redirected: hint.handoff,
            chain: chain,
            warnings: mapped.warnings,
            needsReview: false
        )
    }

    private func fetchDOI(_ doi: String, key: String, hint: Hint) async throws -> IngestCandidate {
        var hint = hint
        let normalized = IngestText.trimDOI(doi)
        if IngestText.isDataCiteArxivDOI(normalized), let arxiv = IngestSource.canonicalArxivID(in: normalized) {
            hint.handoff = true
            if hint.chain.last != "doi" { hint.chain.append("doi") }
            return try await fetchArxiv(id: arxiv.id, version: arxiv.version ?? hint.version, key: key, hint: hint)
        }
        if hint.seenDOI.contains(normalized.lowercased()) {
            throw IngestError.invalidResponse("Repeated DOI lookup for \(normalized)")
        }
        hint.seenDOI.insert(normalized.lowercased())
        do {
            guard let url = IngestEndpoints.crossrefWork(doi: normalized, mailto: options.mailto) else {
                throw IngestError.invalidResponse("Could not build the Crossref URL for \(normalized)")
            }
            let response = try await http.get(url, accept: "application/json", maxBytes: options.maxHTMLBytes)
            let work = try IngestWorkParser.crossref(data: response.body)
            return try mappedWork(work, key: key, hint: hint, source: .crossref, label: "crossref", handoff: hint.handoff)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            var fallback = hint
            fallback.chain.append("crossref")
            fallback.handoff = true
            guard let url = IngestEndpoints.doiContentNegotiation(doi: normalized) else {
                throw error
            }
            let response: HTTPResponse
            do {
                response = try await http.get(
                    url,
                    accept: "application/vnd.citationstyles.csl+json",
                    maxBytes: options.maxHTMLBytes
                )
            } catch {
                throw error
            }
            let work: IngestWork
            do {
                work = try IngestWorkParser.csl(data: response.body)
            } catch {
                throw IngestError.invalidResponse("DOI lookup failed for \(normalized)")
            }
            var mapped = try mappedWork(work, key: key, hint: fallback, source: .csl, label: "csl", handoff: true)
            mapped.warnings.insert("Crossref lookup failed; used DOI content negotiation", at: 0)
            return mapped
        }
    }

    private func fetchRemoteURL(_ url: URL, key: String) async throws -> IngestCandidate {
        let response = try await http.get(url, accept: "text/html,application/xhtml+xml,application/pdf;q=0.9,*/*;q=0.8", maxBytes: options.maxPDFBytes)
        if isPDF(response) {
            return try await fetchPDFData(response.body, source: .remote(url), fileName: url.deletingPathExtension().lastPathComponent, key: key, pageURL: url)
        }
        if response.body.count > options.maxHTMLBytes {
            throw IngestError.payloadTooLarge(limit: options.maxHTMLBytes, actual: response.body.count)
        }
        let page = IngestHTML.parse(decode(response))
        var hint = Hint(chain: ["html"], pdfHint: absoluteURL(page.pdfURL, base: url))
        if let arxiv = IngestHTMLIdentifiers.arxiv(in: page) {
            hint.handoff = true
            hint.version = arxiv.version
            hint.alternateDOI = IngestHTMLIdentifiers.doi(in: page)
            do {
                return try await fetchArxiv(id: arxiv.id, version: arxiv.version, key: key, hint: hint)
            } catch {
                hint.chain.append("arxiv")
                return webpage(page, url: url, key: key, hint: hint, warning: "arXiv lookup failed: \(error)")
            }
        }
        if let doi = IngestHTMLIdentifiers.doi(in: page) {
            hint.handoff = true
            do {
                return try await fetchDOI(doi, key: key, hint: hint)
            } catch {
                return webpage(page, url: url, key: key, hint: hint, warning: "DOI lookup failed: \(error)")
            }
        }
        return webpage(page, url: url, key: key, hint: hint, warning: nil)
    }

    private func fetchLocalPDF(_ url: URL, key: String) async throws -> IngestCandidate {
        let probe = try IngestPDFProbeReader.read(url: url)
        return try await resolveProbe(probe, pdf: .local(url), key: key)
    }

    private func fetchPDFData(_ data: Data, source: IngestPDFSource, fileName: String, key: String, pageURL: URL) async throws -> IngestCandidate {
        let probe: IngestPDFProbe
        do {
            probe = try IngestPDFProbeReader.read(data: data, fileName: fileName)
        } catch {
            var item = ZoteroItemData(key: key, itemType: "document", title: fileName.isEmpty ? pageURL.absoluteString : fileName)
            item.setField("url", pageURL.absoluteString)
            return candidate(
                item: item,
                pdf: source,
                arxivID: nil,
                source: .pdf,
                redirected: false,
                chain: ["pdf"],
                warnings: ["Could not read PDF text"],
                needsReview: true
            )
        }
        return try await resolveProbe(probe, pdf: source, key: key)
    }

    private func resolveProbe(_ probe: IngestPDFProbe, pdf: IngestPDFSource, key: String) async throws -> IngestCandidate {
        if options.offline {
            return document(
                probe,
                pdf: pdf,
                key: key,
                chain: ["pdf"],
                warning: nil,
                arxivID: probe.identity.arxiv?.id
            )
        }
        if let arxiv = probe.identity.arxiv {
            var hint = Hint(chain: ["pdf"], handoff: true, version: arxiv.version, pdf: pdf, alternateDOI: probe.identity.doi)
            do {
                return try await fetchArxiv(id: arxiv.id, version: arxiv.version, key: key, hint: hint)
            } catch {
                hint.chain.append("arxiv")
                return document(probe, pdf: pdf, key: key, chain: hint.chain, warning: "arXiv lookup failed: \(error)", arxivID: arxiv.id)
            }
        }
        if let doi = probe.identity.doi {
            var hint = Hint(chain: ["pdf"], handoff: true, pdf: pdf)
            do {
                return try await fetchDOI(doi, key: key, hint: hint)
            } catch {
                hint.chain.append("crossref")
                hint.chain.append("csl")
                return document(probe, pdf: pdf, key: key, chain: hint.chain, warning: "DOI lookup failed: \(error)", arxivID: nil)
            }
        }
        return document(probe, pdf: pdf, key: key, chain: ["pdf"], warning: nil, arxivID: nil)
    }

    private func mappedWork(
        _ work: IngestWork,
        key: String,
        hint: Hint,
        source: IngestMetadataSource,
        label: String,
        handoff: Bool
    ) throws -> IngestCandidate {
        let mapped = IngestWorkParser.map(work, key: key, pdfHint: hint.pdfHint)
        var chain = hint.chain
        chain.append(label)
        let pdf: IngestPDFSource?
        if case .local = hint.pdf {
            pdf = hint.pdf
        } else if let remote = mapped.pdf {
            pdf = .remote(remote)
        } else if let hinted = hint.pdfHint {
            pdf = .remote(hinted)
        } else {
            pdf = hint.pdf
        }
        return candidate(
            item: mapped.item,
            pdf: pdf,
            arxivID: nil,
            source: source,
            redirected: handoff,
            chain: chain,
            warnings: mapped.warnings,
            needsReview: mapped.item.title == "Untitled"
        )
    }

    private func webpage(_ page: IngestHTMLPage, url: URL, key: String, hint: Hint, warning: String?) -> IngestCandidate {
        let built = IngestHTML.webpageItem(page: page, pageURL: url, key: key, accessed: clock.now())
        var warnings = built.warnings
        if let warning { warnings.append(warning) }
        let pdf = hint.pdfHint.map(IngestPDFSource.remote)
        return candidate(
            item: built.item,
            pdf: pdf,
            arxivID: nil,
            source: .webpage,
            redirected: false,
            chain: hint.chain,
            warnings: warnings,
            needsReview: built.needsReview
        )
    }

    private func document(
        _ probe: IngestPDFProbe,
        pdf: IngestPDFSource,
        key: String,
        chain: [String],
        warning: String?,
        arxivID: String?
    ) -> IngestCandidate {
        var extra: [String] = []
        if let warning { extra.append(warning) }
        var built = IngestPDFProbeReader.documentItem(probe: probe, key: key, extraWarnings: extra)
        if let arxivID {
            built.item.setField("url", IngestEndpoints.arxivAbs(id: arxivID))
            var extraLines: [String] = []
            if let existing = built.item.extra { extraLines.append(existing) }
            extraLines.append("arXiv:\(arxivID)")
            built.item.setField("extra", extraLines.joined(separator: "\n"))
        }
        return candidate(
            item: built.item,
            pdf: pdf,
            arxivID: arxivID,
            source: .pdf,
            redirected: false,
            chain: chain,
            warnings: built.warnings,
            needsReview: true
        )
    }

    private func candidate(
        item: ZoteroItemData,
        pdf: IngestPDFSource?,
        arxivID: String?,
        source: IngestMetadataSource,
        redirected: Bool,
        chain: [String],
        warnings: [String],
        needsReview: Bool
    ) -> IngestCandidate {
        IngestCandidate(
            zoteroKey: item.key,
            itemData: item,
            pdf: pdf,
            identifiers: IngestIdentifiers(doi: item.DOI, arxivId: arxivID, url: item.url),
            provenance: IngestProvenance(source: source, redirected: redirected, chain: chain),
            warnings: warnings,
            needsReview: needsReview
        )
    }

    private func preferredPDF(mapped: URL?, hint: Hint) -> IngestPDFSource? {
        if case .local = hint.pdf { return hint.pdf }
        if let mapped { return .remote(mapped) }
        if let hinted = hint.pdfHint { return .remote(hinted) }
        return hint.pdf
    }

    private func writePDF(from remote: URL, to temp: URL) async throws {
        let request = HTTPRequest(
            method: "GET",
            url: remote,
            headers: [
                "Accept": "application/pdf,*/*;q=0.8",
                "User-Agent": options.resolvedUserAgent(),
            ]
        )
        if let downloading = http.transport as? any IngestFileDownloading {
            try await http.writeFile(downloading, request: request, to: temp, maximumBytes: options.maxPDFBytes)
            return
        }
        let response = try await http.send(request, maxBytes: options.maxPDFBytes)
        guard response.body.prefix(5) == Data("%PDF-".utf8) else {
            throw IngestError.notPDFContent(remote.absoluteString)
        }
        try response.body.write(to: temp, options: .atomic)
    }

    func absoluteURL(_ raw: String?, base: URL) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let resolved: URL?
        if let absolute = URL(string: trimmed), absolute.scheme != nil {
            resolved = absolute
        } else {
            resolved = URL(string: trimmed, relativeTo: base)?.absoluteURL
        }
        guard let resolved,
              let scheme = resolved.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              (try? http.hostValidator.validate(resolved)) != nil else {
            return nil
        }
        return resolved
    }

    private func isPDF(_ response: HTTPResponse) -> Bool {
        if let type = response.header("Content-Type")?.lowercased(), type.contains("application/pdf") {
            return true
        }
        return response.body.prefix(5) == Data("%PDF-".utf8)
    }

    private func decode(_ response: HTTPResponse) -> String {
        let type = response.header("Content-Type")?.lowercased() ?? ""
        if type.contains("iso-8859-1") || type.contains("latin1"),
           let text = String(data: response.body, encoding: .isoLatin1) {
            return text
        }
        if let text = String(data: response.body, encoding: .utf8) { return text }
        return String(decoding: response.body, as: UTF8.self)
    }

    private static func startsWithPDF(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 5)) == Data("%PDF-".utf8)
    }

    private static func byteCount(_ url: URL) throws -> Int {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        guard let size = values.fileSize else {
            throw IngestError.invalidResponse("Could not read the size of \(url.path)")
        }
        return size
    }
}

public struct MetadataFieldDiff: Codable, Equatable, Sendable {
    public var field: String
    public var oldValue: String?
    public var newValue: String?

    public init(field: String, oldValue: String?, newValue: String?) {
        self.field = field
        self.oldValue = oldValue
        self.newValue = newValue
    }
}

public struct MetadataRefreshProposal: Codable, Equatable, Sendable {
    public var itemKey: String
    public var source: String
    public var changes: [MetadataFieldDiff]
    public var patch: UpdateItemInput

    public init(itemKey: String, source: String, changes: [MetadataFieldDiff], patch: UpdateItemInput) {
        self.itemKey = itemKey
        self.source = source
        self.changes = changes
        self.patch = patch
    }
}

extension IngestHTTPClient {
    func writeFile(
        _ downloading: any IngestFileDownloading,
        request: HTTPRequest,
        to destination: URL,
        maximumBytes: Int
    ) async throws {
        try hostValidator.validate(request.url)
        var attempt = 0
        while true {
            attempt += 1
            try? FileManager.default.removeItem(at: destination)
            do {
                let result = try await withTimeout(request.url.absoluteString) {
                    try await downloading.downloadFile(request, to: destination, maximumBytes: maximumBytes)
                }
                if options.retryStatuses.contains(result.statusCode), attempt < options.maxAttempts {
                    let wait = resultHeader(result.headers, "Retry-After") ?? min(1 << (attempt - 1), 32)
                    if wait > 0 { try await sleepRetry(wait) }
                    continue
                }
                guard (200..<300).contains(result.statusCode) else {
                    throw IngestError.httpStatus(
                        code: result.statusCode,
                        url: request.url.absoluteString,
                        detail: ""
                    )
                }
                if result.byteCount > maximumBytes {
                    throw IngestError.payloadTooLarge(limit: maximumBytes, actual: Int(result.byteCount))
                }
                return
            } catch let error as IngestError {
                if case .timedOut = error, attempt < options.maxAttempts {
                    let wait = min(1 << (attempt - 1), 32)
                    if wait > 0 { try await sleepRetry(wait) }
                    continue
                }
                throw error
            }
        }
    }
}

private func resultHeader(_ headers: [String: String], _ name: String) -> Int? {
    let value = headers[name] ?? headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    return value.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
}
