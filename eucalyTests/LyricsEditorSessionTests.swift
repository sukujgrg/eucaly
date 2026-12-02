import XCTest
@testable import eucaly

@MainActor
final class LyricsEditorSessionTests: XCTestCase {
    func testNewDraftStartsCleanAndBecomesDirtyAfterEditing() {
        let session = LyricsEditorSession()

        session.beginNew()
        XCTAssertTrue(session.isEditing)
        XCTAssertFalse(session.isDirty)
        XCTAssertFalse(session.hasLoadableDraft)
        XCTAssertFalse(session.canSave)
        XCTAssertFalse(session.isPreviewSynchronized)

        session.draft = "#verse\nA lyric"
        XCTAssertTrue(session.isDirty)
        XCTAssertTrue(session.hasLoadableDraft)
        XCTAssertTrue(session.canSave)
        XCTAssertFalse(session.isPreviewSynchronized)

        session.markPreviewed()
        XCTAssertTrue(session.isPreviewSynchronized)

        session.draft += " corrected"
        XCTAssertFalse(session.isPreviewSynchronized)
    }

    func testSavingUpdatesIdentityAndDirtyBaseline() {
        let url = URL(fileURLWithPath: "/tmp/song.txt")
        let session = LyricsEditorSession()
        session.beginNew()
        session.draft = "#verse\nA lyric"

        session.markSaved(to: url)

        XCTAssertEqual(session.sourceURL, url)
        XCTAssertEqual(session.savedText, session.draft)
        XCTAssertFalse(session.isDirty)
        XCTAssertFalse(session.canSave)
    }

    func testExistingFileTracksChangesAgainstLoadedText() {
        let url = URL(fileURLWithPath: "/tmp/song.txt")
        let session = LyricsEditorSession()
        session.beginEditing(text: "Original", sourceURL: url)

        XCTAssertFalse(session.isDirty)
        XCTAssertTrue(session.isPreviewSynchronized)
        session.draft = "Corrected"
        XCTAssertTrue(session.isDirty)
        XCTAssertFalse(session.isPreviewSynchronized)
        session.draft = "Original"
        XCTAssertFalse(session.isDirty)
        XCTAssertTrue(session.isPreviewSynchronized)
    }

    func testClearDraftDoesNotForgetFileIdentityOrSavedText() {
        let url = URL(fileURLWithPath: "/tmp/song.txt")
        let session = LyricsEditorSession()
        session.beginEditing(text: "Original", sourceURL: url)

        session.clearDraft()

        XCTAssertEqual(session.sourceURL, url)
        XCTAssertEqual(session.savedText, "Original")
        XCTAssertTrue(session.isDirty)
        XCTAssertFalse(session.hasLoadableDraft)
        XCTAssertFalse(session.canSave)
        XCTAssertFalse(session.isPreviewSynchronized)
    }

    func testUndoingDraftClearDoesNotResynchronizeAClearedPreview() {
        let session = LyricsEditorSession()
        session.beginEditing(text: "Original lyrics", sourceURL: URL(fileURLWithPath: "/tmp/song.txt"))
        XCTAssertTrue(session.isPreviewSynchronized)

        session.clearDraft()
        session.invalidatePreview()
        session.draft = "Original lyrics" // Native Undo restores the draft only.

        XCTAssertFalse(session.isDirty)
        XCTAssertFalse(session.isPreviewSynchronized)
        session.markPreviewed()
        XCTAssertTrue(session.isPreviewSynchronized)
    }

    func testEndEditingResetsTheWholeEditorSession() {
        let url = URL(fileURLWithPath: "/tmp/song.txt")
        let session = LyricsEditorSession()
        session.beginEditing(text: "Original", sourceURL: url)
        session.draft = "Corrected"

        session.endEditing()

        XCTAssertFalse(session.isEditing)
        XCTAssertFalse(session.isDirty)
        XCTAssertNil(session.sourceURL)
        XCTAssertEqual(session.savedText, "")
        XCTAssertNil(session.previewedText)
        XCTAssertEqual(session.draft, "")
    }

