import Foundation

public enum NoteWriter {
    /// Appends markdown to `noteURL`. Creates the file and parent directory.
    /// Throws before any write when the URL is `/Volumes/Data/QuilloreVault` or inside it.
    public static func append(text: String, to noteURL: URL) throws {
        try VaultWriteGuard.refuse(noteURL)
        let parent = noteURL.deletingLastPathComponent()
        try VaultWriteGuard.refuse(parent)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let existing: String
        if FileManager.default.fileExists(atPath: noteURL.path) {
            existing = try String(contentsOf: noteURL, encoding: .utf8)
        } else {
            existing = ""
        }
        var block = text
        if !block.hasSuffix("\n") {
            block += "\n"
        }
        try (existing + block).write(to: noteURL, atomically: true, encoding: .utf8)
    }
}
