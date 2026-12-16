import AppKit
import Foundation
import PDFKit
import QuilloreCore
import SwiftUI

private let zoteroHighlightColors: [String] = [
    "#ffd400",
    "#ff6666",
    "#5fb236",
    "#2ea8e5",
    "#a28ae5",
]

enum PDFZoomMode: String, Encodable, Sendable {
    case fitWidth = "fit-width"
    case fitPage = "fit-page"
    case manual = "manual"
}

struct PDFOpenResultDTO: Encodable, Sendable {
    var status: String
    var downloadable: Bool?
    var localState: String?
    var message: String?
    var pageCount: Int?
    var currentPage: Int?
    var scale: Double?
    var fitMode: Bool?
    var zoomMode: String?
}

struct PDFOutlineNodeDTO: Encodable, Sendable {
    var title: String
    var page: Int?
    var children: [PDFOutlineNodeDTO]

    enum CodingKeys: String, CodingKey {
        case title
        case page
        case children
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(title, forKey: .title)
        try container.encode(page, forKey: .page)
        try container.encode(children, forKey: .children)
    }
}

private struct PDFOutlineReplyDTO: Encodable, Sendable {
    var items: [PDFOutlineNodeDTO]
}

private struct PDFFindResultDTO: Encodable, Sendable {
    var query: String
    var total: Int
    var current: Int
    var page: Int?
}

struct PDFSelectionDraft: Sendable {
    var pageIndex: Int
    var rects: [[Double]]
    var text: String
    var pageLabel: String
    var textOffset: Int
    var pageHeight: Double
    var anchorRectInView: CGRect
}

private enum PDFLocalResolution: Sendable {
    case ready(fileURL: URL, vaultRoot: URL)
    case missing(localState: String, downloadable: Bool)
    case error(message: String, category: String)
}

private enum PDFLoadOutcome: Sendable {
    case loaded(PDFLoadedBundle)
    case status(PDFOpenResultDTO)
}

private struct PDFFileFingerprint: Equatable, Sendable {
    var path: String
    var modificationDate: Date?
    var fileSize: UInt64?

    var isValidForCaching: Bool {
        modificationDate != nil || fileSize != nil
    }
}

private struct PDFLoadedBundle: Sendable {
    var fileURL: URL
    var vaultRoot: URL
    var fingerprint: PDFFileFingerprint
    var annotations: [StoredAnnotation]
}

private enum PDFDocumentLoader {
    static func resolve(attachmentKey: String) -> PDFLocalResolution {
        guard ZoteroKey.isValid(attachmentKey) else {
            return .error(message: "附件标识不正确", category: "invalidFormat")
        }
        guard let vault = QuilloreVaultRoot.currentPath() else {
            return .error(message: "尚未连接文献库", category: "vault")
        }
        let root = URL(fileURLWithPath: vault, isDirectory: true)
        let located: PDFAttachmentLocation?
        do {
            located = try LibraryStore.pdfAttachment(vaultRoot: root, key: attachmentKey)
        } catch {
            return .missing(localState: "missing", downloadable: false)
        }
        guard let located else {
            return .missing(localState: "missing", downloadable: false)
        }
        let relative = located.relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !relative.isEmpty else {
            return .missing(localState: located.localState, downloadable: downloadable(vaultRoot: root, key: attachmentKey))
        }
        guard case .allowed(let resolved) = PDFByteRange.resolve(vaultRoot: root, relativePath: relative) else {
            return .error(message: "无权访问该附件", category: "forbidden")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return .missing(localState: located.localState, downloadable: downloadable(vaultRoot: root, key: attachmentKey))
        }
        return .ready(fileURL: resolved, vaultRoot: root)
    }

    static func load(attachmentKey: String) -> PDFLoadOutcome {
        switch resolve(attachmentKey: attachmentKey) {
        case .missing(let localState, let downloadable):
            return .status(PDFOpenResultDTO(
                status: "missing",
                downloadable: downloadable,
                localState: localState
            ))
        case .error(let message, _):
            return .status(PDFOpenResultDTO(
                status: "error",
                message: message
            ))
        case .ready(let fileURL, let vaultRoot):
            let annotations = (try? AnnotationBridge.listRecords(attachmentKey: attachmentKey)) ?? []
            let fingerprint = fingerprint(for: fileURL)
            return .loaded(PDFLoadedBundle(
                fileURL: fileURL,
                vaultRoot: vaultRoot,
                fingerprint: fingerprint,
                annotations: annotations
            ))
        }
    }

    private static func fingerprint(for fileURL: URL) -> PDFFileFingerprint {
        let standardizedPath = fileURL.standardizedFileURL.path
        let attrs = try? FileManager.default.attributesOfItem(atPath: standardizedPath)
        let mtime = attrs?[.modificationDate] as? Date
        let size = (attrs?[.size] as? NSNumber)?.uint64Value
        return PDFFileFingerprint(path: standardizedPath, modificationDate: mtime, fileSize: size)
    }

    private static func downloadable(vaultRoot: URL, key: String) -> Bool {
        guard let facts = try? PDFAttachmentAvailability.facts(vaultRoot: vaultRoot, key: key) else { return false }
        let config = (try? VaultBlobConfig.load(vaultRoot: vaultRoot)) ?? VaultBlobConfig()
        return PDFAttachmentAvailability.isDownloadable(
            backendConfigured: PDFAttachmentAvailability.backendConfigured(config),
            remoteBackend: facts.remoteBackend,
            linkMode: facts.linkMode,
            zoteroConfigured: false
        )
    }
}

@MainActor
private protocol QuillorePDFInteractionDelegate: AnyObject {
    var isHighlightEnabled: Bool { get }
    func trackedAnnotationKey(for annotation: PDFAnnotation) -> String?
    func pdfViewDidFinishSelection(_ draft: PDFSelectionDraft, autoHighlight: Bool)
    func pdfViewDidClickAnnotation(key: String, anchorRect: CGRect)
    func pdfViewDidClickEmptySpace()
    func pdfViewDidTriggerShortcut(_ key: String)
    func pdfViewDidRequestZoom(_ action: String)
    func pdfViewHasActivePopover() -> Bool
    func pdfViewDismissPopover()
}

@MainActor
private final class QuillorePDFView: PDFView {
    weak var interactionDelegate: (any QuillorePDFInteractionDelegate)?

    private var pendingDownPoint: CGPoint?
    private var pendingHitKey: String?

