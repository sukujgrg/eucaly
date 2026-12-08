import AppKit
import Combine
import SwiftUI

/// Zero-size key-view landing inside the detail host. SwiftUI hosting views do
/// not always advertise `canBecomeKeyView`, so Tab from the sidebar needs an
/// AppKit-owned entry that still lives in the detail region.
private final class WorkspaceDetailKeyPortal: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var canBecomeKeyView: Bool { window != nil && !isHiddenOrHasHiddenAncestor }
    override var acceptsFirstResponder: Bool { true }
}

private struct WorkspaceDetailKeyPortalBridge: NSViewRepresentable {
    let portal: WorkspaceDetailKeyPortal

    func makeNSView(context: Context) -> WorkspaceDetailKeyPortal { portal }
    func updateNSView(_ nsView: WorkspaceDetailKeyPortal, context: Context) {}
}

/// One native split belongs to each retained workspace's controls. Parking or
/// collapsing it does not dismantle sidebar observers, detail state or output.
@MainActor
final class WorkspaceSplitViewController: NSSplitViewController {
    static let minimumSidebarWidth: CGFloat = 280
    static let initialSidebarWidth: CGFloat = 320
    static let maximumSidebarWidth: CGFloat = 520
    static let minimumDetailWidth: CGFloat = 520
    static let sidebarWidthPreferenceKey = "workspace.sidebarWidth"

    private enum Lifecycle {
        case active(SidebarWidthPhase)
        case detached
    }

    private enum SidebarWidthPhase: Equatable {
        case pendingInitialPlacement(targetWidth: CGFloat, persistedRawWidth: CGFloat?)
        case placingInitialDivider(targetWidth: CGFloat, persistedRawWidth: CGFloat?)
        case settled(width: CGFloat)
        case dirty(current: CGFloat, persisted: CGFloat?)
    }

    let sidebarController: SidebarViewController
    let workspacesAccessory: WorkspaceSidebarAccessoryController
    let detailController: NSHostingController<AnyView>
    let sidebarItem: NSSplitViewItem
    let detailItem: NSSplitViewItem
    weak var toolbarController: PresentationToolbarController?
    private let defaults: UserDefaults
    private let detailKeyPortal: WorkspaceDetailKeyPortal
    private var lifecycle: Lifecycle
    private var splitResizeSubscription: AnyCancellable?

