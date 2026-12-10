import Foundation

public struct ItemFieldSnapshot: Codable, Equatable, Sendable {
    public var title: String
    public var year: String?
    public var doi: String?
    public var venue: String?
    public var tags: [String]
    public var noteMarkdown: String
    public var annotationComment: String?
    public var modifiedAt: Date

    public init(
        title: String,
        year: String? = nil,
        doi: String? = nil,
        venue: String? = nil,
        tags: [String] = [],
        noteMarkdown: String = "",
        annotationComment: String? = nil,
        modifiedAt: Date
    ) {
        self.title = title
        self.year = year
        self.doi = doi
        self.venue = venue
        self.tags = tags
        self.noteMarkdown = noteMarkdown
        self.annotationComment = annotationComment
        self.modifiedAt = modifiedAt
    }

    public var tagSet: Set<String> { Set(tags) }
}

public struct MembershipConflict: Codable, Equatable, Sendable {
    public let tag: String
    public let inBase: Bool
    public let inLocal: Bool
    public let inRemote: Bool

    public init(tag: String, inBase: Bool, inLocal: Bool, inRemote: Bool) {
        self.tag = tag
        self.inBase = inBase
        self.inLocal = inLocal
        self.inRemote = inRemote
    }
}

/// Set three-way merge from the sync doc, plus an explicit conflict when that formula would drop a tag one side still has.
public struct SetMergeResult: Equatable, Sendable {
    /// `(base ∪ addedLocal ∪ addedRemote) \ (removedLocal ∪ removedRemote)`.
    public let merged: Set<String>
    /// Tags the formula removed even though local or remote still contains them.
    public let conflicts: [MembershipConflict]
    /// Formula result plus every contested tag, so a dual edit is not discarded.
    public let retained: Set<String>

    public init(merged: Set<String>, conflicts: [MembershipConflict], retained: Set<String>) {
        self.merged = merged
        self.conflicts = conflicts
        self.retained = retained
    }
}

public struct ScalarConflict: Codable, Equatable, Sendable {
    public let field: String
    public let base: String?
    public let local: String?
    public let remote: String?
    public let kept: String?
    public let recorded: String?

    public init(field: String, base: String?, local: String?, remote: String?, kept: String?, recorded: String?) {
        self.field = field
        self.base = base
        self.local = local
        self.remote = remote
        self.kept = kept
        self.recorded = recorded
    }
}

public struct NoteConflict: Equatable, Sendable {
    public let currentMarkdown: String
    public let remoteMarkdown: String
    public let baseMarkdown: String
    public let conflictFileName: String
    public let conflictFileBody: String

    public init(currentMarkdown: String, remoteMarkdown: String, baseMarkdown: String, conflictFileName: String, conflictFileBody: String) {
        self.currentMarkdown = currentMarkdown
        self.remoteMarkdown = remoteMarkdown
        self.baseMarkdown = baseMarkdown
        self.conflictFileName = conflictFileName
        self.conflictFileBody = conflictFileBody
    }
}

public enum NoteMergeResult: Equatable, Sendable {
    case resolved(String)
    case conflict(NoteConflict)
}

public enum AnnotationCommentMerge: Equatable, Sendable {
    case resolved(String)
    case needsConfirmation(String)
}

public struct FieldMerge: Equatable, Sendable {
    public var title: String?
    public var year: String?
    public var doi: String?
    public var venue: String?
    public var tags: SetMergeResult
    public var note: NoteMergeResult
    public var annotation: AnnotationCommentMerge?
    public var scalarConflicts: [ScalarConflict]

    public init(
        title: String?,
        year: String?,
        doi: String?,
        venue: String?,
        tags: SetMergeResult,
        note: NoteMergeResult,
        annotation: AnnotationCommentMerge?,
        scalarConflicts: [ScalarConflict]
    ) {
        self.title = title
        self.year = year
        self.doi = doi
        self.venue = venue
        self.tags = tags
        self.note = note
        self.annotation = annotation
        self.scalarConflicts = scalarConflicts
    }
}

public enum ThreeWayMerge {
    public static func mergeTags(base: Set<String>, local: Set<String>, remote: Set<String>) -> SetMergeResult {
        mergeSet(base: base, local: local, remote: remote)
    }

    public static func mergeCollections(base: Set<String>, local: Set<String>, remote: Set<String>) -> SetMergeResult {
        mergeSet(base: base, local: local, remote: remote)
    }

    /// `(base ∪ added_local ∪ added_remote) \ (removed_local ∪ removed_remote)`.
    /// A tag that formula drops while either side still has it is returned in `conflicts` and `retained`.
    public static func mergeSet(base: Set<String>, local: Set<String>, remote: Set<String>) -> SetMergeResult {
        if local == remote || remote == base {
            return SetMergeResult(merged: local, conflicts: [], retained: local)
        }
        if local == base {
            return SetMergeResult(merged: remote, conflicts: [], retained: remote)
        }
        let addedLocal = local.subtracting(base)
        let addedRemote = remote.subtracting(base)
        let removedLocal = base.subtracting(local)
        let removedRemote = base.subtracting(remote)
        let formula = base.union(addedLocal).union(addedRemote).subtracting(removedLocal.union(removedRemote))
        let conflicts = local.union(remote).subtracting(formula).sorted().map { tag in
            MembershipConflict(tag: tag, inBase: base.contains(tag), inLocal: local.contains(tag), inRemote: remote.contains(tag))
        }
        let retained = formula.union(Set(conflicts.map(\.tag)))
        return SetMergeResult(merged: formula, conflicts: conflicts, retained: retained)
    }

