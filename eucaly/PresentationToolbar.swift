import AppKit
import Combine

/// One native toolbar belongs to each retained workspace's split coordinator.
@MainActor
final class PresentationToolbarController: NSObject, NSToolbarDelegate, NSToolbarItemValidation {
    static let sidebarID = NSToolbarItem.Identifier("workspace.sidebar")
    static let slidesID = NSToolbarItem.Identifier("projection.visibility")
    static let searchID = NSToolbarItem.Identifier("library.search")
    static let updateID = NSToolbarItem.Identifier("app.update")
    static let sidebarSeparatorID = NSToolbarItem.Identifier("workspace.sidebar-divider")
    static let networkID = NSToolbarItem.Identifier("output.network")
    static let appearanceID = NSToolbarItem.Identifier("output.appearance")
    static let backgroundID = NSToolbarItem.Identifier("output.background")
    static let thumbnailsID = NSToolbarItem.Identifier("workspace.thumbnails")
    let toolbar: NSToolbar
    let quickControls: OutputQuickControlsController
    let thumbnailControls: ThumbnailSettingsMenuController
    private let session: PresentationSession
    private let updates: AppUpdateViewModel
    private var controlPlane: WorkspaceControlPlane?
    private let lifecycleBox: LifecycleBox
    private var resolvedControlPlane: WorkspaceControlPlane {
        controlPlane ?? session.outputCoordinator.makeControlPlane()
    }
    private var lifecycle: Lifecycle {
        get { lifecycleBox.state }
        set { lifecycleBox.state = newValue }
    }
    private(set) weak var splitController: NSSplitViewController?
    private weak var installedWindow: NSWindow?
    private var items: [NSToolbarItem.Identifier: NSToolbarItem] = [:]
    private var observations: Set<AnyCancellable> = []
    private var collapseObservation: NSKeyValueObservation?
    private var renderTask: Task<Void, Never>?
    private struct SlidesChrome: Equatable {
        let isEmpty: Bool
        let showing: Bool
    }
    private struct SidebarChrome: Equatable {
        let isCollapsed: Bool
    }
    private var slidesChrome: SlidesChrome?
    private var sidebarChrome: SidebarChrome?