    init(configuration: SidebarConfiguration, workspaceMenu: OutputWorkspaceMenuController,
         defaults: UserDefaults, detail: AnyView) {
        self.defaults = defaults
        let persistedRaw = Self.rawPersistedSidebarWidth(in: defaults)
        let initialTarget = persistedRaw.map(Self.clampedSidebarWidth) ?? Self.initialSidebarWidth
        lifecycle = .active(.pendingInitialPlacement(targetWidth: initialTarget, persistedRawWidth: persistedRaw))
        let detailKeyPortal = WorkspaceDetailKeyPortal()
        self.detailKeyPortal = detailKeyPortal
        sidebarController = SidebarViewController(configuration: configuration, defaults: defaults)
        workspacesAccessory = WorkspaceSidebarAccessoryController(controls: workspaceMenu)
        detailController = NSHostingController(rootView: Self.hostedDetail(detail, portal: detailKeyPortal))
        detailController.sceneBridgingOptions = []
        detailController.sizingOptions = [.minSize]
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarController)
        sidebarItem.minimumThickness = Self.minimumSidebarWidth
        sidebarItem.maximumThickness = Self.maximumSidebarWidth
        // Preserve the operator's absolute width across window resizes and
        // fullscreen transitions while keeping AppKit's default sidebar holding
        // priority (260): above detail (250), below divider drag (490).
        sidebarItem.preferredThicknessFraction = NSSplitViewItem.unspecifiedDimension
        sidebarItem.addTopAlignedAccessoryViewController(workspacesAccessory)
        // Operator controls occupy an adjacent content pane. Extending and
        // mirroring this hierarchy beneath the sidebar duplicates interactive
        // controls and can leave a reserved column after sidebar collapse.
        detailItem = NSSplitViewItem(viewController: detailController)
        detailItem.minimumThickness = Self.minimumDetailWidth
        detailItem.allowsFullHeightLayout = true
        detailItem.titlebarSeparatorStyle = .none
        super.init(nibName: nil, bundle: nil)
        addSplitViewItem(sidebarItem)
        addSplitViewItem(detailItem)
        splitResizeSubscription = NotificationCenter.default
            .publisher(for: NSSplitView.didResizeSubviewsNotification, object: splitView)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.handleSplitViewDidResize() }
            }
        repairWorkspaceKeyViewLoop()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard case .active(.pendingInitialPlacement(let targetWidth, let persistedRaw)) = lifecycle,
              !sidebarItem.isCollapsed,
              splitView.bounds.width >= targetWidth + Self.minimumDetailWidth + splitView.dividerThickness else { return }
        lifecycle = .active(.placingInitialDivider(targetWidth: targetWidth, persistedRawWidth: persistedRaw))
        splitView.setPosition(targetWidth, ofDividerAt: 0)
        let measured = sidebarController.view.frame.width
        let placedWidth = Self.clampedSidebarWidth(measured > 0 ? measured : targetWidth)
        if let persistedRaw, abs(placedWidth - persistedRaw) >= 0.5 {
            lifecycle = .active(.dirty(current: placedWidth, persisted: persistedRaw))
            scheduleWidthPersistenceFlush()
        } else {
            lifecycle = .active(.settled(width: placedWidth))
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard case .active = lifecycle else { return }
        toolbarController?.install(in: view.window)
        repairWorkspaceKeyViewLoop()
    }

    func update(configuration: SidebarConfiguration, detail: AnyView) {
        guard case .active = lifecycle else { return }
        sidebarController.update(configuration)
        detailController.rootView = Self.hostedDetail(detail, portal: detailKeyPortal)
        repairWorkspaceKeyViewLoop()
    }

    private func handleSplitViewDidResize() {
        guard !sidebarItem.isCollapsed else { return }
        let rawWidth = sidebarController.view.frame.width
        guard rawWidth >= Self.minimumSidebarWidth - 1,
              rawWidth <= Self.maximumSidebarWidth + 1 else { return }
        let width = Self.clampedSidebarWidth(rawWidth)
        switch lifecycle {
        case .active(.settled(let settledWidth)):
            guard abs(width - settledWidth) >= 0.5 else { return }
            lifecycle = .active(.dirty(current: width, persisted: settledWidth))
            scheduleWidthPersistenceFlush()
        case .active(.dirty(_, let persistedWidth)):
            if let persistedWidth, abs(width - persistedWidth) < 0.5 {
                lifecycle = .active(.settled(width: persistedWidth))
            } else {
                lifecycle = .active(.dirty(current: width, persisted: persistedWidth))
            }
        case .active(.pendingInitialPlacement), .active(.placingInitialDivider), .detached:
            return
        }
    }

    /// Divider drags run inside `.eventTracking`. Deferring writes onto `.default`
    /// avoids `UserDefaults.didChangeNotification` churn on every drag frame.
    private func scheduleWidthPersistenceFlush() {
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated { self?.flushPersistedSidebarWidth() }
        }
    }

    private func flushPersistedSidebarWidth() {
        guard case .active(.dirty(let current, _)) = lifecycle else { return }
        lifecycle = .active(.settled(width: current))
        defaults.set(Double(current), forKey: Self.sidebarWidthPreferenceKey)
    }

    private static func rawPersistedSidebarWidth(in defaults: UserDefaults) -> CGFloat? {
        guard let number = defaults.object(forKey: sidebarWidthPreferenceKey) as? NSNumber else { return nil }
        let value = CGFloat(number.doubleValue)
        guard value.isFinite, value > 0 else { return nil }
        return value
    }

    static func clampedSidebarWidth(_ width: CGFloat) -> CGFloat {
        min(max(width, minimumSidebarWidth), maximumSidebarWidth)
    }

    private static func hostedDetail(_ detail: AnyView, portal: WorkspaceDetailKeyPortal) -> AnyView {
        AnyView(
            detail.background(alignment: .topLeading) {
                WorkspaceDetailKeyPortalBridge(portal: portal)
                    .frame(width: 0, height: 0)
            }
        )
    }

    private func repairWorkspaceKeyViewLoop() {
        guard case .active = lifecycle else { return }
        // Workspaces sits outside the scrolling sidebar; splice it into the
        // explicit Tab chain while autorecalculation remains disabled.
        sidebarController.keyViewPredecessor = workspacesAccessory.controls.button
        sidebarController.keyViewSuccessor = detailKeyPortal
        sidebarController.repairKeyViewLoop()
    }

    func detach() {
        guard case .active = lifecycle else { return }
        flushPersistedSidebarWidth()
        lifecycle = .detached
        splitResizeSubscription = nil
        toolbarController?.retire()
        toolbarController = nil
        sidebarController.detach()
        workspacesAccessory.detach()
        // AppKit may retain fullscreen split surfaces after controls close.
        // Retire the nested renderer's callbacks/state at the same boundary.
        detailController.rootView = AnyView(EmptyView())
        detailController.view.layoutSubtreeIfNeeded()
    }
}
