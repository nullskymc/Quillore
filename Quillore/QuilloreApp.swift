import AppKit
import SwiftUI

/// Single-window macOS shell: hidden title bar, edge-to-edge content, one web view.
@main
struct QuilloreApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Quillore", id: "main") {
            QuilloreShellView()
                .frame(minWidth: 880, minHeight: 560)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 840)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    NotificationCenter.default.post(name: .quilloreOpenSettings, object: nil)
                }
                .keyboardShortcut(KeyEquivalent(","), modifiers: .command)
            }
        }
    }
}

extension Notification.Name {
    static let quilloreOpenSettings = Notification.Name("QuilloreOpenSettings")
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    nonisolated func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    nonisolated func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }
}
