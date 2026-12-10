import XCTest
@testable import QuilloreCore

final class SyncThreeWayMergeTests: XCTestCase {
    func testLocalOnlyRemoteOnlyAndIdenticalTagEditsAreKept() {
        let localOnly = ThreeWayMerge.mergeTags(base: ["ml"], local: ["ml", "nlp"], remote: ["ml"])
        XCTAssertEqual(localOnly.merged, ["ml", "nlp"])
        XCTAssertTrue(localOnly.conflicts.isEmpty)

        let remoteOnly = ThreeWayMerge.mergeTags(base: ["ml"], local: ["ml"], remote: ["ml", "vision"])
        XCTAssertEqual(remoteOnly.merged, ["ml", "vision"])
        XCTAssertTrue(remoteOnly.conflicts.isEmpty)

        let same = ThreeWayMerge.mergeTags(base: ["ml"], local: ["ml", "nlp"], remote: ["ml", "nlp"])
        XCTAssertEqual(same.merged, ["ml", "nlp"])
        XCTAssertTrue(same.conflicts.isEmpty)

        let agreedRemoval = ThreeWayMerge.mergeTags(base: ["ml", "cv"], local: ["ml"], remote: ["ml"])
        XCTAssertEqual(agreedRemoval.merged, ["ml"])
        XCTAssertTrue(agreedRemoval.conflicts.isEmpty)
    }

    func testSetFormulaMatchesTheDocumentedExpression() {
        let base: Set<String> = ["a", "b"]
        let local: Set<String> = ["a", "c"]
        let remote: Set<String> = ["b", "d"]
        let formula = base
            .union(local.subtracting(base))
            .union(remote.subtracting(base))
            .subtracting(base.subtracting(local).union(base.subtracting(remote)))
        let result = ThreeWayMerge.mergeCollections(base: base, local: local, remote: remote)
        XCTAssertEqual(result.merged, formula)
        XCTAssertEqual(result.merged, ["c", "d"])
    }

    func testDualTagEditConflictRetainsEveryTagEitherSideKept() {
        let result = ThreeWayMerge.mergeTags(base: ["a", "b"], local: ["a", "c"], remote: ["b", "d"])
        XCTAssertEqual(result.retained, ["a", "b", "c", "d"])
        XCTAssertEqual(Set(result.conflicts.map(\.tag)), ["a", "b"])
        let removal = ThreeWayMerge.mergeTags(base: ["ml", "cv"], local: ["ml"], remote: ["ml", "cv", "vision"])
        XCTAssertTrue(removal.retained.contains("cv"))
        XCTAssertTrue(removal.retained.contains("vision"))
        XCTAssertTrue(removal.retained.contains("ml"))
        XCTAssertEqual(removal.conflicts.map(\.tag), ["cv"])
    }

    func testNoteSingleSidedAndIdenticalEditsResolve() {
        let now = syncFixedDate()
        XCTAssertEqual(ThreeWayMerge.mergeNotes(base: "base", local: "local only", remote: "base", now: now), .resolved("local only"))
        XCTAssertEqual(ThreeWayMerge.mergeNotes(base: "base", local: "base", remote: "remote only", now: now), .resolved("remote only"))
        XCTAssertEqual(ThreeWayMerge.mergeNotes(base: "base", local: "same", remote: "same", now: now), .resolved("same"))
    }

    func testNoteDualEditKeepsLocalAndPreservesRemoteInConflictFile() {
        let now = syncFixedDate()
        let result = ThreeWayMerge.mergeNotes(base: "base note", local: "local note", remote: "remote note", now: now)
        guard case .conflict(let conflict) = result else {
            return XCTFail("expected a note conflict")
        }
        XCTAssertEqual(conflict.currentMarkdown, "local note")
        XCTAssertEqual(conflict.remoteMarkdown, "remote note")
        XCTAssertEqual(conflict.baseMarkdown, "base note")
        XCTAssertEqual(conflict.conflictFileName, "notes.conflict-20150830T123600Z.md")
        XCTAssertTrue(conflict.conflictFileBody.contains("remote note"))
        XCTAssertTrue(conflict.conflictFileBody.contains("base note"))
        XCTAssertNotEqual(conflict.currentMarkdown, conflict.remoteMarkdown)
    }

    func testScalarConflictKeepsNewerAndRecordsTheOtherValue() {
        let older = Date(timeIntervalSince1970: 10)
        let newer = Date(timeIntervalSince1970: 20)
        let localWins = ThreeWayMerge.mergeScalar(
            field: "title",
            base: "Base",
            local: "Local",
            remote: "Remote",
            localModifiedAt: newer,
            remoteModifiedAt: older
        )
        XCTAssertEqual(localWins.value, "Local")
        XCTAssertEqual(localWins.conflict?.kept, "Local")
        XCTAssertEqual(localWins.conflict?.recorded, "Remote")

        let remoteWins = ThreeWayMerge.mergeScalar(
            field: "title",
            base: "Base",
            local: "Local",
            remote: "Remote",
            localModifiedAt: older,
            remoteModifiedAt: newer
        )
        XCTAssertEqual(remoteWins.value, "Remote")
        XCTAssertEqual(remoteWins.conflict?.recorded, "Local")
        XCTAssertEqual(remoteWins.conflict?.local, "Local")
        XCTAssertEqual(remoteWins.conflict?.remote, "Remote")
    }

    func testAnnotationConflictConcatenatesBothComments() {
        let conflict = ThreeWayMerge.mergeAnnotationComment(base: "base", local: "local comment", remote: "remote comment")
        guard case .needsConfirmation(let text) = conflict else {
            return XCTFail("expected confirmation")
        }
        XCTAssertTrue(text.contains("local comment"))
        XCTAssertTrue(text.contains("remote comment"))
        XCTAssertEqual(ThreeWayMerge.mergeAnnotationComment(base: "base", local: "base", remote: "remote comment"), .resolved("remote comment"))
    }

    func testNoteHTMLRoundTripKeepsText() {
        XCTAssertEqual(NoteMarkup.htmlToMarkdown("<p>remote note</p>"), "remote note")
        let html = NoteMarkup.markdownToHTML("# Title\n\n$E=mc^2$")
        XCTAssertTrue(html.contains("<h1>Title</h1>"))
        XCTAssertTrue(html.contains("$E=mc^2$"))
        XCTAssertEqual(NoteMarkup.htmlToMarkdown(html).contains("Title"), true)
        XCTAssertTrue(NoteMarkup.htmlToMarkdown(html).contains("$E=mc^2$"))
    }
}
