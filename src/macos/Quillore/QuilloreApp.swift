import AppKit
import QuilloreCore
import SwiftUI

struct ReaderWindowRequest: Codable, Hashable, Sendable {
    var itemKey: String
    var tab: String?
    var page: Int?
    var noteKey: String?
    var annotationKey: String?

    init(
        itemKey: String,
        tab: String? = nil,
        page: Int? = nil,
        noteKey: String? = nil,
        annotationKey: String? = nil
    ) {
        self.itemKey = itemKey
        self.tab = tab
        self.page = page
        self.noteKey = noteKey
        self.annotationKey = annotationKey
    }

    var deepLink: QuilloreDeepLink {
        QuilloreDeepLink.open(
            itemKey: itemKey,
            page: page,
            tab: tab.flatMap { QuilloreDeepLinkTab(rawValue: $0.lowercased()) },
            noteKey: noteKey,
            annotationKey: annotationKey,
            newWindow: true
        )
    }
}

/// macOS shell: main 3-pane library window + independent detached reader windows.
@main
struct QuilloreApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Quillore", id: "main") {
            MainWindowRoot(appDelegate: appDelegate)
                .frame(minWidth: 880, minHeight: 560)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 840)
        .commands {
            QuilloreCommands(appDelegate: appDelegate)
        }

        WindowGroup("Reader", id: "reader", for: ReaderWindowRequest.self) { $request in
            DetachedReaderRoot(request: request, appDelegate: appDelegate)
                .frame(minWidth: 640, minHeight: 500)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 960, height: 820)
    }
}

private struct MainWindowRoot: View {
    @Environment(\.openWindow) private var openWindow
    let appDelegate: AppDelegate

    var body: some View {
        QuilloreShellView()
            .onAppear {
                appDelegate.openMainWindow = {
                    openWindow(id: "main")
                }
                appDelegate.openReaderWindowHandler = { request in
                    openWindow(id: "reader", value: request)
                }
                appDelegate.flushPendingReaderWindow()
            }
    }
}

private struct DetachedReaderRoot: View {
    @Environment(\.openWindow) private var openWindow
    let request: ReaderWindowRequest?
    let appDelegate: AppDelegate

    var body: some View {
        QuilloreShellView(detachedRequest: request)
            .onAppear {
                appDelegate.openMainWindow = {
                    openWindow(id: "main")
                }
                appDelegate.openReaderWindowHandler = { next in
                    openWindow(id: "reader", value: next)
                }
            }
    }
}

private struct QuilloreCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @AppStorage(L10n.languageDefaultsKey) private var appLanguage = L10n.systemLanguage
    let appDelegate: AppDelegate

    var body: some Commands {
        let _ = appLanguage
        CommandGroup(replacing: .appSettings) {
            Button(L10n.tr("settingsMenu")) {
                appDelegate.openMainWindow = {
                    openWindow(id: "main")
                }
                appDelegate.openReaderWindowHandler = { request in
                    openWindow(id: "reader", value: request)
                }
                appDelegate.openSettings()
            }
            .keyboardShortcut(KeyEquivalent(","), modifiers: .command)
        }
        CommandGroup(after: .windowList) {
            Button(L10n.tr("showMainWindow")) {
                appDelegate.openMainWindow = {
                    openWindow(id: "main")
                }
                appDelegate.openReaderWindowHandler = { request in
                    openWindow(id: "reader", value: request)
                }
                appDelegate.showMainWindow()
            }
            .keyboardShortcut(KeyEquivalent("0"), modifiers: .command)
        }
    }
}

extension Notification.Name {
    static let quilloreOpenSettings = Notification.Name("QuilloreOpenSettings")
    static let quilloreDeepLink = Notification.Name("QuilloreDeepLink")
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private final class WeakHost {
        weak var value: QuilloreHostView?
        init(_ value: QuilloreHostView) { self.value = value }
    }

    static weak var shared: AppDelegate?
    var openMainWindow: (@MainActor () -> Void)?
    var openReaderWindowHandler: (@MainActor (ReaderWindowRequest) -> Void)?
    var pendingOpenSettings = false
    var pendingDeepLink: QuilloreDeepLink?
    private var pendingReaderWindow: ReaderWindowRequest?
    private var detachedHosts: [String: WeakHost] = [:]

    override init() {
        super.init()
        Self.shared = self
    }

    func registerDetachedHost(_ host: QuilloreHostView, itemKey: String) {
        pruneDetachedHosts()
        detachedHosts[itemKey] = WeakHost(host)
    }