    override func mouseDown(with event: NSEvent) {
        let downPoint = event.locationInWindow
        let hitKey = hitTestTrackedAnnotation(atWindowPoint: downPoint)
        pendingDownPoint = downPoint
        pendingHitKey = hitKey

        super.mouseDown(with: event)

        // PDFView often runs an internal mouse-tracking loop in super.mouseDown(with:)
        // and consumes mouseUp directly. Handle that path immediately if mouseUp happened.
        if let current = NSApp.currentEvent, current.type == .leftMouseUp {
            let upPoint = current.locationInWindow
            pendingDownPoint = nil
            pendingHitKey = nil
            finishMouseInteraction(downPoint: downPoint, upPoint: upPoint, hitKey: hitKey)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let downPoint = pendingDownPoint
        let hitKey = pendingHitKey
        pendingDownPoint = nil
        pendingHitKey = nil

        super.mouseUp(with: event)

        if let downPoint {
            finishMouseInteraction(downPoint: downPoint, upPoint: event.locationInWindow, hitKey: hitKey)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isHidden,
              let window,
              let firstResponder = window.firstResponder as? NSView,
              firstResponder === self || firstResponder.isDescendant(of: self) else {
            return super.performKeyEquivalent(with: event)
        }

        let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if modifiers == .command {
            switch chars {
            case "f", "k", "\\", "1", "2", "3", "4", "w", "n":
                interactionDelegate?.pdfViewDidTriggerShortcut(chars)
                return true
            case "=", "+":
                interactionDelegate?.pdfViewDidRequestZoom("in")
                return true
            case "-":
                interactionDelegate?.pdfViewDidRequestZoom("out")
                return true
            case "0":
                interactionDelegate?.pdfViewDidRequestZoom("fit")
                return true
            default:
                break
            }
        } else if modifiers == [.command, .shift] {
            switch chars {
            case "+":
                interactionDelegate?.pdfViewDidRequestZoom("in")
                return true
            case "[", "{":
                interactionDelegate?.pdfViewDidTriggerShortcut("prev-tab")
                return true
            case "]", "}":
                interactionDelegate?.pdfViewDidTriggerShortcut("next-tab")
                return true
            default:
                break
            }
        } else if modifiers == .control, event.keyCode == 48 || chars == "\t" {
            interactionDelegate?.pdfViewDidTriggerShortcut("next-tab")
            return true
        } else if modifiers == [.control, .shift], event.keyCode == 48 || chars == "\t" || chars == "\u{19}" {
            interactionDelegate?.pdfViewDidTriggerShortcut("prev-tab")
            return true
        }

        if event.keyCode == 53, modifiers.isEmpty {
            if interactionDelegate?.pdfViewHasActivePopover() == true {
                interactionDelegate?.pdfViewDismissPopover()
                return true
            }
            if currentSelection != nil {
                clearSelection()
                return true
            }
        }

        return super.performKeyEquivalent(with: event)
    }

    private func finishMouseInteraction(downPoint: CGPoint, upPoint: CGPoint, hitKey: String?) {
        let distance = hypot(upPoint.x - downPoint.x, upPoint.y - downPoint.y)
        if let selection = currentSelection, let draft = buildSelectionDraft(from: selection) {
            let autoHighlight = interactionDelegate?.isHighlightEnabled ?? false
            interactionDelegate?.pdfViewDidFinishSelection(draft, autoHighlight: autoHighlight)
            return
        }

        if distance < 5, let hitKey {
            let anchor = anchorRect(forAnnotationKey: hitKey, fallbackWindowPoint: upPoint)
            interactionDelegate?.pdfViewDidClickAnnotation(key: hitKey, anchorRect: anchor)
            return
        }

        interactionDelegate?.pdfViewDidClickEmptySpace()
    }

    private func hitTestTrackedAnnotation(atWindowPoint windowPoint: CGPoint) -> String? {
        let viewPoint = convert(windowPoint, from: nil)
        guard bounds.contains(viewPoint),
              let page = page(for: viewPoint, nearest: false) else {
            return nil
        }
        let pagePoint = convert(viewPoint, to: page)
        for annotation in page.annotations.reversed() {
            guard let key = interactionDelegate?.trackedAnnotationKey(for: annotation) else { continue }
            if annotation.bounds.insetBy(dx: -3, dy: -3).contains(pagePoint) {
                return key
            }
        }
        return nil
    }

    private func anchorRect(forAnnotationKey key: String, fallbackWindowPoint: CGPoint) -> CGRect {
        if let document {
            for index in 0..<document.pageCount {
                guard let page = document.page(at: index) else { continue }
                let matches = page.annotations.filter { interactionDelegate?.trackedAnnotationKey(for: $0) == key }
                if let first = matches.first {
                    let union = matches.dropFirst().reduce(first.bounds) { $0.union($1.bounds) }
                    return convert(union, from: page)
                }
            }
        }
        let point = convert(fallbackWindowPoint, from: nil)
        return CGRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2)
    }

    private func buildSelectionDraft(from selection: PDFSelection) -> PDFSelectionDraft? {
        let normalized = (selection.string ?? "")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty,
              let document,
              let page = selection.pages.first else {
            return nil
        }
        let pageIndex = document.index(for: page)
        guard pageIndex != NSNotFound else { return nil }

        let lineSelections = selection.selectionsByLine().filter { $0.pages.contains(page) }
        var rects = lineSelections.compactMap { line -> CGRect? in
            let rect = line.bounds(for: page)
            guard rect.width > 0.4, rect.height > 0.4 else { return nil }
            return rect
        }
        if rects.isEmpty {
            let rect = selection.bounds(for: page)
            if rect.width > 0.4, rect.height > 0.4 {
                rects = [rect]
            }
        }
        let merged = mergePDFLineRects(rects)
        guard !merged.isEmpty else { return nil }

        let pdfRects = merged.map { rect in
            [
                round3(Double(rect.minX)),
                round3(Double(rect.minY)),
                round3(Double(rect.maxX)),
                round3(Double(rect.maxY)),
            ]
        }

        let range = selection.range(at: 0, on: page)
        let textOffset = range.location == NSNotFound ? 0 : range.location
        let pageHeight = Double(page.bounds(for: .mediaBox).height)
        let rawLabel = page.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pageLabel = rawLabel.isEmpty ? String(pageIndex + 1) : rawLabel

        let selectionBounds = selection.bounds(for: page)
        let anchorInView = convert(selectionBounds, from: page)

        return PDFSelectionDraft(
            pageIndex: pageIndex,
            rects: pdfRects,
            text: normalized,
            pageLabel: pageLabel,
            textOffset: textOffset,
            pageHeight: pageHeight,
            anchorRectInView: anchorInView
        )
    }

    private func mergePDFLineRects(_ rects: [CGRect], slop: CGFloat = 1.0) -> [CGRect] {
        let sorted = rects.sorted { left, right in
            if abs(left.maxY - right.maxY) > 0.5 { return left.maxY > right.maxY }
            return left.minX < right.minX
        }
        var lines: [CGRect] = []
        for rect in sorted {
            if let last = lines.last, samePDFLine(last, rect, slop: slop) {
                lines[lines.count - 1] = last.union(rect)
            } else {
                lines.append(rect)
            }
        }
        return lines
    }

    private func samePDFLine(_ left: CGRect, _ right: CGRect, slop: CGFloat) -> Bool {
        let overlap = min(left.maxY, right.maxY) - max(left.minY, right.minY)
        let shorter = min(left.height, right.height)
        guard shorter > 0 else { return false }
        return overlap >= shorter * 0.5 - slop
    }

    private func round3(_ value: Double) -> Double {
        (value * 1000).rounded() / 1000
    }
}

private struct CachedPDFState {
    var pageIndex: Int
    var destinationPoint: CGPoint?
    var zoomMode: PDFZoomMode
    var scaleFactor: CGFloat
}

private struct CachedPDFDocumentEntry {
    var attachmentKey: String
    var fingerprint: PDFFileFingerprint
    var document: PDFDocument
}

private enum PendingPDFNavigation {
    case page(Int)
    case state(CachedPDFState)
}

@MainActor
final class NativePDFContainerView: NSView, QuillorePDFInteractionDelegate, NSPopoverDelegate {
    private static let maxCachedDocuments = 6

