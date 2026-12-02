import AppKit

/// Presentation key equivalents share one definition and one explicit-window
/// dispatch path. Focus is never an authority for a different window's outputs.
@MainActor
enum WorkspacePresentationCommand: CaseIterable {
    case toggleSlides, stopOutputs

    var keyEquivalent: String { "\r" }
    var modifiers: NSEvent.ModifierFlags {
        self == .toggleSlides ? .command : [.command, .shift]
    }
    var shortcutDescription: String {
        self == .toggleSlides ? "⌘Return" : "⇧⌘Return"
    }

    static func matching(_ event: NSEvent) -> Self? {
        guard event.type == .keyDown else { return nil }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        // Return and keypad Enter are the same presentation action. Ignore
        // hardware flags such as numericPad, function and Caps Lock.
        guard event.charactersIgnoringModifiers == "\r" || event.charactersIgnoringModifiers == "\u{3}" else { return nil }
        return allCases.first { $0.modifiers == modifiers }
    }

    private static func coordinator(in window: NSWindow?) -> OutputCoordinator? {
        // Native sheets and app-modal dialogs own their key equivalents, notably
        // the cleanup review's Command-Return Apply. Unrelated panels never
        // inherit a presentation target from the last focused workspace.
        guard let window, window.attachedSheet == nil, window.sheetParent == nil,
              NSApp.modalWindow == nil else { return nil }
        if let controls = window as? OutputWorkspaceWindow {
            return controls.workspaceSession?.outputCoordinator
        }
        guard let projection = window as? PresentationWindow, projection.outputDestinationID != nil else { return nil }
        return projection.outputCoordinator
    }

    func controlPlaneCommand(for workspaceID: UUID) -> WorkspaceCommand {
        switch self {
        case .toggleSlides: return .toggleSlides(workspaceID: workspaceID)
        case .stopOutputs: return .stop(workspaceID: workspaceID)
        }
    }

    func isEnabled(in window: NSWindow?, outputs: OutputCoordinator, controlPlane: WorkspaceControlPlane? = nil) -> Bool {
        guard Self.coordinator(in: window) === outputs,
              let workspaceID = outputs.commandWorkspaceID(for: window) else { return false }
        let plane = controlPlane ?? WorkspaceControlPlane(outputs: outputs)
        return plane.preflight(controlPlaneCommand(for: workspaceID)) == nil
    }

    func perform(in window: NSWindow?, outputs: OutputCoordinator, controlPlane: WorkspaceControlPlane? = nil) {
        guard Self.coordinator(in: window) === outputs,
              let workspaceID = outputs.commandWorkspaceID(for: window) else { return }
        let plane = controlPlane ?? WorkspaceControlPlane(outputs: outputs)
        let command = controlPlaneCommand(for: workspaceID)
        guard plane.preflight(command) == nil else { return }
        // A held Return must not repeatedly show and hide the program. A menu
        // click still works regardless of the previous keyboard event.
        if let event = NSApp.currentEvent, Self.matching(event) == self, event.isARepeat { return }
        _ = plane.execute(command)
    }

    static func handleKeyEquivalent(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard let command = matching(event), let outputs = coordinator(in: window) else { return false }
        let controlPlane: WorkspaceControlPlane? = if let app = NSApp.delegate as? AppDelegate, app.outputs === outputs {
            app.controlPlane
        } else {
            nil
        }
        if !event.isARepeat { command.perform(in: window, outputs: outputs, controlPlane: controlPlane) }
        // Consume recognized but disabled commands too: an empty Current must
        // never let Command-Return fall through to Search's Preview default.
        return true
    }
}
