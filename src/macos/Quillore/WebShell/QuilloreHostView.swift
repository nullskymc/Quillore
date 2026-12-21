import AppKit
import QuilloreCore
import SwiftUI
import WebKit

struct QuilloreShellView: View {
    var detachedRequest: ReaderWindowRequest? = nil

    var body: some View {
        QuilloreWebRepresentable(detachedRequest: detachedRequest)
            .ignoresSafeArea()
    }
}

struct QuilloreWebRepresentable: NSViewRepresentable {
    let detachedRequest: ReaderWindowRequest?

    func makeNSView(context: Context) -> QuilloreHostView {
        QuilloreHostView(detachedRequest: detachedRequest)
    }

    func updateNSView(_ nsView: QuilloreHostView, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: QuilloreHostView, context: Context) -> CGSize? {
        if detachedRequest != nil {
            return CGSize(width: proposal.width ?? 960, height: proposal.height ?? 820)
        }
        return CGSize(width: proposal.width ?? 1280, height: proposal.height ?? 840)
    }
}

/// Full-size web view under a hidden title bar. The top strip only grabs the
/// leading traffic-light lane and a thin top edge, so the page stays clickable.
@MainActor
final class QuilloreHostView: NSView {
    static let mainWindowIdentifier = "quillore.main"
    static let readerWindowIdentifierPrefix = "quillore.reader."

    let bridge: QuilloreBridge
    let webView: QuilloreWebView
    let pdfContainer: NativePDFContainerView
    let detachedRequest: ReaderWindowRequest?
    private let schemeHandler: QuilloreSchemeHandler
    private let navigation: QuilloreNavigationGuard
    private let vaultCenter = VaultDidChangeCenter()
    private let dragStrip = TitlebarDragStrip()
    private let vibrancyView: NSVisualEffectView = {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }()
    private weak var observedWindow: NSWindow?
    private var isPageLoaded = false
    private var queuedDeepLink: QuilloreDeepLink?
    private var attachmentDropTarget: (itemKey: String, rect: CGRect)?
    private var activeDragTarget: String?

    override var isFlipped: Bool { true }

