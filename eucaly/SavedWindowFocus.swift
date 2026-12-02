import AppKit

/// Weakly remembers an AppKit responder or field-editor selection so parking
/// controls or presenting an in-window overlay can restore focus without
/// retaining removed views.
@MainActor
enum SavedWindowFocus {
    struct WeakRef<Object: AnyObject> {
        weak var value: Object?
    }

    case none
    case responder(WeakRef<NSResponder>)
    case fieldEditor(WeakRef<NSTextField>, [NSValue])

    var isEmpty: Bool {
        if case .none = self { return true }
        return false
    }

    var responder: NSResponder? {
        switch self {
        case .none: return nil
        case .responder(let ref): return ref.value
        case .fieldEditor(let ref, _): return ref.value
        }
    }

    /// Captures the current first responder inside `scope` (or anywhere in
    /// `window` when `scope` is nil), optionally excluding a control such as a
    /// search field. Returns `nil` when focus is outside the requested scope so
    /// callers can keep a previously saved focus.
    static func capture(
        in window: NSWindow,
        within scope: NSView? = nil,
        excluding excludedView: NSView? = nil
    ) -> SavedWindowFocus? {
        let searchRoot = scope ?? window.contentView
        if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
           let root = searchRoot,
           let field = editingField(in: root, editor: editor) {
            guard field !== excludedView else { return nil }
            return .fieldEditor(.init(value: field), editor.selectedRanges)
        }
        guard let view = window.firstResponder as? NSView, view !== excludedView else { return nil }
        if let scope {
            guard view.isDescendant(of: scope) else { return nil }
        } else {
            guard view.window === window else { return nil }
        }
        return .responder(.init(value: view))
    }

    /// Restores focus in `window`. When `requireVisibleInWindow` is true, hidden
    /// or detached views fall back to clearing first responder.
    @discardableResult
    mutating func restore(in window: NSWindow, requireVisibleInWindow: Bool = false) -> Bool {
        switch self {
        case .none:
            window.makeFirstResponder(nil)
            return false
        case .responder(let ref):
            guard let responder = ref.value else {
                self = .none
                window.makeFirstResponder(nil)
                return false
            }
            if requireVisibleInWindow, let view = responder as? NSView,
               view.window !== window || view.isHiddenOrHasHiddenAncestor {
                self = .none
                window.makeFirstResponder(nil)
                return false
            }
            return window.makeFirstResponder(responder)
        case .fieldEditor(let ref, let ranges):
            guard let field = ref.value else {
                self = .none
                window.makeFirstResponder(nil)
                return false
            }
            if requireVisibleInWindow,
               field.window !== window || field.isHiddenOrHasHiddenAncestor {
                self = .none
                window.makeFirstResponder(nil)
                return false
            }
            // Begin native field editing synchronously before restoring its
            // selection; merely assigning firstResponder can defer select-all.
            field.selectText(nil)
            if let textView = field.currentEditor() as? NSTextView, !ranges.isEmpty {
                textView.selectedRanges = ranges
            } else if let first = ranges.first?.rangeValue {
                field.currentEditor()?.selectedRange = first
            }
            return field.currentEditor() != nil
        }
    }

    private static func editingField(in view: NSView, editor: NSTextView) -> NSTextField? {
        if let field = view as? NSTextField, field.currentEditor() === editor { return field }
        for child in view.subviews {
            if let field = editingField(in: child, editor: editor) { return field }
        }
        return nil
    }
}