    public static func mergeScalar(
        field: String,
        base: String?,
        local: String?,
        remote: String?,
        localModifiedAt: Date,
        remoteModifiedAt: Date
    ) -> (value: String?, conflict: ScalarConflict?) {
        if local == remote {
            return (local, nil)
        }
        if local == base {
            return (remote, nil)
        }
        if remote == base {
            return (local, nil)
        }
        let localWins = localModifiedAt >= remoteModifiedAt
        let kept = localWins ? local : remote
        let recorded = localWins ? remote : local
        return (kept, ScalarConflict(field: field, base: base, local: local, remote: remote, kept: kept, recorded: recorded))
    }

    public static func mergeNotes(base: String, local: String, remote: String, now: Date) -> NoteMergeResult {
        if local == remote || remote == base {
            return .resolved(local)
        }
        if local == base {
            return .resolved(remote)
        }
        let stamp = SyncTime.amzTimestamp(now).full
        let body = """
        <!-- quillore-conflict: remote notes.md was kept because both sides edited -->
        \(remote)

        <!-- quillore-conflict: base notes.md -->
        \(base)
        """
        return .conflict(NoteConflict(
            currentMarkdown: local,
            remoteMarkdown: remote,
            baseMarkdown: base,
            conflictFileName: "notes.conflict-\(stamp).md",
            conflictFileBody: body
        ))
    }

    public static func mergeAnnotationComment(base: String, local: String, remote: String) -> AnnotationCommentMerge {
        if local == remote || remote == base {
            return .resolved(local)
        }
        if local == base {
            return .resolved(remote)
        }
        return .needsConfirmation(local + "\n\n" + remote)
    }

    public static func mergeFields(base: ItemFieldSnapshot, local: ItemFieldSnapshot, remote: ItemFieldSnapshot, now: Date) -> FieldMerge {
        let title = mergeScalar(field: "title", base: base.title, local: local.title, remote: remote.title, localModifiedAt: local.modifiedAt, remoteModifiedAt: remote.modifiedAt)
        let year = mergeScalar(field: "year", base: base.year, local: local.year, remote: remote.year, localModifiedAt: local.modifiedAt, remoteModifiedAt: remote.modifiedAt)
        let doi = mergeScalar(field: "doi", base: base.doi, local: local.doi, remote: remote.doi, localModifiedAt: local.modifiedAt, remoteModifiedAt: remote.modifiedAt)
        let venue = mergeScalar(field: "venue", base: base.venue, local: local.venue, remote: remote.venue, localModifiedAt: local.modifiedAt, remoteModifiedAt: remote.modifiedAt)
        var scalarConflicts = [title.conflict, year.conflict, doi.conflict, venue.conflict].compactMap { $0 }
        scalarConflicts.sort { $0.field < $1.field }
        let annotation: AnnotationCommentMerge?
        if base.annotationComment != nil || local.annotationComment != nil || remote.annotationComment != nil {
            annotation = mergeAnnotationComment(
                base: base.annotationComment ?? "",
                local: local.annotationComment ?? "",
                remote: remote.annotationComment ?? ""
            )
        } else {
            annotation = nil
        }
        return FieldMerge(
            title: title.value,
            year: year.value,
            doi: doi.value,
            venue: venue.value,
            tags: mergeTags(base: base.tagSet, local: local.tagSet, remote: remote.tagSet),
            note: mergeNotes(base: base.noteMarkdown, local: local.noteMarkdown, remote: remote.noteMarkdown, now: now),
            annotation: annotation,
            scalarConflicts: scalarConflicts
        )
    }
}

public enum NoteMarkup {
    public static func markdownToHTML(_ markdown: String) -> String {
        var html: [String] = []
        var inCode = false
        for line in markdown.components(separatedBy: "\n") {
            if line.hasPrefix("```") {
                inCode.toggle()
                html.append(inCode ? "<pre><code>" : "</code></pre>")
                continue
            }
            if inCode {
                html.append(escape(line))
                continue
            }
            if line.hasPrefix("### ") {
                html.append("<h3>\(escape(String(line.dropFirst(4))))</h3>")
            } else if line.hasPrefix("## ") {
                html.append("<h2>\(escape(String(line.dropFirst(3))))</h2>")
            } else if line.hasPrefix("# ") {
                html.append("<h1>\(escape(String(line.dropFirst(2))))</h1>")
            } else if line.hasPrefix("- ") {
                html.append("<ul><li>\(inline(String(line.dropFirst(2))))</li></ul>")
            } else if line.isEmpty {
                continue
            } else {
                html.append("<p>\(inline(line))</p>")
            }
        }
        return html.joined()
    }

    public static func htmlToMarkdown(_ html: String) -> String {
        var text = html
        let replacements = [
            ("(?i)<br\\s*/?>", "\n"),
            ("(?i)</p>", "\n\n"),
            ("(?i)<p[^>]*>", ""),
            ("(?i)<h1[^>]*>", "# "),
            ("(?i)</h1>", "\n\n"),
            ("(?i)<h2[^>]*>", "## "),
            ("(?i)</h2>", "\n\n"),
            ("(?i)<h3[^>]*>", "### "),
            ("(?i)</h3>", "\n\n"),
            ("(?i)<li[^>]*>", "- "),
            ("(?i)</li>", "\n"),
            ("(?i)</ul>", "\n"),
            ("(?i)</ol>", "\n"),
            ("(?i)<code[^>]*>", "`"),
            ("(?i)</code>", "`"),
            ("(?i)</pre>", "\n"),
        ]
        for (pattern, template) in replacements {
            text = text.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        text = decode(text)
        while text.contains("\n\n\n") {
            text = text.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func inline(_ text: String) -> String {
        escape(text)
    }

    private static func escape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func decode(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}
