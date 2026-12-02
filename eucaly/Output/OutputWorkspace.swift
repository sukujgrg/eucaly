import AppKit
import SwiftUI

nonisolated struct OutputWorkspaceRecord: Codable, Equatable, Identifiable, Sendable {
    static let creationLimit = 4
    // Accept existing saved documents above the creation limit without deleting
    // workspaces, assignments or recovery records during restoration.
    static let legacyPersistenceLimit = 32
    static let primaryID = UUID(uuidString: "00000000-0000-4000-8000-000000000100")!
    static let primary = Self(id: primaryID, name: "Home")
    var id: UUID
    var name: String
    var monitorAudioLocally = true

    init(id: UUID, name: String, monitorAudioLocally: Bool = true) {
        self.id = id; self.name = name; self.monitorAudioLocally = monitorAudioLocally
    }

    static func normalizedName(_ name: String) -> String? {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 160, !value.contains(where: \.isNewline) else { return nil }
        return value
    }

    private enum CodingKeys: String, CodingKey { case id, name, monitorAudioLocally }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        // Unset preferences use the current default. An explicit saved off
        // remains off across migration, restoration and later default changes.
        monitorAudioLocally = try c.decodeIfPresent(Bool.self, forKey: .monitorAudioLocally) ?? true
    }
}

/// Runtime lifecycle for a workspace's output program. Intentionally not Codable:
/// persisted profile documents retain assignments and appearance, never live phase.
nonisolated enum WorkspaceProgramPhase: Equatable, Sendable {
    enum PresentationState: Equatable, Sendable {
        case live
        case hidden
        case cleared(slidesVisible: Bool)
    }

    case stopped
    case standby
    case backgroundOnly
    case presenting(PresentationState)
}

/// Lives with the app, independently of native tab visibility and controls windows.
@MainActor
final class OutputWorkspaceProgram {
    let id: UUID
    let media: OutputMediaRuntime
    let actionClock = OutputActionClock()
    var ownership = OutputOwnership()
    weak var session: PresentationSession?
    var retainedSession: PresentationSession?
    var flow = PresentationFlowController()
    private(set) var phase: WorkspaceProgramPhase = .stopped
    private(set) var snapshot = OutputContentSnapshot(visible: false)

    var isStarted: Bool {
        if case .presenting = phase { return true }
        return false
    }

    var isBackgroundOpen: Bool {
        if case .backgroundOnly = phase { return true }
        return false
    }

    init(id: UUID, media: OutputMediaRuntime? = nil) { self.id = id; self.media = media ?? OutputMediaRuntime() }

    func acceptSnapshot(_ next: OutputContentSnapshot, activate: Bool) {
        snapshot = next
        let hasForeground = next.localMedia != nil || !next.current.isEmpty
        if activate {
            phase = hasForeground
                ? .presenting(next.visible ? .live : .hidden)
                : .presenting(.cleared(slidesVisible: next.visible))
        } else if case .presenting = phase {
            phase = hasForeground
                ? .presenting(next.visible ? .live : .hidden)
                : .presenting(.cleared(slidesVisible: next.visible))
        }
        // Preserve outer .stopped / .standby / .backgroundOnly phase on non-activating refreshes.
    }

    func hide() {
        switch phase {
        case .presenting(.live):
            phase = .presenting(.hidden)
        case .presenting(.cleared(slidesVisible: true)):
            phase = .presenting(.cleared(slidesVisible: false))
        case .presenting(.hidden), .presenting(.cleared(slidesVisible: false)),
             .stopped, .standby, .backgroundOnly:
            break
        }
        if snapshot.visible {
            snapshot.visible = false
            snapshot.revision &+= 1
        }
    }

    func clear() {
        switch phase {
        case .presenting(.live):
            phase = .presenting(.cleared(slidesVisible: true))
        case .presenting(.hidden):
            phase = .presenting(.cleared(slidesVisible: false))
        case .presenting(.cleared), .stopped, .standby, .backgroundOnly:
            break
        }
        snapshot.current = .empty
        snapshot.next = nil
        snapshot.localMedia = nil
        snapshot.acceptedPDF = nil
        snapshot.kind = .empty
        snapshot.revision &+= 1
    }

