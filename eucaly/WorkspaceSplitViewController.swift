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

/// One native split belongs to each retained workspace's controls. Parking or
/// collapsing it does not dismantle sidebar observers, detail state or output.
@MainActor
final class WorkspaceSplitViewController: NSSplitViewController {
    static let initialSidebarWidth: CGFloat = 320
    let sidebarController: SidebarViewController
    let workspacesAccessory: WorkspaceSidebarAccessoryController
    let detailController: NSHostingController<AnyView>
    let sidebarItem: NSSplitViewItem
    let detailItem: NSSplitViewItem
    weak var toolbarController: PresentationToolbarController?
    private let detailKeyPortal = WorkspaceDetailKeyPortal()
    private var initialSidebarWidthPending = true
    private var chromeThemeSubscription: AnyCancellable?

    init(configuration: SidebarConfiguration, workspaceMenu: OutputWorkspaceMenuController,
         defaults: UserDefaults, detail: AnyView) {
        sidebarController = SidebarViewController(configuration: configuration, defaults: defaults)
        workspacesAccessory = WorkspaceSidebarAccessoryController(controls: workspaceMenu)
        detailController = NSHostingController(rootView: detail)
        detailController.sceneBridgingOptions = []
        detailController.sizingOptions = [.minSize]
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarController)
        sidebarItem.minimumThickness = 260
        sidebarItem.maximumThickness = 520
        // Preserve the operator's absolute width on entering fullscreen.
        sidebarItem.preferredThicknessFraction = NSSplitViewItem.unspecifiedDimension
        sidebarItem.holdingPriority = .defaultHigh
        // Operator controls occupy an adjacent content pane. Extending and
        // mirroring this hierarchy beneath the sidebar duplicates interactive
        // controls and can leave a reserved column after sidebar collapse.
        detailItem = NSSplitViewItem(viewController: detailController)
        detailItem.minimumThickness = 520
        super.init(nibName: nil, bundle: nil)
        addSplitViewItem(sidebarItem)
        addSplitViewItem(detailItem)
        // Workspace switcher is the first row of the sidebar column, not a
        // topAlignedAccessory (that read as a stitched chip over the scroll).
        sidebarController.attachWorkspaceChrome(workspacesAccessory)
        installDetailKeyPortal()
        repairWorkspaceKeyViewLoop()
        chromeThemeSubscription = NotificationCenter.default.publisher(for: .chromeThemeDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyChromeTheme() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard initialSidebarWidthPending,
              splitView.bounds.width >= Self.initialSidebarWidth + detailItem.minimumThickness + splitView.dividerThickness else { return }
        initialSidebarWidthPending = false
        splitView.setPosition(Self.initialSidebarWidth, ofDividerAt: 0)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        toolbarController?.install(in: view.window)
        repairWorkspaceKeyViewLoop()
        applyChromeTheme()
    }

    private func applyChromeTheme() {
        sidebarController.applyChromeSurfaceStyle()
        workspacesAccessory.applyChromeSurfaceStyle()
    }

    func update(configuration: SidebarConfiguration, detail: AnyView) {
        sidebarController.update(configuration)
        detailController.rootView = detail
        installDetailKeyPortal()
        repairWorkspaceKeyViewLoop()
    }

    private func installDetailKeyPortal() {
        let host = detailController.view
        if detailKeyPortal.superview !== host {
            detailKeyPortal.removeFromSuperview()
            detailKeyPortal.translatesAutoresizingMaskIntoConstraints = false
            host.addSubview(detailKeyPortal)
            NSLayoutConstraint.activate([
                detailKeyPortal.widthAnchor.constraint(equalToConstant: 0),
                detailKeyPortal.heightAnchor.constraint(equalToConstant: 0),
                detailKeyPortal.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                detailKeyPortal.topAnchor.constraint(equalTo: host.topAnchor)
            ])
        }
    }

    private func repairWorkspaceKeyViewLoop() {
        // Workspaces is the first sidebar-column control; splice it into the
        // explicit Tab chain while autorecalculation remains disabled.
        sidebarController.keyViewPredecessor = workspacesAccessory.controls.button
        sidebarController.keyViewSuccessor = detailKeyPortal
        sidebarController.repairKeyViewLoop()
    }

    func detach() {
        chromeThemeSubscription = nil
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