    init(session: PresentationSession, updates: AppUpdateViewModel,
         thumbnailDefaults: UserDefaults, toggleSlides: @escaping () -> Void,
         searchLibrary: @escaping () -> Void, manageOutputs: @escaping () -> Void,
         manageProfiles: @escaping () -> Void = {},
         controlPlane: WorkspaceControlPlane? = nil) {
        self.session = session; self.updates = updates; self.controlPlane = controlPlane
        // AppKit synchronizes item insertions/removals among toolbars sharing
        // an identifier. Each retained controls lifetime is its own family:
        // tracking associations and reminder layout must never cross owners.
        toolbar = NSToolbar(identifier: "eucaly.workspace.\(session.outputSourceID).\(UUID())")
        let lifecycleBox = LifecycleBox(Handlers(
            toggleSlides: toggleSlides, searchLibrary: searchLibrary,
            manageOutputs: manageOutputs, manageProfiles: manageProfiles))
        self.lifecycleBox = lifecycleBox
        quickControls = OutputQuickControlsController(
            outputs: session.outputCoordinator,
            workspaceID: session.outputSourceID,
            manageOutputs: { lifecycleBox.state.handlers?.manageOutputs() },
            manageProfiles: { lifecycleBox.state.handlers?.manageProfiles() },
            controlPlane: controlPlane
        )
        thumbnailControls = ThumbnailSettingsMenuController(defaults: thumbnailDefaults)
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        let outputs = session.outputCoordinator
        // Session playback ticks publish frequently. Coalesce onto the next
        // main turn; menu topology still rebuilds only when quick-control state changes.
        Publishers.MergeMany([
            session.objectWillChange.eraseToAnyPublisher(), outputs.objectWillChange.eraseToAnyPublisher(),
            outputs.profiles.objectWillChange.eraseToAnyPublisher(), outputs.displays.objectWillChange.eraseToAnyPublisher()
        ])
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in self?.scheduleRender() }.store(in: &observations)
        // Update chrome (label, tooltip, reminder insert/remove) must stay aligned
        // with validateToolbarItem in the same main turn. Coalescing here lets AX
        // disable the reminder before renderUpdate rewrites its help text.
        updates.$state.receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.render() }.store(in: &observations)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.lifecycle.isActive else { return }
                self.thumbnailControls.refresh()
                if let item = self.items[Self.thumbnailsID] as? NSMenuToolbarItem {
                    self.thumbnailControls.apply(to: item)
                }
            }.store(in: &observations)
        render()
    }

    func attachSidebar(split: NSSplitViewController) {
        guard lifecycle.isActive else { return }
        precondition(splitController == nil || splitController === split)
        splitController = split
        collapseObservation = split.splitViewItems.first?.observe(\.isCollapsed, options: [.new]) { [weak self] _, _ in
            // AppKit split-item layout and its KVO delivery are main-thread work.
            MainActor.assumeIsolated { self?.renderSidebar() }
        }
        renderSidebar()
    }

    func updateActions(toggleSlides: @escaping () -> Void, searchLibrary: @escaping () -> Void,
                       manageOutputs: @escaping () -> Void, manageProfiles: @escaping () -> Void = {},
                       controlPlane: WorkspaceControlPlane? = nil) {
        guard lifecycle.isActive else { return }
        if let controlPlane {
            self.controlPlane = controlPlane
            quickControls.controlPlane = controlPlane
        }
        lifecycle = .active(Handlers(toggleSlides: toggleSlides, searchLibrary: searchLibrary,
                                     manageOutputs: manageOutputs, manageProfiles: manageProfiles))
    }

    /// Native toolbar viewers can outlive their window under accessibility or
    /// fullscreen retention. Final disposal ends command ownership immediately.
    func retire() {
        lifecycle = .retired
        renderTask?.cancel()
        renderTask = nil
        observations.removeAll()
        collapseObservation = nil
        splitController = nil
        installedWindow = nil
        controlPlane = nil
        toolbar.delegate = nil
        quickControls.retire()
        thumbnailControls.retire()
        for item in items.values { item.target = nil; item.action = nil; item.isEnabled = false }
    }

    func install(in window: NSWindow?) {
        guard lifecycle.isActive, let window, splitController?.viewIfLoaded?.window === window else { return }
        installedWindow = window
        if window.toolbar !== toolbar { window.toolbar = toolbar }
        syncBackgroundHostWindow()
        render()
    }

    /// Background Choose… may only sheet on the window while this toolbar is
    /// mounted. Parked controls clear the host so they cannot present on another
    /// workspace's window after an in-place switch.
    private func syncBackgroundHostWindow() {
        guard let window = installedWindow, window.toolbar === toolbar else {
            quickControls.park(toolbar: toolbar)
            return
        }
        quickControls.mount(on: window, toolbar: toolbar)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        // Spacers separate titled Network/Background from icon-only Appearance/
        // Thumbnails so Liquid Glass does not merge text and symbol actions.
        var result: [NSToolbarItem.Identifier] = [.flexibleSpace, Self.sidebarID, Self.sidebarSeparatorID,
            Self.networkID, .space,
            Self.appearanceID, .space, Self.backgroundID, .space, Self.thumbnailsID,
            .flexibleSpace, Self.searchID, .space, Self.slidesID]
        if updates.state.availableVersion != nil { result += [.space, Self.updateID] }
        return result
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if let item = items[identifier] { return item }
        if identifier == Self.sidebarSeparatorID, let split = splitController {
            let item = NSTrackingSeparatorToolbarItem(identifier: identifier, splitView: split.splitView, dividerIndex: 0)
            items[identifier] = item
            return item
        }
        // App-owned identifiers are required for explicit command targets.
        // AppKit owns reserved identifiers such as .toggleSidebar and bypasses
        // this factory, routing those actions through the first responder.
        // Setting isBordered gives standard NSToolbarItems their Liquid Glass
        // button platter and native spacing beside tracking separators.
        if identifier == Self.sidebarID || identifier == Self.slidesID || identifier == Self.searchID || identifier == Self.updateID {
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.isBordered = true
            item.target = self
            switch identifier {
            case Self.sidebarID:
                item.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: nil)
                item.action = #selector(toggleSidebar(_:))
                let chrome = sidebarChromeState()
                sidebarChrome = chrome
                applySidebarChrome(chrome, to: item)
            case Self.slidesID:
                item.action = #selector(toggleSlides(_:))
                item.style = .prominent
                let chrome = slidesChromeState()
                slidesChrome = chrome
                applySlidesChrome(chrome, to: item)
            case Self.updateID:
                item.label = "Update available: eucaly " + (updates.state.availableVersion ?? "")
                item.paletteLabel = item.label
                item.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: nil)
                item.action = #selector(showUpdate(_:))
            default:
                item.label = "Search Library"
                item.paletteLabel = item.label
                item.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
                item.action = #selector(searchLibrary(_:))
                item.toolTip = "Search Library (⌘F)"
            }
            if identifier == Self.sidebarID || identifier == Self.searchID || identifier == Self.slidesID {
                item.visibilityPriority = .high
            }
            items[identifier] = item
            return item
        }
        let item: NSMenuToolbarItem
        switch identifier {
        case Self.networkID:
            item = NSMenuToolbarItem(itemIdentifier: identifier)
            quickControls.apply(network: item)
        case Self.appearanceID:
            item = NSMenuToolbarItem(itemIdentifier: identifier)
            quickControls.apply(appearance: item)
        case Self.backgroundID:
            item = NSMenuToolbarItem(itemIdentifier: identifier)
            quickControls.apply(background: item)
        case Self.thumbnailsID:
            item = NSMenuToolbarItem(itemIdentifier: identifier)
            thumbnailControls.apply(to: item)
        default: return nil
        }
        items[identifier] = item
        return item
    }

    private func scheduleRender() {
        guard lifecycle.isActive, renderTask == nil else { return }
        renderTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            self.renderTask = nil
            self.render()
        }
    }

    private func render() {
        guard lifecycle.isActive else { return }
        let nextSlidesChrome = slidesChromeState()
        if let slides = items[Self.slidesID], nextSlidesChrome != slidesChrome {
            slidesChrome = nextSlidesChrome
            applySlidesChrome(nextSlidesChrome, to: slides)
        }
        syncBackgroundHostWindow()
        quickControls.render()
        thumbnailControls.refresh()
        renderSidebar()
        applyMenuChrome()
        renderUpdate()
        // A parked toolbar can refresh controls, but cannot attach itself to
        // the window now displaying another workspace.
        guard let window = installedWindow, window.toolbar === toolbar else { return }
        let reminderIndex = toolbar.items.firstIndex { $0.itemIdentifier == Self.updateID }
        if updates.state.availableVersion != nil, reminderIndex == nil {
            toolbar.insertItem(withItemIdentifier: .space, at: toolbar.items.count)
            toolbar.insertItem(withItemIdentifier: Self.updateID, at: toolbar.items.count)
            renderUpdate()
        } else if updates.state.availableVersion == nil, let reminderIndex {
            toolbar.removeItem(at: reminderIndex)
            if reminderIndex > 0, toolbar.items[reminderIndex - 1].itemIdentifier == .space { toolbar.removeItem(at: reminderIndex - 1) }
        }
    }

    private func slidesChromeState() -> SlidesChrome {
        let canToggle = resolvedControlPlane.preflight(.toggleSlides(workspaceID: session.outputSourceID)) == nil
        return SlidesChrome(
            isEmpty: !canToggle,
            showing: canToggle && session.isPresenting && session.areSlidesVisible)
    }

    private func applySlidesChrome(_ chrome: SlidesChrome, to item: NSToolbarItem) {
        let label = chrome.showing ? "Hide Slides" : "Show Slides"
        item.label = label
        item.paletteLabel = label
        item.image = NSImage(systemSymbolName: chrome.showing ? "rectangle.slash" : "rectangle", accessibilityDescription: nil)
        item.isEnabled = !chrome.isEmpty
        item.toolTip = chrome.isEmpty ? "Load a document into Current to show slides."
            : "\(label) (\(WorkspacePresentationCommand.toggleSlides.shortcutDescription))"
    }

    private func sidebarChromeState() -> SidebarChrome {
        SidebarChrome(isCollapsed: splitController?.splitViewItems.first?.isCollapsed ?? false)
    }

    private func applySidebarChrome(_ chrome: SidebarChrome, to item: NSToolbarItem) {
        let label = chrome.isCollapsed ? "Show Sidebar" : "Hide Sidebar"
        item.label = label
        item.paletteLabel = label
        item.toolTip = "\(label) (⌃⌘S)"
    }

    private func renderSidebar() {
        guard let item = items[Self.sidebarID] else { return }
        let nextChrome = sidebarChromeState()
        guard nextChrome != sidebarChrome else { return }
        sidebarChrome = nextChrome
        applySidebarChrome(nextChrome, to: item)
    }

    private func applyMenuChrome() {
        if let item = items[Self.networkID] as? NSMenuToolbarItem {
            quickControls.apply(network: item)
        }
        if let item = items[Self.appearanceID] as? NSMenuToolbarItem {
            quickControls.apply(appearance: item)
        }
        if let item = items[Self.backgroundID] as? NSMenuToolbarItem {
            quickControls.apply(background: item)
        }
        if let item = items[Self.thumbnailsID] as? NSMenuToolbarItem {
            thumbnailControls.apply(to: item)
        }
    }

    private func renderUpdate() {
        guard let item = items[Self.updateID] else { return }
        item.label = updates.state.availableVersion.map { "Update available: eucaly " + $0 } ?? "Update"
        item.paletteLabel = item.label
        item.isEnabled = updates.state.availableVersion != nil && updates.state.canCheckForUpdates
        item.toolTip = item.isEnabled
            ? "Show update details for eucaly " + (updates.state.availableVersion ?? "")
            : item.label + ". Update controls are temporarily unavailable."
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        guard lifecycle.isActive else { return false }
        switch item.itemIdentifier {
        case Self.slidesID:
            return resolvedControlPlane.preflight(.toggleSlides(workspaceID: session.outputSourceID)) == nil
        case Self.updateID: return updates.state.availableVersion != nil && updates.state.canCheckForUpdates
        case Self.sidebarID: return splitController != nil
        case Self.networkID: return quickControls.network.isEnabled
        case Self.appearanceID: return quickControls.appearance.isEnabled
        case Self.backgroundID: return quickControls.background.isEnabled
        case Self.thumbnailsID: return thumbnailControls.chrome.isEnabled
        default: return true
        }
    }

    @objc func toggleSidebar(_ sender: Any?) {
        guard lifecycle.isActive else { return }
        splitController?.toggleSidebar(sender)
    }
    @objc private func toggleSlides(_ sender: Any?) {
        guard case .active(let handlers) = lifecycle else { return }
        guard resolvedControlPlane.execute(.toggleSlides(workspaceID: session.outputSourceID)).isExecuted else { return }
        handlers.toggleSlides()
    }
    @objc private func searchLibrary(_ sender: Any?) {
        guard case .active(let handlers) = lifecycle else { return }
        handlers.searchLibrary()
    }
    @objc private func showUpdate(_ sender: Any?) {
        if lifecycle.isActive, updates.state.availableVersion != nil { updates.checkForUpdates() }
    }

    private struct Handlers {
        let toggleSlides: () -> Void
        let searchLibrary: () -> Void
        let manageOutputs: () -> Void
        let manageProfiles: () -> Void
    }

    private enum Lifecycle {
        case active(Handlers)
        case retired

        var handlers: Handlers? {
            switch self {
            case .active(let handlers): return handlers
            case .retired: return nil
            }
        }

        var isActive: Bool {
            if case .active = self { return true }
            return false
        }
    }

    private final class LifecycleBox {
        var state: Lifecycle
        init(_ handlers: Handlers) {
            state = .active(handlers)
        }
    }
}