    func openBackground() {
        guard !isStarted else { return }
        phase = .backgroundOnly
        snapshot.visible = false
    }

    func stop() {
        ownership.revoke()
        phase = .stopped
        snapshot = .init(source: id, visible: false, revision: snapshot.revision &+ 1)
    }

    /// Reconciles phase and snapshot against whether any output is open.
    /// Returns true when an active presentation was torn down due to zero open outputs.
    @discardableResult
    func reconcileRunning(_ running: Bool) -> Bool {
        if !running {
            let wasStarted = isStarted
            if wasStarted, snapshot.visible {
                snapshot.visible = false
                snapshot.revision &+= 1
            }
            phase = .stopped
            ownership.revoke()
            return wasStarted
        }
        if phase == .stopped {
            phase = .standby
        }
        return false
    }
}

extension OutputProfileStore {
    var canAddWorkspace: Bool { recoveryNotice == nil && document.workspaces.count < OutputWorkspaceRecord.creationLimit }
    @discardableResult
    func addWorkspace(name: String? = nil) -> UUID? {
        guard canAddWorkspace else { return nil }
        let id = UUID()
        var number = document.workspaces.count + 1
        while document.workspaces.contains(where: { $0.name == "Workspace \(number)" }) { number += 1 }
        edit { $0.workspaces.append(.init(id: id, name: name ?? "Workspace \(number)")) }
        return document.workspaces.contains(where: { $0.id == id }) ? id : nil
    }
    @discardableResult
    func renameWorkspace(_ id: UUID, name: String) -> Bool {
        guard recoveryNotice == nil, let name = OutputWorkspaceRecord.normalizedName(name),
              document.workspaces.contains(where: { $0.id == id }) else { return false }
        edit { doc in if let i = doc.workspaces.firstIndex(where: { $0.id == id }) { doc.workspaces[i].name = name } }
        return document.workspaces.first { $0.id == id }?.name == name
    }
    func workspaceRemovalProblem(_ id: UUID) -> String? {
        guard recoveryNotice == nil else { return recoveryNotice }
        guard document.workspaces.contains(where: { $0.id == id }) else { return "This workspace no longer exists." }
        guard document.workspaces.count > 1 else { return "Keep at least one workspace." }
        let assigned = document.destinations.filter { $0.workspaceID == id }
        guard assigned.isEmpty else {
            return "Move or remove the assigned outputs before deleting this workspace: " + assigned.map(destinationLabel).joined(separator: ", ") + ". Disabled outputs also retain their assignment."
        }
        return nil
    }
    func destinationLabel(_ destination: OutputDestinationConfiguration) -> String {
        destination.name + (destination.networkSettings.map { " (" + (destination.networkTechnology?.title ?? "Network") + ": " + $0.sourceName + ")" } ?? "")
    }
    func workspaceName(_ id: UUID?) -> String {
        document.workspaces.first { $0.id == id }?.name ?? "Unassigned"
    }
    /// Settings and toolbar labels; disambiguates duplicate workspace names by UUID prefix.
    func managementWorkspaceName(_ id: UUID?) -> String {
        guard let id else { return workspaceName(nil) }
        guard let record = document.workspaces.first(where: { $0.id == id }) else { return "Unassigned" }
        if document.workspaces.filter({ $0.name == record.name }).count > 1 {
            return record.name + " · " + String(id.uuidString.prefix(8))
        }
        return record.name
    }
}

/// The controls are hosted by an AppKit workspace window. This view has no
/// responsibility for creating sessions or discovering/managing native windows.
struct OutputWorkspaceView: View {
    let session: PresentationSession
    let commands: OutputWorkspaceCommands
    @StateObject private var menu: OutputWorkspaceMenuController
    init(session: PresentationSession, commands: OutputWorkspaceCommands, workspaces: OutputWorkspaceWindows) {
        self.session = session; self.commands = commands
        _menu = StateObject(wrappedValue: OutputWorkspaceMenuController(workspaces: workspaces, workspaceID: session.outputSourceID))
    }
    var body: some View {
        ContentView(session: session, commands: commands, workspaceMenu: menu)
    }
}