    private weak var bridge: QuilloreBridge?
    private let pdfView = QuillorePDFView()

    private var openGeneration = 0
    private var currentAttachmentKey: String?
    private var currentDocument: PDFDocument?
    private var findMatches: [PDFSelection] = []
    private var findIndex: Int = -1
    private var findQuery: String = ""
    private var annotationsByKey: [String: StoredAnnotation] = [:]
    private var pdfAnnotationsByKey: [String: [PDFAnnotation]] = [:]
    private var keyByPDFAnnotation: [ObjectIdentifier: String] = [:]
    private var savedStatesByAttachmentKey: [String: CachedPDFState] = [:]
    private var documentCache: [CachedPDFDocumentEntry] = []

    private var highlightEnabled = false
    private var highlightColorHex = zoteroHighlightColors[0]
    private var activePopover: NSPopover?
    private var activeCardModel: AnnotationCardModel?
    private var suppressStateEmission = false
    private var pendingNavigation: PendingPDFNavigation?
    private var zoomMode: PDFZoomMode = .fitWidth
    private var isApplyingZoom = false
    private var lastProgrammaticScale: CGFloat = 1.0
    private var lastLayoutBounds: CGSize = .zero

    override var isFlipped: Bool { true }

    init(bridge: QuilloreBridge) {
        self.bridge = bridge
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = Self.stageBackground.cgColor

        pdfView.frame = bounds
        pdfView.autoresizingMask = [.width, .height]
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.displaysPageBreaks = true
        if #available(macOS 10.13, *) {
            pdfView.pageBreakMargins = NSEdgeInsets(top: 16, left: 24, bottom: 16, right: 24)
        }
        if #available(macOS 10.14, *) {
            pdfView.pageShadowsEnabled = true
        }
        pdfView.autoScales = false
        pdfView.minScaleFactor = 0.25
        pdfView.maxScaleFactor = 4.0
        pdfView.backgroundColor = Self.stageBackground
        pdfView.interactionDelegate = self
        addSubview(pdfView)

