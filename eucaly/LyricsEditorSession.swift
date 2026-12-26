import Foundation
import Combine

/// Fingerprint of editor intent for import auto-select cancellation.
/// Draft typing must cancel follow-up selection without relying on reference identity.
nonisolated struct LyricsEditorImportFingerprint: Equatable, Sendable {
    let documentID: UUID
    let isEditing: Bool
    let sourceURL: URL?
    let draft: String
}

/// Owns lyrics draft text. Lifecycle fields publish so the workspace can show/hide
/// the editor; draft mutations do not publish on every keystroke. Admission-relevant
/// transitions bump `previewAdmissionGeneration` so Preview Load chrome stays honest
/// without restoring ContentView thrash on each character.
@MainActor
final class LyricsEditorSession: ObservableObject {
    struct Document: Equatable {
        let id: UUID
        var sourceURL: URL?
        var savedText: String
        var previewedText: String?
        var draft: String
    }

    enum State: Equatable {
        case inactive
        case editing(Document)
    }

    // Selective @Published mirrors of `state` so SwiftUI only invalidates on
    // session/file lifecycle transitions instead of on every draft keystroke.
    // `state` is the single authority; these mirrors are mutated exclusively
    // inside `mutate(_:)`. `documentID` remains non-optional across `.inactive`
    // (changing only when a new editing session begins) to preserve editor view
    // identity, undo boundaries, and `.onChange(of: documentID)` behavior.
    @Published private(set) var documentID = UUID()
    @Published private(set) var sourceURL: URL?
    @Published private(set) var isEditing = false
    /// Clean ↔ dirty edge signal only (flips when `isDirty` transitions `false ↔ true`,
    /// avoiding SwiftUI invalidation on normal keystrokes).
    @Published private(set) var hasUnsavedChanges = false
    /// Observability for Load-to-Current / Preview Draft enablement only.
    /// Increments when sync or loadable emptiness changes — not on every keystroke.
    @Published private(set) var previewAdmissionGeneration: UInt64 = 0

    private(set) var state: State = .inactive

    var savedText: String {
        guard case .editing(let document) = state else { return "" }
        return document.savedText
    }

    var previewedText: String? {
        guard case .editing(let document) = state else { return nil }
        return document.previewedText
    }

    var draft: String {
        get {
            guard case .editing(let document) = state else { return "" }
            return document.draft
        }
        set {
            mutate { state in
                guard case .editing(var document) = state else { return }
                document.draft = newValue
                state = .editing(document)
            }
        }
    }

    var isDirty: Bool {
        guard case .editing(let document) = state else { return false }
        return document.draft != document.savedText
    }

    var hasLoadableDraft: Bool {
        guard case .editing(let document) = state else { return false }
        return !document.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canSave: Bool {
        hasLoadableDraft && (sourceURL == nil || isDirty)
    }

    var isPreviewSynchronized: Bool {
        guard case .editing(let document) = state else { return false }
        return !document.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && document.previewedText == document.draft
    }

    var canPreviewDraft: Bool {
        hasLoadableDraft && !isPreviewSynchronized
    }

    var importFingerprint: LyricsEditorImportFingerprint {
        LyricsEditorImportFingerprint(
            documentID: documentID,
            isEditing: isEditing,
            sourceURL: sourceURL,
            draft: draft
        )
    }

    func beginNew() {
        mutate { state in
            state = .editing(Document(
                id: UUID(),
                sourceURL: nil,
                savedText: "",
                previewedText: nil,
                draft: ""
            ))
        }
    }

    func beginEditing(text: String, sourceURL: URL) {
        mutate { state in
            state = .editing(Document(
                id: UUID(),
                sourceURL: sourceURL,
                savedText: text,
                previewedText: text,
                draft: LyricsTextSanitizer.clean(text)
            ))
        }
    }

    func markSaved(to sourceURL: URL) {
        mutate(notifyingSaveBaseline: true) { state in
            guard case .editing(var document) = state else { return }
            document.sourceURL = sourceURL
            document.savedText = document.draft
            state = .editing(document)
        }
    }

    func markPreviewed() {
        mutate { state in
            guard case .editing(var document) = state else { return }
            document.previewedText = document.draft
            state = .editing(document)
        }
    }

    func invalidatePreview() {
        mutate { state in
            guard case .editing(var document) = state else { return }
            document.previewedText = nil
            state = .editing(document)
        }
    }

    func clearDraft() {
        draft = ""
    }

    func endEditing() {
        mutate { state in
            state = .inactive
        }
    }

    private struct AdmissionSnapshot: Equatable {
        let loadable: Bool
        let synchronized: Bool

        init(state: State) {
            guard case .editing(let document) = state else {
                loadable = false
                synchronized = false
                return
            }
            let loadable = !document.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            self.loadable = loadable
            synchronized = loadable && document.previewedText == document.draft
        }
    }

    private func mutate(notifyingSaveBaseline: Bool = false, _ transform: (inout State) -> Void) {
        let beforeAdmission = AdmissionSnapshot(state: state)
        let beforeSavedText = savedText
        transform(&state)
        let afterAdmission = AdmissionSnapshot(state: state)

        var didPublish = false
        switch state {
        case .inactive:
            if sourceURL != nil { sourceURL = nil; didPublish = true }
            if isEditing { isEditing = false; didPublish = true }
        case .editing(let document):
            if documentID != document.id { documentID = document.id; didPublish = true }
            if sourceURL != document.sourceURL { sourceURL = document.sourceURL; didPublish = true }
            if !isEditing { isEditing = true; didPublish = true }
        }

        let dirty = isDirty
        if hasUnsavedChanges != dirty {
            hasUnsavedChanges = dirty
            didPublish = true
        }
        if beforeAdmission != afterAdmission {
            previewAdmissionGeneration &+= 1
            didPublish = true
        }
        if notifyingSaveBaseline, !didPublish, savedText != beforeSavedText {
            objectWillChange.send()
        }
    }
}
