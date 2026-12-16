import ArgumentParser
import Foundation
import QuilloreCore

extension QuilloreDeepLinkTab: ExpressibleByArgument {
    public init?(argument: String) {
        self.init(rawValue: argument.lowercased())
    }

    public static var allValueStrings: [String] {
        QuilloreDeepLinkTab.allCases.map(\.rawValue)
    }
}

struct OpenCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "open",
        abstract: "Open an item in Quillore.app via a quillore:// deep link, or print the link."
    )

    @Argument(help: "Item key, citation key, or arXiv id.")
    var id: String

    @Option(name: .long, help: "1-based PDF page number to jump to.")
    var page: Int?

    @Option(name: .long, help: "Reader tab: read, overview, notes, or cite.")
    var tab: QuilloreDeepLinkTab?

    @Option(name: .long, help: "Focus a specific note key.")
    var note: String?

    @Option(name: .long, help: "Focus a specific PDF annotation key.")
    var annotation: String?

    @Flag(name: .customLong("new-window"), help: "Open the paper in an independent reader window.")
    var newWindow: Bool = false

    @Flag(name: .long, help: "Print the quillore:// URL without launching Quillore.app.")
    var url: Bool = false

    @OptionGroup var global: LibraryGlobalOptions

    func run() throws {
        try LibraryCLI.run(json: global.json) {
            if let page, page < 1 {
                throw LibraryError.invalidArgument("--page must be >= 1")
            }
            let store = try LibraryCLI.open(global.vault)
            let item = try store.show(id: id)
            let effectiveTab: QuilloreDeepLinkTab?
            if let tab {
                effectiveTab = tab
            } else if note != nil {
                effectiveTab = .notes
            } else if page != nil || annotation != nil {
                effectiveTab = .read
            } else {
                effectiveTab = nil
            }
            let deepLink = QuilloreDeepLink.open(
                itemKey: item.itemKey,
                page: page,
                tab: effectiveTab,
                noteKey: note,
                annotationKey: annotation,
                newWindow: newWindow
            )
            let linkString = deepLink.urlString
            let shouldLaunch = !url && !global.json
            if shouldLaunch {
                try launchURL(linkString)
            }
            if global.json {
                let payload: [String: Any] = [
                    "cite_key": item.citeKey ?? NSNull(),
                    "deep_link": linkString,
                    "item_key": item.itemKey,
                    "launched": shouldLaunch,
                    "new_window": newWindow,
                    "page": page ?? NSNull(),
                    "tab": effectiveTab?.rawValue ?? NSNull(),
                    "title": item.title,
                ]
                try LibraryCLI.writeJSONObject(payload)
            } else if !global.quiet || url {
                print(linkString)
            }
        }
    }

    private func launchURL(_ urlString: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [urlString]
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let errorText = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "Failed to open \(urlString)"
            throw LibraryError.invalidArgument(errorText)
        }
    }
}