        isHidden = true

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePDFStateNotification(_:)),
            name: Notification.Name.PDFViewPageChanged,
            object: pdfView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePDFStateNotification(_:)),
            name: Notification.Name.PDFViewScaleChanged,
            object: pdfView
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func layout() {
        super.layout()
        if pdfView.frame != bounds {
            pdfView.frame = bounds
        }
        guard !isHidden, bounds.width >= 10, bounds.height >= 10 else { return }
        let currentSize = bounds.size
        if abs(lastLayoutBounds.width - currentSize.width) > 0.5 || abs(lastLayoutBounds.height - currentSize.height) > 0.5 {
            applyZoomModeIfNeeded(force: false)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.backgroundColor = Self.stageBackground.cgColor
        pdfView.backgroundColor = Self.stageBackground
    }

    func open(
        attachmentKey: String,
        initialPage: Int?,
        highlightEnabled: Bool,
        highlightColor: String
    ) async -> SettingsReply {
        openGeneration += 1
        let generation = openGeneration

        saveCurrentReadingState()
        self.highlightEnabled = highlightEnabled
        if !highlightColor.isEmpty {
            self.highlightColorHex = highlightColor
        }
        dismissPopover()

        let result = await Task.detached {
            PDFDocumentLoader.load(attachmentKey: attachmentKey)
        }.value

        guard generation == openGeneration else {
            return .success(PDFOpenResultDTO(status: "cancelled"))
        }

        saveCurrentReadingState()

        switch result {
        case .status(let dto):
            invalidateCachedDocument(for: attachmentKey)
            clearDocument()
            return .success(dto)
        case .loaded(let bundle):
            let document: PDFDocument
            if let cached = cachedDocument(for: attachmentKey, fingerprint: bundle.fingerprint) {
                document = cached
            } else if let loaded = PDFDocument(url: bundle.fileURL) {
                cacheDocument(loaded, for: attachmentKey, fingerprint: bundle.fingerprint)
                document = loaded
            } else {
                invalidateCachedDocument(for: attachmentKey)
                clearDocument()
                return .success(PDFOpenResultDTO(status: "error", message: "无法打开 PDF"))
            }

            let savedState = savedStatesByAttachmentKey[attachmentKey]
            let targetNavigation: PendingPDFNavigation?
            if let initialPage {
                targetNavigation = .page(initialPage)
            } else if let savedState {
                targetNavigation = .state(savedState)
            } else {
                targetNavigation = nil
            }

            currentAttachmentKey = attachmentKey
            currentDocument = document
            pendingNavigation = targetNavigation
            zoomMode = savedState?.zoomMode ?? .fitWidth
            lastLayoutBounds = .zero
            lastProgrammaticScale = 1.0

            suppressStateEmission = true
            if pdfView.document !== document {
                pdfView.document = document
            }
            pdfView.autoScales = false
            if zoomMode == .manual, let savedState {
                setScaleFactor(savedState.scaleFactor)
            } else {
                applyZoomModeIfNeeded(force: true)
            }
            applyAnnotations(bundle.annotations, onto: document)
            if let targetNavigation, bounds.width >= 10, bounds.height >= 10 {
                pendingNavigation = nil
                applyPendingNavigation(targetNavigation)
            }
            suppressStateEmission = false

            let vaultRoot = bundle.vaultRoot
            Task.detached(priority: .utility) {
                try? AttachmentAccessRecorder.record(vaultRoot: vaultRoot, attachmentKey: attachmentKey)
            }

            let dto = PDFOpenResultDTO(
                status: "ready",
                pageCount: document.pageCount,
                currentPage: currentPageNumber(),
                scale: Double(pdfView.scaleFactor),
                fitMode: zoomMode != .manual,
                zoomMode: zoomMode.rawValue
            )
            DispatchQueue.main.async { [weak self] in
                guard let self, self.openGeneration == generation else { return }
                self.emitState()
            }
            return .success(dto)
        }
    }

    func updateLayout(visible: Bool, frame: NSRect) {
        if !visible || frame.width < 10 || frame.height < 10 {
            dismissPopover()
            isHidden = true
            return
        }
        let wasHidden = isHidden
        let sizeChanged = abs(self.bounds.width - frame.width) > 0.5 || abs(self.bounds.height - frame.height) > 0.5
        if self.frame != frame {
            self.frame = frame
            pdfView.frame = bounds
        }
        isHidden = false
        if wasHidden || sizeChanged {
            applyZoomModeIfNeeded(force: false)
        }
        if let pending = pendingNavigation {
            pendingNavigation = nil
            applyPendingNavigation(pending)
        }
        if wasHidden || sizeChanged {
            DispatchQueue.main.async { [weak self] in
                self?.emitState()
            }
        }
    }

    func close() {
        openGeneration += 1
        dismissPopover()
        saveCurrentReadingState()
        isHidden = true
        clearDocument()
    }

    func goToPage(_ pageNumber: Int) {
        guard let document = pdfView.document, document.pageCount > 0 else { return }
        let index = min(document.pageCount - 1, max(0, pageNumber - 1))
        guard let page = document.page(at: index) else { return }
        pdfView.go(to: page)
        emitState()
    }

    func zoom(mode: String?, action: String?) {
        switch mode {
        case "fit", "fit-width":
            zoomMode = .fitWidth
            applyZoomModeIfNeeded(force: true)
        case "fit-page":
            zoomMode = .fitPage
            applyZoomModeIfNeeded(force: true)
        case "actual":
            zoomMode = .manual
            setScaleFactor(1.0)
        default:
            if action == "in" {
                zoomMode = .manual
                setScaleFactor(pdfView.scaleFactor * 1.15)
            } else if action == "out" {
                zoomMode = .manual
                setScaleFactor(pdfView.scaleFactor / 1.15)
            } else if action == "actual" {
                zoomMode = .manual
                setScaleFactor(1.0)
            }
        }
        emitState()
    }

    func outline() -> SettingsReply {
        guard let document = pdfView.document ?? currentDocument else {
            return .success(PDFOutlineReplyDTO(items: []))
        }
        if let root = document.outlineRoot {
            var remainingNodes = 500
            var visited = Set<ObjectIdentifier>()
            let items = Self.collectOutlineChildren(
                of: root,
                in: document,
                depth: 1,
                maxDepth: 8,
                remainingNodes: &remainingNodes,
                visited: &visited
            )
            if !items.isEmpty {
                return .success(PDFOutlineReplyDTO(items: items))
            }
        }
        let fallback = DocumentReader.extractOutline(from: document).entries
        return .success(PDFOutlineReplyDTO(items: Self.convertOutlineEntries(fallback)))
    }

    private static func convertOutlineEntries(_ entries: [OutlineEntry]) -> [PDFOutlineNodeDTO] {
        entries.map { entry in
            PDFOutlineNodeDTO(
                title: entry.title,
                page: entry.page,
                children: convertOutlineEntries(entry.children)
            )
        }
    }

    func clearFind() {
        findMatches = []
        findIndex = -1
        findQuery = ""
        pdfView.highlightedSelections = nil
    }

    func find(query: String, preferredPage: Int? = nil) -> SettingsReply {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let document = pdfView.document ?? currentDocument else {
            clearFind()
            return .success(PDFFindResultDTO(query: trimmed, total: 0, current: 0, page: nil))
        }
        let matches = document.findString(trimmed, withOptions: [.caseInsensitive, .diacriticInsensitive])
        findQuery = trimmed
        findMatches = matches
        if matches.isEmpty {
            findIndex = -1
            pdfView.highlightedSelections = nil
            return .success(PDFFindResultDTO(query: trimmed, total: 0, current: 0, page: nil))
        }
        for selection in matches {
            selection.color = NSColor.systemYellow.withAlphaComponent(0.45)
        }
        pdfView.highlightedSelections = matches
        let targetPageIndex = (preferredPage ?? currentPageNumber()) - 1
        if let preferredIndex = matches.firstIndex(where: { sel in
            guard let page = sel.pages.first else { return false }
            return document.index(for: page) >= targetPageIndex
        }) {
            findIndex = preferredIndex
        } else {
            findIndex = 0
        }
        return focusFindMatch(at: findIndex, in: document)
    }

    func findStep(delta: Int) -> SettingsReply {
        guard let document = pdfView.document ?? currentDocument, !findMatches.isEmpty else {
            return .success(PDFFindResultDTO(query: findQuery, total: 0, current: 0, page: nil))
        }
        let count = findMatches.count
        let nextIndex = findIndex < 0 ? 0 : ((findIndex + delta) % count + count) % count
        findIndex = nextIndex
        return focusFindMatch(at: nextIndex, in: document)
    }

    private func focusFindMatch(at index: Int, in document: PDFDocument) -> SettingsReply {
        let selection = findMatches[index]
        pdfView.setCurrentSelection(selection, animate: true)
        pdfView.go(to: selection)
        let pageNum: Int?
        if let page = selection.pages.first {
            pageNum = document.index(for: page) + 1
        } else {
            pageNum = nil
        }
        emitState()
        return .success(PDFFindResultDTO(query: findQuery, total: findMatches.count, current: index + 1, page: pageNum))
    }

    func setHighlightStyle(enabled: Bool, color: String) {
        highlightEnabled = enabled
        if !color.isEmpty {
            highlightColorHex = color
        }
    }

    func syncAnnotations() async {
        guard let attachmentKey = currentAttachmentKey, let document = currentDocument else { return }
        let generation = openGeneration
        let records = await Task.detached {
            (try? AnnotationBridge.listRecords(attachmentKey: attachmentKey)) ?? []
        }.value
        guard generation == openGeneration, let activeDoc = currentDocument, activeDoc === document else { return }
        applyAnnotations(records, onto: activeDoc)
        if let cardModel = activeCardModel,
           let updated = annotationsByKey[cardModel.annotationKey] {
            cardModel.syncFromStored(updated)
        }
    }

    func focusAnnotation(key: String) async {
        guard let document = currentDocument else { return }
        if annotationsByKey[key] == nil {
            await syncAnnotations()
        }
        guard let annotation = annotationsByKey[key],
              annotation.pageIndex >= 0,
              annotation.pageIndex < document.pageCount,
              let page = document.page(at: annotation.pageIndex) else {
            return
        }

        let bounds = unionPDFBounds(for: annotation.rects, on: page)
        let pageBounds = page.bounds(for: .mediaBox)
        let targetY = min(pageBounds.maxY, bounds.maxY + 96)
        let destination = PDFDestination(page: page, at: CGPoint(x: max(pageBounds.minX, bounds.minX - 24), y: targetY))
        pdfView.go(to: destination)
        emitState()

        DispatchQueue.main.async { [weak self] in
            guard let self, let currentDoc = self.currentDocument, currentDoc === document else { return }
            let viewRect = self.pdfView.convert(bounds, from: page)
            self.presentAnnotationCard(for: annotation, anchorRect: viewRect)
        }
    }

    // MARK: - QuillorePDFInteractionDelegate

    var isHighlightEnabled: Bool { highlightEnabled }

    func trackedAnnotationKey(for annotation: PDFAnnotation) -> String? {
        keyByPDFAnnotation[ObjectIdentifier(annotation)]
    }

    func pdfViewDidFinishSelection(_ draft: PDFSelectionDraft, autoHighlight: Bool) {
        if autoHighlight {
            Task { @MainActor [weak self] in
                await self?.createAnnotation(from: draft, comment: nil, openCardAfter: false)
            }
            return
        }
        presentSelectionMenu(for: draft)
    }

    func pdfViewDidClickAnnotation(key: String, anchorRect: CGRect) {
        guard let annotation = annotationsByKey[key] else { return }
        presentAnnotationCard(for: annotation, anchorRect: anchorRect)
    }

    func pdfViewDidClickEmptySpace() {
        dismissPopover()
    }

    func pdfViewDidTriggerShortcut(_ key: String) {
        if key == "k" || key == "n", let window = self.window, let webView = bridge?.webView {
            window.makeFirstResponder(webView)
        }
        bridge?.emit(name: "pdf.shortcut", payload: ["key": key])
    }

    func pdfViewDidRequestZoom(_ action: String) {
        if action == "fit" {
            zoom(mode: "fit", action: nil)
        } else {
            zoom(mode: nil, action: action)
        }
    }

    func pdfViewHasActivePopover() -> Bool {
        activePopover?.isShown == true
    }

    func pdfViewDismissPopover() {
        dismissPopover()
    }

    // MARK: - NSPopoverDelegate

    func popoverDidClose(_ notification: Notification) {
        if let closing = notification.object as? NSPopover, closing === activePopover {
            activePopover = nil
            activeCardModel = nil
        }
    }

    // MARK: - Internal Helpers

    @objc private func handlePDFStateNotification(_ notification: Notification) {
        if notification.name == Notification.Name.PDFViewScaleChanged,
           !isApplyingZoom,
           !suppressStateEmission,
           abs(pdfView.scaleFactor - lastProgrammaticScale) > 0.005 {
            zoomMode = .manual
            lastProgrammaticScale = pdfView.scaleFactor
        }
        guard !suppressStateEmission, !isHidden else { return }
        emitState()
    }

    private func emitState() {
        guard let document = pdfView.document else { return }
        bridge?.emit(name: "pdf.state", payload: [
            "currentPage": NSNumber(value: currentPageNumber()),
            "pageCount": NSNumber(value: document.pageCount),
            "scale": NSNumber(value: Double(pdfView.scaleFactor)),
            "fitMode": NSNumber(value: zoomMode != .manual),
            "zoomMode": zoomMode.rawValue,
        ])
    }

    private func applyZoomModeIfNeeded(force: Bool) {
        guard zoomMode != .manual else { return }
        guard bounds.width >= 10, bounds.height >= 10,
              let document = pdfView.document,
              let page = pdfView.currentPage ?? document.page(at: 0) else {
            return
        }

        let pageSize = effectivePageSize(for: page)
        guard pageSize.width > 1, pageSize.height > 1 else { return }

        // 24pt left + 24pt right pageBreakMargins + 16pt scrollbar clearance
        let availableWidth = max(40, bounds.width - 64)
        // 16pt top + 16pt bottom pageBreakMargins
        let availableHeight = max(40, bounds.height - 32)

        let targetScale: CGFloat
        switch zoomMode {
        case .fitWidth:
            targetScale = availableWidth / pageSize.width
        case .fitPage:
            targetScale = min(availableWidth / pageSize.width, availableHeight / pageSize.height)
        case .manual:
            return
        }

        lastLayoutBounds = bounds.size
        let clamped = min(pdfView.maxScaleFactor, max(pdfView.minScaleFactor, targetScale))
        if force || abs(pdfView.scaleFactor - clamped) > 0.001 {
            setScaleFactor(clamped)
        }
    }

    private func setScaleFactor(_ rawScale: CGFloat) {
        let clamped = min(pdfView.maxScaleFactor, max(pdfView.minScaleFactor, rawScale))
        let previousSuppress = suppressStateEmission
        suppressStateEmission = true
        isApplyingZoom = true
        defer {
            isApplyingZoom = false
            suppressStateEmission = previousSuppress
        }
        pdfView.autoScales = false
        lastProgrammaticScale = clamped
        if abs(pdfView.scaleFactor - clamped) > 0.0005 {
            pdfView.scaleFactor = clamped
        }
        lastProgrammaticScale = pdfView.scaleFactor
    }

    private func effectivePageSize(for page: PDFPage) -> CGSize {
        let raw = page.bounds(for: pdfView.displayBox).size
        let normalizedRotation = ((page.rotation % 360) + 360) % 360
        if normalizedRotation == 90 || normalizedRotation == 270 {
            return CGSize(width: raw.height, height: raw.width)
        }
        return raw
    }

    private static func collectOutlineChildren(
        of parent: PDFOutline,
        in document: PDFDocument,
        depth: Int,
        maxDepth: Int,
        remainingNodes: inout Int,
        visited: inout Set<ObjectIdentifier>
    ) -> [PDFOutlineNodeDTO] {
        guard depth <= maxDepth, remainingNodes > 0 else { return [] }
        var nodes: [PDFOutlineNodeDTO] = []
        let count = parent.numberOfChildren
        nodes.reserveCapacity(min(count, remainingNodes))
        for index in 0..<count {
            guard remainingNodes > 0 else { break }
            guard let child = parent.child(at: index) else { continue }
            guard visited.insert(ObjectIdentifier(child)).inserted else { continue }

            let page = resolveOutlinePage(for: child, in: document)
            let rawTitle = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if rawTitle.isEmpty && page == nil && child.numberOfChildren == 0 {
                continue
            }
            remainingNodes -= 1
            let children = depth < maxDepth
                ? collectOutlineChildren(
                    of: child,
                    in: document,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    remainingNodes: &remainingNodes,
                    visited: &visited
                )
                : []
            let title = rawTitle.isEmpty ? (page.map { "第 \($0) 页" } ?? "无标题") : rawTitle
            nodes.append(PDFOutlineNodeDTO(title: title, page: page, children: children))
        }
        return nodes
    }

    private static func resolveOutlinePage(for node: PDFOutline, in document: PDFDocument) -> Int? {
        let destination = node.destination ?? (node.action as? PDFActionGoTo)?.destination
        guard let page = destination?.page else { return nil }
        let index = document.index(for: page)
        guard index != NSNotFound, index >= 0 else { return nil }
        return index + 1
    }

    private func currentPageNumber() -> Int {
        guard let document = pdfView.document,
              let page = pdfView.currentPage else {
            return 1
        }
        let index = document.index(for: page)
        return index == NSNotFound ? 1 : index + 1
    }

    private func applyPendingNavigation(_ navigation: PendingPDFNavigation) {
        guard let document = pdfView.document, document.pageCount > 0 else { return }
        let generation = openGeneration

        let targetIndex: Int
        let destinationPoint: CGPoint?
        switch navigation {
        case .page(let pageNumber):
            targetIndex = min(document.pageCount - 1, max(0, pageNumber - 1))
            destinationPoint = nil
        case .state(let state):
            targetIndex = min(document.pageCount - 1, max(0, state.pageIndex))
            destinationPoint = state.destinationPoint
        }

        guard let page = document.page(at: targetIndex) else { return }
        navigate(to: page, destinationPoint: destinationPoint)
        let scaleBefore = pdfView.scaleFactor
        applyZoomModeIfNeeded(force: false)
        if destinationPoint != nil, abs(pdfView.scaleFactor - scaleBefore) > 0.0005 {
            navigate(to: page, destinationPoint: destinationPoint)
        }

        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.openGeneration == generation,
                  let page = self.pdfView.document?.page(at: targetIndex) else { return }
            let previousSuppress = self.suppressStateEmission
            self.suppressStateEmission = true
            self.navigate(to: page, destinationPoint: destinationPoint)
            let scaleBeforeAsync = self.pdfView.scaleFactor
            self.applyZoomModeIfNeeded(force: false)
            if destinationPoint != nil, abs(self.pdfView.scaleFactor - scaleBeforeAsync) > 0.0005 {
                self.navigate(to: page, destinationPoint: destinationPoint)
            }
            self.suppressStateEmission = previousSuppress
            self.emitState()
        }
    }

    private func navigate(to page: PDFPage, destinationPoint: CGPoint?) {
        if let point = destinationPoint {
            pdfView.go(to: PDFDestination(page: page, at: point))
        } else {
            pdfView.go(to: page)
        }
    }

    private func saveCurrentReadingState() {
        guard let attachmentKey = currentAttachmentKey,
              let document = currentDocument ?? pdfView.document else {
            return
        }
        if let pendingNavigation {
            switch pendingNavigation {
            case .state(let pendingState):
                savedStatesByAttachmentKey[attachmentKey] = CachedPDFState(
                    pageIndex: pendingState.pageIndex,
                    destinationPoint: pendingState.destinationPoint,
                    zoomMode: zoomMode,
                    scaleFactor: zoomMode == .manual ? pdfView.scaleFactor : pendingState.scaleFactor
                )
            case .page(let pageNumber):
                let index = document.pageCount > 0 ? min(document.pageCount - 1, max(0, pageNumber - 1)) : 0
                savedStatesByAttachmentKey[attachmentKey] = CachedPDFState(
                    pageIndex: index,
                    destinationPoint: nil,
                    zoomMode: zoomMode,
                    scaleFactor: pdfView.scaleFactor
                )
            }
            return
        }

        let destination = pdfView.currentDestination
        let page = destination?.page ?? pdfView.currentPage
        let pageIndex: Int
        if let page {
            let idx = document.index(for: page)
            pageIndex = idx == NSNotFound ? 0 : max(0, idx)
        } else {
            pageIndex = 0
        }

        let destinationPoint: CGPoint?
        if let dest = destination,
           dest.page != nil,
           dest.point.x.isFinite,
           dest.point.y.isFinite,
           !(dest.point.x == kPDFDestinationUnspecifiedValue && dest.point.y == kPDFDestinationUnspecifiedValue) {
            destinationPoint = dest.point
        } else {
            destinationPoint = nil
        }

        savedStatesByAttachmentKey[attachmentKey] = CachedPDFState(
            pageIndex: pageIndex,
            destinationPoint: destinationPoint,
            zoomMode: zoomMode,
            scaleFactor: pdfView.scaleFactor
        )
    }

    private func cachedDocument(for attachmentKey: String, fingerprint: PDFFileFingerprint) -> PDFDocument? {
        guard fingerprint.isValidForCaching,
              let index = documentCache.firstIndex(where: { $0.attachmentKey == attachmentKey }) else {
            return nil
        }
        let entry = documentCache[index]
        guard entry.fingerprint == fingerprint else {
            documentCache.remove(at: index)
            return nil
        }
        documentCache.remove(at: index)
        documentCache.append(entry)
        return entry.document
    }

    private func cacheDocument(_ document: PDFDocument, for attachmentKey: String, fingerprint: PDFFileFingerprint) {
        invalidateCachedDocument(for: attachmentKey)
        guard fingerprint.isValidForCaching else { return }
        documentCache.append(CachedPDFDocumentEntry(
            attachmentKey: attachmentKey,
            fingerprint: fingerprint,
            document: document
        ))
        while documentCache.count > Self.maxCachedDocuments {
            documentCache.removeFirst()
        }
    }

    private func invalidateCachedDocument(for attachmentKey: String) {
        documentCache.removeAll { $0.attachmentKey == attachmentKey }
    }

    private func clearDocument() {
        clearFind()
        pendingNavigation = nil
        zoomMode = .fitWidth
        lastLayoutBounds = .zero
        lastProgrammaticScale = 1.0
        removeTrackedPDFAnnotations()
        annotationsByKey.removeAll()
        currentAttachmentKey = nil
        currentDocument = nil
        suppressStateEmission = true
        pdfView.document = nil
        suppressStateEmission = false
    }

    private func removeTrackedPDFAnnotations() {
        for list in pdfAnnotationsByKey.values {
            for item in list {
                item.page?.removeAnnotation(item)
            }
        }
        pdfAnnotationsByKey.removeAll()
        keyByPDFAnnotation.removeAll()
    }

    private func applyAnnotations(_ records: [StoredAnnotation], onto document: PDFDocument) {
        removeTrackedPDFAnnotations()
        annotationsByKey = Dictionary(uniqueKeysWithValues: records.map { ($0.key, $0) })
        for record in records {
            attachPDFAnnotations(for: record, onto: document)
        }
    }

    private func attachPDFAnnotations(for record: StoredAnnotation, onto document: PDFDocument) {
        guard record.pageIndex >= 0,
              record.pageIndex < document.pageCount,
              let page = document.page(at: record.pageIndex) else {
            return
        }
        let baseColor = Self.nsColor(fromHex: record.color)
        var created: [PDFAnnotation] = []
        for rect in record.rects {
            guard rect.count >= 4 else { continue }
            let bounds = CGRect(
                x: min(rect[0], rect[2]),
                y: min(rect[1], rect[3]),
                width: max(1, abs(rect[2] - rect[0])),
                height: max(1, abs(rect[3] - rect[1]))
            )
            let pdfAnn: PDFAnnotation
            switch record.type {
            case "underline":
                pdfAnn = PDFAnnotation(bounds: bounds, forType: .underline, withProperties: nil)
                pdfAnn.color = baseColor.withAlphaComponent(0.95)
            case "note":
                let noteBounds = CGRect(x: bounds.minX, y: bounds.minY, width: max(18, bounds.width), height: max(18, bounds.height))
                pdfAnn = PDFAnnotation(bounds: noteBounds, forType: .text, withProperties: nil)
                pdfAnn.color = baseColor
                pdfAnn.contents = record.comment
            case "image":
                pdfAnn = PDFAnnotation(bounds: bounds, forType: .square, withProperties: nil)
                pdfAnn.color = baseColor.withAlphaComponent(0.85)
                let border = PDFBorder()
                border.lineWidth = 1.5
                pdfAnn.border = border
            default:
                pdfAnn = PDFAnnotation(bounds: bounds, forType: .highlight, withProperties: nil)
                pdfAnn.color = baseColor.withAlphaComponent(0.42)
            }
            page.addAnnotation(pdfAnn)
            keyByPDFAnnotation[ObjectIdentifier(pdfAnn)] = record.key
            created.append(pdfAnn)
        }
        if !created.isEmpty {
            pdfAnnotationsByKey[record.key] = created
        }
    }

    private func replacePDFAnnotation(for record: StoredAnnotation) {
        guard let document = currentDocument else { return }
        if let existing = pdfAnnotationsByKey.removeValue(forKey: record.key) {
            for item in existing {
                keyByPDFAnnotation.removeValue(forKey: ObjectIdentifier(item))
                item.page?.removeAnnotation(item)
            }
        }
        annotationsByKey[record.key] = record
        attachPDFAnnotations(for: record, onto: document)
    }

    private func removePDFAnnotation(forKey key: String) {
        annotationsByKey.removeValue(forKey: key)
        if let existing = pdfAnnotationsByKey.removeValue(forKey: key) {
            for item in existing {
                keyByPDFAnnotation.removeValue(forKey: ObjectIdentifier(item))
                item.page?.removeAnnotation(item)
            }
        }
    }

    private func unionPDFBounds(for rects: [[Double]], on page: PDFPage) -> CGRect {
        let cgRects: [CGRect] = rects.compactMap { row in
            guard row.count >= 4 else { return nil }
            return CGRect(
                x: min(row[0], row[2]),
                y: min(row[1], row[3]),
                width: max(1, abs(row[2] - row[0])),
                height: max(1, abs(row[3] - row[1]))
            )
        }
        if let first = cgRects.first {
            return cgRects.dropFirst().reduce(first) { $0.union($1) }
        }
        let media = page.bounds(for: .mediaBox)
        return CGRect(x: media.midX - 10, y: media.midY - 10, width: 20, height: 20)
    }

    private func presentSelectionMenu(for draft: PDFSelectionDraft) {
        dismissPopover()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        let view = PDFSelectionMenuView(
            onHighlight: { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.createAnnotation(from: draft, comment: nil, openCardAfter: false)
                }
            },
            onComment: { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.createAnnotation(from: draft, comment: "", openCardAfter: true)
                }
            },
            onCopy: { [weak self] in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(draft.text, forType: .string)
                self?.pdfView.clearSelection()
                self?.dismissPopover()
            }
        )
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting

        let anchor = clampedAnchorRect(draft.anchorRectInView)
        activePopover = popover
        popover.show(relativeTo: anchor, of: pdfView, preferredEdge: .minY)
    }

    private func presentAnnotationCard(for annotation: StoredAnnotation, anchorRect: CGRect) {
        dismissPopover()
        let model = AnnotationCardModel(annotation: annotation)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        let view = PDFAnnotationCardView(
            model: model,
            onSelectColor: { [weak self] hex in
                await self?.updateAnnotation(key: annotation.key, color: hex, comment: nil) ?? false
            },
            onSaveComment: { [weak self] comment in
                await self?.updateAnnotation(key: annotation.key, color: nil, comment: comment) ?? false
            },
            onDelete: { [weak self] in
                await self?.deleteAnnotation(key: annotation.key) ?? false
            },
            onClose: { [weak self] in
                self?.dismissPopover()
            }
        )
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting

        let anchor = clampedAnchorRect(anchorRect)
        activeCardModel = model
        activePopover = popover
        popover.show(relativeTo: anchor, of: pdfView, preferredEdge: .minY)
    }

    private func clampedAnchorRect(_ rect: CGRect) -> CGRect {
        let visible = pdfView.bounds.insetBy(dx: 8, dy: 8)
        let clamped = rect.intersection(visible)
        if !clamped.isNull, clamped.width >= 1, clamped.height >= 1 {
            return clamped
        }
        let x = min(max(visible.minX, rect.midX), visible.maxX)
        let y = min(max(visible.minY, rect.midY), visible.maxY)
        return CGRect(x: x - 1, y: y - 1, width: 2, height: 2)
    }

    private func dismissPopover() {
        if let popover = activePopover {
            activePopover = nil
            activeCardModel = nil
            if popover.isShown {
                popover.performClose(nil)
            }
        }
    }

    private func createAnnotation(from draft: PDFSelectionDraft, comment: String?, openCardAfter: Bool) async {
        guard let attachmentKey = currentAttachmentKey else { return }
        dismissPopover()
        let color = highlightColorHex
        let params: [String: Any] = [
            "attachmentKey": attachmentKey,
            "type": "highlight",
            "color": color,
            "pageIndex": draft.pageIndex,
            "rects": draft.rects,
            "text": draft.text,
            "comment": comment ?? "",
            "pageLabel": draft.pageLabel,
            "textOffset": draft.textOffset,
            "pageHeight": draft.pageHeight,
        ]
        let request = AnnotationCreateRequest(params)
        do {
            let created = try await Task.detached {
                try AnnotationBridge.createRecord(request)
            }.value
            guard currentAttachmentKey == attachmentKey else { return }
            replacePDFAnnotation(for: created)
            pdfView.clearSelection()
            notifyAnnotationsChanged(attachmentKey: attachmentKey)
            if openCardAfter {
                presentAnnotationCard(for: created, anchorRect: draft.anchorRectInView)
            }
        } catch {
            bridge?.emit(name: "pdf.error", payload: ["message": AnnotationBridge.errorMessage(for: error)])
        }
    }

    private func updateAnnotation(key: String, color: String?, comment: String?) async -> Bool {
        guard let attachmentKey = currentAttachmentKey else { return false }
        var params: [String: Any] = ["key": key]
        if let color { params["color"] = color }
        if let comment { params["comment"] = comment }
        let request = AnnotationUpdateRequest(params)
        do {
            let updated = try await Task.detached {
                try AnnotationBridge.updateRecord(request)
            }.value
            guard currentAttachmentKey == attachmentKey else { return false }
            replacePDFAnnotation(for: updated)
            activeCardModel?.syncFromStored(updated)
            notifyAnnotationsChanged(attachmentKey: attachmentKey)
            return true
        } catch {
            activeCardModel?.errorMessage = AnnotationBridge.errorMessage(for: error)
            return false
        }
    }

    private func deleteAnnotation(key: String) async -> Bool {
        guard let attachmentKey = currentAttachmentKey else { return false }
        do {
            try await Task.detached {
                try AnnotationBridge.deleteRecord(key: key)
            }.value
            guard currentAttachmentKey == attachmentKey else { return false }
            removePDFAnnotation(forKey: key)
            dismissPopover()
            notifyAnnotationsChanged(attachmentKey: attachmentKey)
            return true
        } catch {
            activeCardModel?.errorMessage = AnnotationBridge.errorMessage(for: error)
            return false
        }
    }

    private func notifyAnnotationsChanged(attachmentKey: String) {
        bridge?.emit(name: "annotations.changed", payload: ["attachmentKey": attachmentKey])
        bridge?.notifyVaultDidChange()
    }

    private static let stageBackground = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 20.0 / 255.0, green: 20.0 / 255.0, blue: 22.0 / 255.0, alpha: 1)
            : NSColor(srgbRed: 232.0 / 255.0, green: 233.0 / 255.0, blue: 237.0 / 255.0, alpha: 1)
    }

    fileprivate static func nsColor(fromHex hex: String) -> NSColor {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else {
            return NSColor(srgbRed: 1.0, green: 212.0 / 255.0, blue: 0, alpha: 1)
        }
        let red = CGFloat((value >> 16) & 0xFF) / 255.0
        let green = CGFloat((value >> 8) & 0xFF) / 255.0
        let blue = CGFloat(value & 0xFF) / 255.0
        return NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }
}

