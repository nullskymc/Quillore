import AppKit
import SwiftUI
import WebKit

struct QuilloreShellView: View {
    var body: some View {
        QuilloreWebRepresentable()
            .ignoresSafeArea()
    }
}

struct QuilloreWebRepresentable: NSViewRepresentable {
    func makeNSView(context: Context) -> QuilloreHostView {
        QuilloreHostView()
    }

    func updateNSView(_ nsView: QuilloreHostView, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: QuilloreHostView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 1280, height: proposal.height ?? 840)
    }
}

/// Full-size web view under a hidden title bar. The top strip only grabs the
/// leading traffic-light lane and a thin top edge, so the page stays clickable.
@MainActor
final class QuilloreHostView: NSView {
    let bridge: QuilloreBridge
    let webView: WKWebView
    let pdfContainer: NativePDFContainerView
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

    override var isFlipped: Bool { true }

    init() {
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
        super.init(frame: NSRect(x: 0, y: 0, width: 1280, height: 840))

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
        BackgroundSync.shared.attach(bridge: bridge)
        AttachmentDownloadCenter.shared.attach(bridge: bridge, schemeHandler: schemeHandler)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(openSettingsFromMenu),
            name: .quilloreOpenSettings,
            object: nil
        )
        navigation.onFinish = { [weak self] in
            guard let self else { return }
            self.emitWindowState()
            if AppDelegate.shared?.pendingOpenSettings == true {
                AppDelegate.shared?.pendingOpenSettings = false
                self.openSettingsFromMenu()
            }
        }
        navigation.onTerminate = { [weak self] in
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

    @objc private nonisolated func handleWindowStateNotification() {
        Task { @MainActor [weak self] in
            self?.emitWindowState()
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
            center.addObserver(self, selector: #selector(handleWindowStateNotification), name: name, object: window)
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
            navigation.allowedDirectory = nil
            webView.load(URLRequest(url: url))
        case .dist:
            // file:// pages cannot load ES modules or module workers (pdf.js), so the
            // bundle is served from the same tree through quillore://app/.
            navigation.allowedRemote = nil
            navigation.allowedDirectory = nil
            webView.load(URLRequest(url: URL(string: "\(QuilloreSchemeHandler.scheme)://app/index.html")!))
        case .fallback:
            navigation.allowedRemote = nil
            navigation.allowedDirectory = nil
            showFallback(reason: "找不到阅读器页面")
        }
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

    private static let paper = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 27.0 / 255.0, green: 27.0 / 255.0, blue: 29.0 / 255.0, alpha: 1)
            : NSColor(srgbRed: 236.0 / 255.0, green: 236.0 / 255.0, blue: 239.0 / 255.0, alpha: 1)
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

    private static func makeWebView(
        bridge: QuilloreBridge,
        schemeHandler: QuilloreSchemeHandler,
        navigation: QuilloreNavigationGuard
    ) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(schemeHandler, forURLScheme: QuilloreSchemeHandler.scheme)
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.isElementFullscreenEnabled = false
        QuilloreBridge.installScripts(on: configuration.userContentController, bridge: bridge)
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 840), configuration: configuration)
        webView.underPageBackgroundColor = paper
        webView.allowsMagnification = false
        webView.allowsBackForwardNavigationGestures = false
        webView.navigationDelegate = navigation
        webView.uiDelegate = navigation
        #if DEBUG
        webView.isInspectable = true
        #endif
        return webView
    }
}

@MainActor
final class QuilloreNavigationGuard: NSObject, WKNavigationDelegate, WKUIDelegate {
    var allowedRemote: URL?
    var allowedDirectory: URL?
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
            if fileAllowed(url) { return .allow }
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

    private func fileAllowed(_ url: URL) -> Bool {
        guard let root = allowedDirectory?.standardizedFileURL else { return false }
        let file = url.standardizedFileURL
        if file.path == root.path { return true }
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return file.path.hasPrefix(prefix)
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
    private static let leadingLane: CGFloat = 92
    private static let topEdge: CGFloat = 8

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