    init(detachedRequest: ReaderWindowRequest? = nil) {
        self.detachedRequest = detachedRequest
        let bridge = QuilloreBridge()
        let schemeHandler = QuilloreSchemeHandler()
        let navigation = QuilloreNavigationGuard()
        let webView = Self.makeWebView(bridge: bridge, schemeHandler: schemeHandler, navigation: navigation)
        let pdfContainer = NativePDFContainerView(bridge: bridge)
        self.bridge = bridge
        self.schemeHandler = schemeHandler
        self.navigation = navigation
        self.webView = webView
        self.pdfContainer = pdfContainer
        let initialSize = detachedRequest != nil ? NSSize(width: 960, height: 820) : NSSize(width: 1280, height: 840)
        super.init(frame: NSRect(origin: .zero, size: initialSize))

        vibrancyView.frame = bounds
        vibrancyView.autoresizingMask = [.width, .height]
        addSubview(vibrancyView)

        webView.setValue(false, forKey: "drawsBackground")
        webView.underPageBackgroundColor = .clear
        webView.frame = bounds
        webView.autoresizingMask = [.width, .height]
        addSubview(webView)
        addSubview(pdfContainer)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        dragStrip.frame = NSRect(x: 0, y: 0, width: bounds.width, height: TitlebarDragStrip.height)
        dragStrip.autoresizingMask = [.width, .maxYMargin]
        addSubview(dragStrip)

        bridge.webView = webView
        bridge.pdfContainer = pdfContainer
        webView.externalDropHost = self
        pdfContainer.setExternalDropHost(self)
        registerForDraggedTypes([.fileURL])
        bridge.onSetWindowTitle = { [weak self] title in
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            self?.window?.title = trimmed.isEmpty ? "Quillore" : trimmed
        }
        bridge.onSetAttachmentDropTarget = { [weak self] itemKey, rect in
            if let itemKey, let rect {
                self?.attachmentDropTarget = (itemKey, rect)
            } else {
                self?.attachmentDropTarget = nil
            }
        }
        if detachedRequest == nil {
            BackgroundSync.shared.attach(bridge: bridge)
            IngestQueueManager.shared.attach(bridge: bridge)
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(openSettingsFromMenu),
                name: .quilloreOpenSettings,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleDeepLinkNotification(_:)),
                name: .quilloreDeepLink,
                object: nil
            )
        } else if let request = detachedRequest {
            AppDelegate.shared?.registerDetachedHost(self, itemKey: request.itemKey)
        }
        AttachmentDownloadCenter.shared.attach(bridge: bridge)
        navigation.onFinish = { [weak self] in
            guard let self else { return }
            self.isPageLoaded = true
            self.emitWindowState()
            if self.detachedRequest == nil {
                if AppDelegate.shared?.pendingOpenSettings == true {
                    AppDelegate.shared?.pendingOpenSettings = false
                    self.openSettingsFromMenu()
                }
                if let pending = AppDelegate.shared?.pendingDeepLink {
                    AppDelegate.shared?.pendingDeepLink = nil
                    self.bridge.emit(name: "app.deepLink", payload: pending.bridgePayload())
                }
            }
            if let queued = self.queuedDeepLink {
                self.queuedDeepLink = nil
                self.bridge.emit(name: "app.deepLink", payload: queued.bridgePayload())
            }
        }
        navigation.onTerminate = { [weak self] in
            self?.isPageLoaded = false
            self?.pdfContainer.close()
            self?.loadInitialPage()
        }
        navigation.onFailure = { [weak self] error in
            self?.showFallback(reason: error.localizedDescription)
        }
        vaultCenter.start(bridge: bridge)
        loadInitialPage()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func deliverDeepLink(_ deepLink: QuilloreDeepLink) {
        if isPageLoaded, !webView.isLoading, webView.url != nil {
            bridge.emit(name: "app.deepLink", payload: deepLink.bridgePayload())
        } else {
            queuedDeepLink = deepLink
        }
    }

    @objc private nonisolated func handleDeepLinkNotification(_ notification: Notification) {
        let link = notification.object as? QuilloreDeepLink
        Task { @MainActor [weak self] in
            guard let self, let link else { return }
            guard self.isPageLoaded, !self.webView.isLoading, self.webView.url != nil else { return }
            if AppDelegate.shared?.pendingDeepLink == link {
                AppDelegate.shared?.pendingDeepLink = nil
            }
            self.bridge.emit(name: "app.deepLink", payload: link.bridgePayload())
        }
    }

    @objc private nonisolated func handleWindowStateNotification(_ notification: Notification) {
        let name = notification.name
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.emitWindowState()
            if name == NSWindow.didBecomeKeyNotification,
               self.detachedRequest == nil,
               let window = self.window,
               window.isKeyWindow {
                let responderView = window.firstResponder as? NSView
                let alreadyInWebView = responderView == self.webView || (responderView?.isDescendant(of: self.webView) ?? false)
                if !alreadyInWebView {
                    window.makeFirstResponder(self.webView)
                }
            }
        }
    }

    @objc private nonisolated func openSettingsFromMenu() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard !self.webView.isLoading, self.webView.url != nil else { return }
            AppDelegate.shared?.pendingOpenSettings = false
            _ = try? await self.webView.evaluateJavaScript(
                "window.quillore&&typeof window.quillore.openSettings===\"function\"&&window.quillore.openSettings()"
            )
        }
    }

    override func layout() {
        super.layout()
        vibrancyView.frame = bounds
        webView.frame = bounds
        dragStrip.frame = NSRect(x: 0, y: 0, width: bounds.width, height: TitlebarDragStrip.height)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.willEnterFullScreenNotification,
            NSWindow.didEnterFullScreenNotification,
            NSWindow.willExitFullScreenNotification,
            NSWindow.didExitFullScreenNotification,
        ]
        if let oldWindow = observedWindow {
            for name in names {
                center.removeObserver(self, name: name, object: oldWindow)
            }
            observedWindow = nil
        }

        guard let window else { return }
        observedWindow = window
        if let request = detachedRequest {
            window.identifier = NSUserInterfaceItemIdentifier("\(Self.readerWindowIdentifierPrefix)\(request.itemKey)")
        } else {
            window.identifier = NSUserInterfaceItemIdentifier(Self.mainWindowIdentifier)
        }
        window.isOpaque = false
        window.backgroundColor = .clear
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.styleMask.insert(.fullSizeContentView)
        window.titlebarSeparatorStyle = .none
        window.toolbar = nil
        window.isMovableByWindowBackground = false
        window.tabbingMode = .disallowed

        for name in names {
            center.addObserver(self, selector: #selector(handleWindowStateNotification(_:)), name: name, object: window)
        }
        emitWindowState()

        Task { @MainActor [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self.webView)
        }
    }

    private func emitWindowState() {
        guard let window else { return }
        let focused = window.isKeyWindow || NSApp.isActive
        let fullscreen = window.styleMask.contains(.fullScreen)
        bridge.emit(name: "window.state", payload: [
            "nativeVibrancy": true,
            "focused": focused,
            "fullscreen": fullscreen,
        ])
    }

    private func loadInitialPage() {
        switch WebContentLocator.resolve() {
        case .remote(let url):
            navigation.allowedRemote = url
            webView.load(URLRequest(url: appendDetachedQuery(to: url)))
        case .dist:
            // file:// pages cannot load ES modules or module workers, so the
            // bundle is served from the same tree through quillore://app/.
            navigation.allowedRemote = nil
            let base = URL(string: "\(QuilloreSchemeHandler.scheme)://app/index.html")!
            webView.load(URLRequest(url: appendDetachedQuery(to: base)))
        case .fallback:
            navigation.allowedRemote = nil
            showFallback(reason: "找不到阅读器页面")
        }
    }

    private func appendDetachedQuery(to base: URL) -> URL {
        guard let request = detachedRequest,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        else {
            return base
        }
        var items = components.queryItems ?? []
        items.append(URLQueryItem(name: "standalone", value: "1"))
        items.append(URLQueryItem(name: "item", value: request.itemKey))
        if let tab = request.tab, !tab.isEmpty {
            items.append(URLQueryItem(name: "tab", value: tab))
        }
        if let page = request.page, page >= 1 {
            items.append(URLQueryItem(name: "page", value: String(page)))
        }
        if let noteKey = request.noteKey, !noteKey.isEmpty {
            items.append(URLQueryItem(name: "note", value: noteKey))
        }
        if let annotationKey = request.annotationKey, !annotationKey.isEmpty {
            items.append(URLQueryItem(name: "annotation", value: annotationKey))
        }
        components.queryItems = items
        return components.url ?? base
    }

    /// Bundled `Fallback.html`, with the failure reason in the visible subtitle.
    private func showFallback(reason: String) {
        pdfContainer.close()
        guard !showingFallback else { return }
        showingFallback = true
        var html = Self.fallbackDocument
        let escaped = Self.escapeHTML(reason)
        if html.contains("<p id=\"version\"></p>") {
            html = html.replacingOccurrences(
                of: "<p id=\"version\"></p>",
                with: "<p id=\"version\">\(escaped)</p>"
            )
        }
        webView.loadHTMLString(html, baseURL: nil)
    }

    private var showingFallback = false

    private static var fallbackDocument: String {
        if let url = WebContentLocator.fallbackFileURL(),
           let html = try? String(contentsOf: url, encoding: .utf8),
           !html.isEmpty {
            return html
        }
        return """
        <!doctype html><html lang="zh-Hans"><head><meta charset="utf-8"><title>Quillore</title>
        <style>html,body{height:100%;margin:0}body{display:grid;place-items:center;background:#F6F1E8;color:#3b352e;font:16px -apple-system,sans-serif}</style>
        </head><body><main><h1>Quillore</h1><p id="version"></p></main></body></html>
        """
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    static func extractExternalDropURLs(from sender: NSDraggingInfo) -> [URL] {
        guard sender.draggingSource == nil else { return [] }
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] else {
            return []
        }
        return urls.filter { url in
            let ext = url.pathExtension.lowercased()
            return ext == "pdf" || ext == "bib"
        }
    }

    static func extractAnyExternalFileURLs(from sender: NSDraggingInfo) -> [URL] {
        guard sender.draggingSource == nil else { return [] }
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] else {
            return []
        }
        return urls.filter { url in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
        }
    }

    func attachmentDropItemKey(for sender: NSDraggingInfo) -> String? {
        guard let target = attachmentDropTarget else { return nil }
        let point = convert(sender.draggingLocation, from: nil)
        return target.rect.contains(point) ? target.itemKey : nil
    }

    func handleAttachmentDraggingEntered(_ urls: [URL], itemKey: String) -> NSDragOperation {
        let exts = Array(Set(urls.map { $0.pathExtension.lowercased() })).sorted()
        bridge.emit(name: "window.externalFileDrag", payload: [
            "active": true,
            "count": urls.count,
            "extensions": exts,
            "target": "attachment",
            "itemKey": itemKey,
        ])
        return .copy
    }

    func handleAttachmentPerformDrop(_ urls: [URL], itemKey: String) -> Bool {
        handleExternalDraggingExited()
        guard !urls.isEmpty else { return false }
        Task { @MainActor in
            let reply = await Task.detached {
                EditBridge.attachFiles(itemKey: itemKey, sourceURLs: urls)
            }.value
            if reply.ok {
                self.bridge.notifyVaultDidChange()
            } else if let obj = (try? JSONSerialization.jsonObject(with: reply.json)) as? [String: Any],
                      let msg = obj["message"] as? String {
                self.bridge.emit(name: "window.externalDropError", payload: ["message": msg])
            }
        }
        return true
    }

    func handleExternalDraggingEntered(_ urls: [URL]) -> NSDragOperation {
        let exts = Array(Set(urls.map { $0.pathExtension.lowercased() })).sorted()
        bridge.emit(name: "window.externalFileDrag", payload: [
            "active": true,
            "count": urls.count,
            "extensions": exts,
        ])
        return .copy
    }

    func handleExternalDraggingExited() {
        activeDragTarget = nil
        bridge.emit(name: "window.externalFileDrag", payload: [
            "active": false,
            "count": 0,
            "extensions": [],
        ])
    }

    func handleExternalPerformDrop(_ urls: [URL]) -> Bool {
        handleExternalDraggingExited()
        guard !urls.isEmpty else { return false }
        IngestQueueManager.shared.enqueueFiles(urls, collectionKeys: [], tags: [])
        return true
    }

    func routeExternalDragEnteredOrUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation? {
        if let itemKey = attachmentDropItemKey(for: sender) {
            let anyFiles = Self.extractAnyExternalFileURLs(from: sender)
            if !anyFiles.isEmpty {
                let targetKey = "attachment:\(itemKey)"
                if activeDragTarget != targetKey {
                    activeDragTarget = targetKey
                    return handleAttachmentDraggingEntered(anyFiles, itemKey: itemKey)
                }
                return .copy
            }
        }
        let urls = Self.extractExternalDropURLs(from: sender)
        if !urls.isEmpty {
            if activeDragTarget != "library" {
                activeDragTarget = "library"
                return handleExternalDraggingEntered(urls)
            }
            return .copy
        }
        if activeDragTarget != nil {
            handleExternalDraggingExited()
        }
        return nil
    }

    func routeExternalDragPerform(_ sender: any NSDraggingInfo) -> Bool? {
        if let itemKey = attachmentDropItemKey(for: sender) {
            let anyFiles = Self.extractAnyExternalFileURLs(from: sender)
            if !anyFiles.isEmpty {
                return handleAttachmentPerformDrop(anyFiles, itemKey: itemKey)
            }
        }
        let urls = Self.extractExternalDropURLs(from: sender)
        guard !urls.isEmpty else { return nil }
        return handleExternalPerformDrop(urls)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        routeExternalDragEnteredOrUpdated(sender) ?? super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        routeExternalDragEnteredOrUpdated(sender) ?? super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        handleExternalDraggingExited()
        super.draggingExited(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        routeExternalDragPerform(sender) ?? super.performDragOperation(sender)
    }

    private static func makeWebView(
        bridge: QuilloreBridge,
        schemeHandler: QuilloreSchemeHandler,
        navigation: QuilloreNavigationGuard
    ) -> QuilloreWebView {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(schemeHandler, forURLScheme: QuilloreSchemeHandler.scheme)
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.isElementFullscreenEnabled = false
        QuilloreBridge.installScripts(on: configuration.userContentController, bridge: bridge)
        let webView = QuilloreWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 840), configuration: configuration)
        webView.allowsMagnification = false
        webView.allowsBackForwardNavigationGestures = false
        webView.navigationDelegate = navigation
        webView.uiDelegate = navigation
        webView.registerForDraggedTypes([.fileURL])
        #if DEBUG
        webView.isInspectable = true
        #endif
        return webView
    }
}