// MARK: - SwiftUI Popover Views

private struct PDFSelectionMenuView: View {
    let onHighlight: () -> Void
    let onComment: () -> Void
    let onCopy: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button("高亮", action: onHighlight)
                .buttonStyle(.borderless)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            Button("高亮并评论", action: onComment)
                .buttonStyle(.borderless)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            Button {
                onCopy()
            } label: {
                Label("复制", systemImage: "doc.on.doc")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        }
        .font(.system(size: 12.5, weight: .medium))
        .padding(6)
    }
}

@MainActor
private final class AnnotationCardModel: ObservableObject {
    let annotationKey: String
    @Published var color: String
    @Published var comment: String
    @Published var busy = false
    @Published var errorMessage: String?

    init(annotation: StoredAnnotation) {
        self.annotationKey = annotation.key
        self.color = annotation.color
        self.comment = annotation.comment ?? ""
    }

    func syncFromStored(_ annotation: StoredAnnotation) {
        color = annotation.color
        comment = annotation.comment ?? ""
    }
}

private struct PDFAnnotationCardView: View {
    @ObservedObject var model: AnnotationCardModel
    let onSelectColor: (String) async -> Bool
    let onSaveComment: (String) async -> Bool
    let onDelete: () async -> Bool
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                ForEach(zoteroHighlightColors, id: \.self) { swatch in
                    let active = model.color.lowercased() == swatch.lowercased()
                    Button {
                        guard !model.busy else { return }
                        model.busy = true
                        model.errorMessage = nil
                        Task { @MainActor in
                            _ = await onSelectColor(swatch)
                            model.busy = false
                        }
                    } label: {
                        Circle()
                            .fill(Color(nsColor: NativePDFContainerView.nsColor(fromHex: swatch)))
                            .frame(width: 17, height: 17)
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.5)
                            )
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.primary, lineWidth: active ? 2 : 0)
                                    .padding(-2.5)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(model.busy)
                }
                Spacer()
            }

            ZStack(alignment: .topLeading) {
                if model.comment.isEmpty {
                    Text("写一条评论")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 6)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $model.comment)
                    .font(.system(size: 13))
                    .scrollContentBackground(.hidden)
                    .padding(4)
            }
            .frame(height: 76)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )

            if let errorMessage = model.errorMessage, !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
            }

            HStack(spacing: 6) {
                Button("删除") {
                    guard !model.busy else { return }
                    model.busy = true
                    model.errorMessage = nil
                    Task { @MainActor in
                        let deleted = await onDelete()
                        model.busy = false
                        if deleted { onClose() }
                    }
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.red)
                .disabled(model.busy)

                Spacer()

                Button("关闭", action: onClose)
                    .buttonStyle(.borderless)
                    .disabled(model.busy)

                Button("完成") {
                    guard !model.busy else { return }
                    model.busy = true
                    model.errorMessage = nil
                    Task { @MainActor in
                        let saved = await onSaveComment(model.comment)
                        model.busy = false
                        if saved { onClose() }
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(model.busy)
            }
            .font(.system(size: 12.5, weight: .medium))
        }
        .padding(12)
        .frame(width: 268)
    }
}