    func testOpeningAnExistingFileCleansOnlyTheDraftAndKeepsTheSavedBaseline() {
        let session = LyricsEditorSession()
        let original = "\u{FEFF}Verse\r\nAmazing\u{00AD}\u{00A0}grace"
        session.beginEditing(text: original, sourceURL: URL(fileURLWithPath: "/tmp/song.txt"))
        XCTAssertEqual(session.draft, "Verse\nAmazing grace")
        XCTAssertEqual(session.savedText, original)
        XCTAssertEqual(session.previewedText, original)
        XCTAssertTrue(session.isDirty)
        XCTAssertFalse(session.isPreviewSynchronized)
    }

    func testUndoDocumentIdentityChangesOnlyForANewEditingSession() {
        let session = LyricsEditorSession()
        session.beginNew()
        let firstDocument = session.documentID
        session.draft = "lyrics"
        session.markSaved(to: URL(fileURLWithPath: "/tmp/song.txt"))
        XCTAssertEqual(session.documentID, firstDocument, "Saving must retain the editor's undo history")
        session.clearDraft()
        XCTAssertEqual(session.documentID, firstDocument)
        session.beginEditing(text: "other lyrics", sourceURL: URL(fileURLWithPath: "/tmp/other.txt"))
        XCTAssertNotEqual(session.documentID, firstDocument, "History must never cross document boundaries")
    }

    func testImportFingerprintTracksDraftWithoutRelyingOnObjectIdentity() {
        let session = LyricsEditorSession()
        session.beginNew()
        session.draft = "First draft"
        let before = session.importFingerprint
        session.draft = "Edited during import"
        XCTAssertNotEqual(session.importFingerprint, before)
        XCTAssertEqual(session.importFingerprint.documentID, before.documentID)
        XCTAssertEqual(session.importFingerprint.isEditing, before.isEditing)
    }

    func testPreviewAdmissionGenerationTracksSyncTransitionsNotEveryKeystroke() {
        let session = LyricsEditorSession()
        session.beginNew()
        let start = session.previewAdmissionGeneration

        session.draft = "#verse\nA lyric"
        XCTAssertEqual(session.previewAdmissionGeneration, start + 1,
                       "Becoming loadable must refresh Load-to-Current chrome")
        session.draft += " more"
        XCTAssertEqual(session.previewAdmissionGeneration, start + 1,
                       "Further typing while still unsynchronized must not republish")

        session.markPreviewed()
        XCTAssertEqual(session.previewAdmissionGeneration, start + 2)
        XCTAssertTrue(session.isPreviewSynchronized)

        session.draft += " edit"
        XCTAssertEqual(session.previewAdmissionGeneration, start + 3,
                       "Breaking Preview sync must refresh Load chrome immediately")
        session.draft += " again"
        XCTAssertEqual(session.previewAdmissionGeneration, start + 3,
                       "Keystrokes after the sync break stay local to the editor pane")
    }

    func testBeginEditingIncrementsPreviewAdmissionGenerationWhenAdmissionChanges() {
        let firstURL = URL(fileURLWithPath: "/tmp/first.txt")
        let secondURL = URL(fileURLWithPath: "/tmp/second.txt")
        let session = LyricsEditorSession()

        let beforeInactiveOpen = session.previewAdmissionGeneration
        session.beginEditing(text: "Original", sourceURL: firstURL)
        XCTAssertTrue(session.hasLoadableDraft)
        XCTAssertTrue(session.isPreviewSynchronized)
        XCTAssertEqual(
            session.previewAdmissionGeneration,
            beforeInactiveOpen + 1,
            "Opening a loadable file from inactive state must advance previewAdmissionGeneration"
        )

        let beforeUnsyncedOpen = session.previewAdmissionGeneration
        session.beginEditing(text: "\u{FEFF}Original", sourceURL: secondURL)
        XCTAssertTrue(session.hasLoadableDraft)
        XCTAssertFalse(session.isPreviewSynchronized)
        XCTAssertEqual(
            session.previewAdmissionGeneration,
            beforeUnsyncedOpen + 1,
            "Switching from a synchronized draft to an unsynchronized sanitized file must advance previewAdmissionGeneration"
        )

        let beforeResyncedOpen = session.previewAdmissionGeneration
        session.beginEditing(text: "Original", sourceURL: firstURL)
        XCTAssertTrue(session.hasLoadableDraft)
        XCTAssertTrue(session.isPreviewSynchronized)
        XCTAssertEqual(
            session.previewAdmissionGeneration,
            beforeResyncedOpen + 1,
            "Switching from an unsynchronized draft to a synchronized file with identical draft text must advance previewAdmissionGeneration"
        )
    }
}