@MainActor
final class QuilloreNavigationGuard: NSObject, WKNavigationDelegate, WKUIDelegate {
    var allowedRemote: URL?
    var onFinish: (() -> Void)?
    var onTerminate: (() -> Void)?
    var onFailure: ((Error) -> Void)?

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        let alert = NSAlert()
        let lines = message.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        alert.messageText = lines.first ?? "确认操作"
        if lines.count > 1 {
            alert.informativeText = lines.dropFirst().joined(separator: "\n")
        }
        let isDestructive = message.contains("删除") || message.contains("丢弃")
        alert.alertStyle = isDestructive ? .warning : .informational
        let confirmButton = alert.addButton(withTitle: message.contains("删除") ? "删除" : "确定")
        if isDestructive {
            confirmButton.hasDestructiveAction = true
        }
        alert.addButton(withTitle: "取消")

        if let window = webView.window {
            alert.beginSheetModal(for: window) { response in
                completionHandler(response == .alertFirstButtonReturn)
            }
        } else {
            let response = alert.runModal()
            completionHandler(response == .alertFirstButtonReturn)
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "好")

        if let window = webView.window {
            alert.beginSheetModal(for: window) { _ in
                completionHandler()
            }
        } else {
            alert.runModal()
            completionHandler()
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (String?) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = prompt
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        input.stringValue = defaultText ?? ""
        alert.accessoryView = input

        if let window = webView.window {
            alert.beginSheetModal(for: window) { response in
                completionHandler(response == .alertFirstButtonReturn ? input.stringValue : nil)
            }
        } else {
            let response = alert.runModal()
            completionHandler(response == .alertFirstButtonReturn ? input.stringValue : nil)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else { return .cancel }
        if url.scheme?.lowercased() == QuilloreSchemeHandler.scheme { return .allow }
        if url.isFileURL {
            if navigationAction.navigationType == .linkActivated {
                NSWorkspace.shared.open(url)
            }
            return .cancel
        }
        if let allowedRemote, sameOrigin(url, allowedRemote) { return .allow }
        if navigationAction.navigationType == .linkActivated,
           let scheme = url.scheme?.lowercased(),
           ["http", "https", "mailto"].contains(scheme) {
            NSWorkspace.shared.open(url)
            return .cancel
        }
        if url.scheme?.lowercased() == "about" { return .allow }
        return .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onFinish?()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        onTerminate?()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        reportFailure(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        reportFailure(error)
    }

    private func reportFailure(_ error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        onFailure?(error)
    }

    private func sameOrigin(_ url: URL, _ allowed: URL) -> Bool {
        guard url.scheme?.lowercased() == allowed.scheme?.lowercased(),
              url.host?.lowercased() == allowed.host?.lowercased()
        else { return false }
        return port(of: url) == port(of: allowed)
    }

    private func port(of url: URL) -> Int {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return -1
        }
    }
}

/// Drags the hidden-title-bar window. Clicks outside the traffic-light lane and
/// the thin top edge fall through to the page.
final class TitlebarDragStrip: NSView {
    static let height: CGFloat = 28
    private static let leadingLane: CGFloat = 84
    private static let topEdge: CGFloat = 6

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        let local = convert(point, from: superview)
        let inLeadingLane = local.x <= Self.leadingLane
        let inTopEdge = local.y <= Self.topEdge
        if !inLeadingLane && !inTopEdge { return nil }
        return self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.clickCount == 2 {
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize" {
            case "Minimize": window.miniaturize(nil)
            case "None": break
            default: window.zoom(nil)
            }
            return
        }
        window.performDrag(with: event)
    }
}

/// Forwards external Finder `.pdf`/`.bib` file drops to `QuilloreHostView` while preserving internal DOM drag-drop.
@MainActor
final class QuilloreWebView: WKWebView {
    weak var externalDropHost: QuilloreHostView?

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        externalDropHost?.routeExternalDragEnteredOrUpdated(sender) ?? super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        externalDropHost?.routeExternalDragEnteredOrUpdated(sender) ?? super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        externalDropHost?.handleExternalDraggingExited()
        super.draggingExited(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        externalDropHost?.routeExternalDragPerform(sender) ?? super.performDragOperation(sender)
    }
}