    func flushPendingReaderWindow() {
        guard let request = pendingReaderWindow, openReaderWindowHandler != nil else { return }
        pendingReaderWindow = nil
        openReaderWindow(request)
    }

    func openReaderWindow(_ request: ReaderWindowRequest) {
        pruneDetachedHosts()
        NSApp.activate(ignoringOtherApps: true)
        if let existingHost = detachedHosts[request.itemKey]?.value,
           let window = existingHost.window {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            existingHost.deliverDeepLink(request.deepLink)
            return
        }
        if let openReaderWindowHandler {
            openReaderWindowHandler(request)
        } else {
            pendingReaderWindow = request
            showMainWindow()
        }
    }

    func handleDeepLink(_ deepLink: QuilloreDeepLink) {
        if case let .ingest(source, collection, tags) = deepLink {
            guard QuilloreDeepLink.isAllowedIngestSource(source) else {
                return
            }
            guard confirmDeepLinkIngest(source: source, collection: collection, tags: tags) else {
                return
            }
            IngestQueueManager.shared.enqueueSources(
                [source],
                collectionKeys: collection.map { [$0] } ?? [],
                tags: tags,
                fromDeepLink: true
            )
            return
        }
        if case let .open(itemKey, page, tab, noteKey, annotationKey, newWindow) = deepLink, newWindow {
            openReaderWindow(
                ReaderWindowRequest(
                    itemKey: itemKey,
                    tab: tab?.rawValue,
                    page: page,
                    noteKey: noteKey,
                    annotationKey: annotationKey
                )
            )
            return
        }
        pendingDeepLink = deepLink
        showMainWindow()
        NotificationCenter.default.post(name: .quilloreDeepLink, object: deepLink)
    }

    private func confirmDeepLinkIngest(source: String, collection: String?, tags: [String]) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.tr("confirmDeepLinkIngestTitle")
        var lines: [String] = ["\(L10n.tr("confirmDeepLinkIngestSource")): \(source)"]
        if let collection, !collection.isEmpty {
            lines.append("\(L10n.tr("confirmDeepLinkIngestCollection")): \(collection)")
        }
        if !tags.isEmpty {
            lines.append("\(L10n.tr("confirmDeepLinkIngestTags")): \(tags.joined(separator: ", "))")
        }
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: L10n.tr("confirmDeepLinkIngestConfirm"))
        alert.addButton(withTitle: L10n.tr("confirmDeepLinkIngestCancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func pruneDetachedHosts() {
        detachedHosts = detachedHosts.filter { $0.value.value != nil }
    }

    private func mainCandidateWindows() -> [NSWindow] {
        let tagged = NSApp.windows.filter { $0.identifier?.rawValue == QuilloreHostView.mainWindowIdentifier }
        if !tagged.isEmpty { return tagged }
        return NSApp.windows.filter {
            $0.canBecomeMain
                && !($0 is NSPanel)
                && !($0.identifier?.rawValue.hasPrefix(QuilloreHostView.readerWindowIdentifierPrefix) ?? false)
        }
    }

    func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        let candidates = mainCandidateWindows()
        if let miniaturized = candidates.first(where: { $0.isMiniaturized }) {
            miniaturized.deminiaturize(nil)
            miniaturized.makeKeyAndOrderFront(nil)
            return
        }
        if let visible = candidates.first(where: { $0.isVisible }) {
            visible.makeKeyAndOrderFront(nil)
            return
        }
        if let openMainWindow {
            openMainWindow()
        } else if let existing = candidates.first {
            existing.makeKeyAndOrderFront(nil)
        }
    }

    func openSettings() {
        let hasVisibleMain = mainCandidateWindows().contains { $0.isVisible }
        if hasVisibleMain {
            showMainWindow()
            NotificationCenter.default.post(name: .quilloreOpenSettings, object: nil)
            return
        }
        pendingOpenSettings = true
        showMainWindow()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .quilloreOpenSettings, object: nil)
        }
    }

    nonisolated func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            for url in urls {
                if let deepLink = QuilloreDeepLink(url: url) {
                    self.handleDeepLink(deepLink)
                    break
                }
            }
        }
    }

    nonisolated func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            Task { @MainActor in
                await AutoExportBibScheduler.shared.flush()
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
    }

    nonisolated func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    nonisolated func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            MainActor.assumeIsolated {
                sender.activate(ignoringOtherApps: true)
                self.showMainWindow()
            }
        }
        return true
    }

    nonisolated func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }
}
