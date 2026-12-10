import AppKit
import SwiftUI

/// Single-window macOS shell: hidden title bar, edge-to-edge content, one web view.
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
                appDelegate.openSettings()
            }
            .keyboardShortcut(KeyEquivalent(","), modifiers: .command)
        }
        CommandGroup(after: .windowList) {
            Button(L10n.tr("showMainWindow")) {
                appDelegate.openMainWindow = {
                    openWindow(id: "main")
                }
                appDelegate.showMainWindow()
            }
            .keyboardShortcut(KeyEquivalent("0"), modifiers: .command)
        }
    }
}

extension Notification.Name {
    static let quilloreOpenSettings = Notification.Name("QuilloreOpenSettings")
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var shared: AppDelegate?
    var openMainWindow: (@MainActor () -> Void)?
    var pendingOpenSettings = false

    override init() {
        super.init()
        Self.shared = self
    }

    func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let miniaturized = NSApp.windows.first(where: { $0.canBecomeMain && $0.isMiniaturized }) {
            miniaturized.deminiaturize(nil)
            miniaturized.makeKeyAndOrderFront(nil)
            return
        }
        if let visible = NSApp.windows.first(where: { $0.canBecomeMain && $0.isVisible && !($0 is NSPanel) }) {
            visible.makeKeyAndOrderFront(nil)
            return
        }
        if let openMainWindow {
            openMainWindow()
        } else if let existing = NSApp.windows.first(where: { $0.canBecomeMain && !($0 is NSPanel) }) {
            existing.makeKeyAndOrderFront(nil)
        }
    }

    func openSettings() {
        let hasVisibleMain = NSApp.windows.contains { $0.canBecomeMain && $0.isVisible && !($0 is NSPanel) }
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
