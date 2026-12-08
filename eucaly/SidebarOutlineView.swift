import AppKit

nonisolated enum SidebarHighlightMetrics {
    static let horizontalInset: CGFloat = 10
    static let verticalInset: CGFloat = 0
    static let cornerRadius: CGFloat = 10
    static let hoverOpacity: CGFloat = 0.055
    static let pressedOpacity: CGFloat = 0.10
}

nonisolated enum SidebarOutlineItemID: Hashable, Sendable {
    case group(String)
    case library(URL)
    case playlist(UUID)
    case audio(URL)
    case window(CGWindowID)
}

nonisolated enum SidebarOutlineAction: Hashable, Sendable {
    case addToPlaylist
    case remove
    case revealInFinder
    case moveToTrash

    var title: String {
        switch self {
        case .addToPlaylist:
            "Add to Playlist"
        case .remove:
            "Remove"
        case .revealInFinder:
            "Reveal in Finder"
        case .moveToTrash:
            "Move to Trash"
        }
    }

    var systemImage: String {
        switch self {
        case .addToPlaylist:
            "plus"
        case .remove:
            "minus"
        case .revealInFinder:
            "folder"
        case .moveToTrash:
            "trash"
        }
    }
}

nonisolated enum SidebarOutlineItemStatus: Hashable, Sendable {
    case stoppedAudio
    case pausedAudio
    case playingAudio

    var systemImage: String {
        switch self {
        case .stoppedAudio:
            "stop.fill"
        case .pausedAudio:
            "pause.fill"
        case .playingAudio:
            "speaker.wave.2.fill"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .stoppedAudio:
            "Stopped background audio"
        case .pausedAudio:
            "Paused background audio"
        case .playingAudio:
            "Playing background audio"
        }
    }
}

// The outline snapshot is assembled off-main, then read by AppKit on the main
// actor. Items are immutable after initialization, so crossing that boundary is safe.
nonisolated final class SidebarOutlineItem: NSObject, @unchecked Sendable {
    let id: SidebarOutlineItemID
    let title: String
    let isMissing: Bool
    let children: [SidebarOutlineItem]
    let accessoryAction: SidebarOutlineAction?
    let contextActions: [SidebarOutlineAction]

    init(
        id: SidebarOutlineItemID,
        title: String,
        isMissing: Bool = false,
        children: [SidebarOutlineItem] = [],
        accessoryAction: SidebarOutlineAction? = nil,
        contextActions: [SidebarOutlineAction] = []
    ) {
        self.id = id
        self.title = title
        self.isMissing = isMissing
        self.children = children
        self.accessoryAction = accessoryAction
        self.contextActions = contextActions
        super.init()
    }

    var groupID: String? {
        guard case .group(let id) = id else { return nil }
        return id
    }
}

nonisolated struct SidebarOutlineModel: Sendable {
    let roots: [SidebarOutlineItem]
    let itemsByID: [SidebarOutlineItemID: SidebarOutlineItem]
    let parentGroupByItemID: [SidebarOutlineItemID: SidebarOutlineItem]
    let groupItemsByID: [String: SidebarOutlineItem]
    /// Depth-first leaf library URLs in the order the outline presents them.
    let leafLibraryURLs: [URL]
    /// Depth-first leaf playlist IDs in outline order.
    let leafPlaylistIDs: [UUID]

    init(roots: [SidebarOutlineItem]) {
        self.roots = roots

        var itemsByID: [SidebarOutlineItemID: SidebarOutlineItem] = [:]
        var parentGroupByItemID: [SidebarOutlineItemID: SidebarOutlineItem] = [:]
        var groupItemsByID: [String: SidebarOutlineItem] = [:]
        var leafLibraryURLs: [URL] = []
        var leafPlaylistIDs: [UUID] = []

        func index(_ item: SidebarOutlineItem, parent: SidebarOutlineItem?) {
            itemsByID[item.id] = item
            if let parent {
                parentGroupByItemID[item.id] = parent
            }
            if let groupID = item.groupID {
                groupItemsByID[groupID] = item
            }
            switch item.id {
            case .library(let url):
                leafLibraryURLs.append(url.standardizedFileURL)
            case .playlist(let id):
                leafPlaylistIDs.append(id)
            default:
                break
            }
            for child in item.children {
                index(child, parent: item)
            }
        }

        for root in roots {
            index(root, parent: nil)
        }

        self.itemsByID = itemsByID
        self.parentGroupByItemID = parentGroupByItemID
        self.groupItemsByID = groupItemsByID
        self.leafLibraryURLs = leafLibraryURLs
        self.leafPlaylistIDs = leafPlaylistIDs
    }

    static let empty = SidebarOutlineModel(roots: [])
}

nonisolated enum SidebarOutlineNavigationSection: Int, CaseIterable, Hashable, Sendable {
    case library
    case playlist
    case audio
    case window
}

nonisolated enum SidebarOutlineNavigationDirection: Equatable, Sendable {
    case up
    case down
}

@MainActor
final class SidebarOutlineNavigationCoordinator: NSObject {
    private struct Registration {
        let isAvailable: () -> Bool
        let hasVisibleRows: () -> Bool
        let focusHeader: () -> Bool
        let focusBoundaryRow: (SidebarOutlineNavigationDirection) -> Bool
    }

    private var registrations: [SidebarOutlineNavigationSection: Registration] = [:]

    func register(
        for section: SidebarOutlineNavigationSection,
        isAvailable: @escaping () -> Bool,
        hasVisibleRows: @escaping () -> Bool,
        focusHeader: @escaping () -> Bool,
        focusBoundaryRow: @escaping (SidebarOutlineNavigationDirection) -> Bool
    ) {
        registrations[section] = Registration(
            isAvailable: isAvailable,
            hasVisibleRows: hasVisibleRows,
            focusHeader: focusHeader,
            focusBoundaryRow: focusBoundaryRow
        )
    }

    func removeAllRegistrations() {
        registrations.removeAll()
    }

    func focusHeader(in section: SidebarOutlineNavigationSection) -> Bool {
        guard let registration = registrations[section], registration.isAvailable() else { return false }
        return registration.focusHeader()
    }

    func moveFromOutline(
        from section: SidebarOutlineNavigationSection,
        direction: SidebarOutlineNavigationDirection,
        restoreSourceFocus: () -> Void
    ) -> Bool {
        if direction == .up { return focusHeader(in: section) }
        return moveToAdjacentSection(from: section, direction: direction, restoreSourceFocus: restoreSourceFocus)
    }

    func moveFromHeader(
        from section: SidebarOutlineNavigationSection,
        direction: SidebarOutlineNavigationDirection,
        restoreSourceFocus: () -> Void
    ) -> Bool {
        if direction == .down, let registration = registrations[section],
           registration.isAvailable(), registration.hasVisibleRows() {
            if !registration.focusBoundaryRow(.down) { restoreSourceFocus() }
            return true
        }
        return moveToAdjacentSection(from: section, direction: direction, restoreSourceFocus: restoreSourceFocus)
    }

    private func moveToAdjacentSection(
        from section: SidebarOutlineNavigationSection,
        direction: SidebarOutlineNavigationDirection,
        restoreSourceFocus: () -> Void
    ) -> Bool {
        let orderedSections = SidebarOutlineNavigationSection.allCases
        guard let sourceIndex = orderedSections.firstIndex(of: section) else { return false }
        let candidateSections: [SidebarOutlineNavigationSection]
        switch direction {
        case .down:
            candidateSections = Array(orderedSections.dropFirst(sourceIndex + 1))
        case .up:
            candidateSections = Array(orderedSections.prefix(sourceIndex).reversed())
        }

        for candidateSection in candidateSections {
            guard let registration = registrations[candidateSection], registration.isAvailable() else { continue }
            let accepted: Bool
            if direction == .up, registration.hasVisibleRows() {
                accepted = registration.focusBoundaryRow(.up)
            } else {
                accepted = registration.focusHeader()
            }
            if !accepted { restoreSourceFocus() }
            return true
        }
        return false
    }
}

struct SidebarOutlineScrollRequest: Equatable {
    let id: UUID
    let itemID: SidebarOutlineItemID
}

struct SidebarOutlineExpansionCommand: Equatable {
    enum Action {
        case expandAll
        case collapseAll
    }

    let id = UUID()
    let action: Action
}

struct SidebarOutlineExpansionState: Equatable {
    let key: String
    let groupCount: Int
    let expandedGroupCount: Int

    static let empty = SidebarOutlineExpansionState(
        key: "",
        groupCount: 0,
        expandedGroupCount: 0
    )

    var areAllGroupsCollapsed: Bool {
        groupCount > 0 && expandedGroupCount == 0
    }
}

final class SidebarOutlineExpansionStore {
    var expandedGroupIDs: [String: Set<String>] = [:]
}

struct SidebarOutlineConfiguration {
    let contentRevision: AnyHashable
    let expansionKey: String
    let modelBuilder: () -> SidebarOutlineModel
    let selectedItemIDs: Set<SidebarOutlineItemID>
    let primarySelectedItemID: SidebarOutlineItemID?
    let itemStatuses: [SidebarOutlineItemID: SidebarOutlineItemStatus]
    let scrollRequest: SidebarOutlineScrollRequest?
    let expansionCommand: SidebarOutlineExpansionCommand?
    let expansionStore: SidebarOutlineExpansionStore
    let navigationSection: SidebarOutlineNavigationSection?
    let navigationCoordinator: SidebarOutlineNavigationCoordinator?
    let allowsMultipleSelection: Bool
    let allowsEmptySelection: Bool
    let onSelectionChange: (Set<SidebarOutlineItemID>, SidebarOutlineItemID?) -> Bool
    let onDefaultAction: ((SidebarOutlineItemID) -> Void)?
    let onSpaceAction: ((SidebarOutlineItemID?) -> Void)?
    let onAction: (SidebarOutlineItemID, SidebarOutlineAction) -> Void
    let onExpansionStateChange: (SidebarOutlineExpansionState) -> Void

    init(
        contentRevision: AnyHashable,
        expansionKey: String = "",
        modelBuilder: @escaping () -> SidebarOutlineModel,
        selectedItemIDs: Set<SidebarOutlineItemID>,
        primarySelectedItemID: SidebarOutlineItemID?,
        itemStatuses: [SidebarOutlineItemID: SidebarOutlineItemStatus] = [:],
        scrollRequest: SidebarOutlineScrollRequest? = nil,
        expansionCommand: SidebarOutlineExpansionCommand? = nil,
        expansionStore: SidebarOutlineExpansionStore,
        navigationSection: SidebarOutlineNavigationSection? = nil,
        navigationCoordinator: SidebarOutlineNavigationCoordinator? = nil,
        allowsMultipleSelection: Bool = false,
        allowsEmptySelection: Bool = false,
        onSelectionChange: @escaping (Set<SidebarOutlineItemID>, SidebarOutlineItemID?) -> Bool,
        onDefaultAction: ((SidebarOutlineItemID) -> Void)? = nil,
        onSpaceAction: ((SidebarOutlineItemID?) -> Void)? = nil,
        onAction: @escaping (SidebarOutlineItemID, SidebarOutlineAction) -> Void = { _, _ in },
        onExpansionStateChange: @escaping (SidebarOutlineExpansionState) -> Void = { _ in }
    ) {
        self.contentRevision = contentRevision
        self.expansionKey = expansionKey
        self.modelBuilder = modelBuilder
        self.selectedItemIDs = selectedItemIDs
        self.primarySelectedItemID = primarySelectedItemID
        self.itemStatuses = itemStatuses
        self.scrollRequest = scrollRequest
        self.expansionCommand = expansionCommand
        self.expansionStore = expansionStore
        self.navigationSection = navigationSection
        self.navigationCoordinator = navigationCoordinator
        self.allowsMultipleSelection = allowsMultipleSelection
        self.allowsEmptySelection = allowsEmptySelection
        self.onSelectionChange = onSelectionChange
        self.onDefaultAction = onDefaultAction
        self.onSpaceAction = onSpaceAction
        self.onAction = onAction
        self.onExpansionStateChange = onExpansionStateChange
    }

}

@MainActor
final class SidebarOutlineController {
    let scrollView: SidebarOutlineScrollView
    private let coordinator: Coordinator

    var outlineView: NSOutlineView { scrollView.documentView as! NSOutlineView }

    init(configuration: SidebarOutlineConfiguration) {
        let coordinator = Coordinator(expansionStore: configuration.expansionStore)
        self.coordinator = coordinator
        let outlineView = ReusableSidebarNSOutlineView()
        let column = NSTableColumn(identifier: Coordinator.columnIdentifier)
        column.resizingMask = .autoresizingMask
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outlineView.intercellSpacing = .zero
        outlineView.rowSizeStyle = .custom
        outlineView.indentationPerLevel = 8
        outlineView.allowsEmptySelection = configuration.allowsEmptySelection
        outlineView.allowsTypeSelect = true
        outlineView.focusRingType = .default
        outlineView.backgroundColor = .clear
        outlineView.style = .sourceList
        outlineView.dataSource = coordinator
        outlineView.delegate = coordinator
        outlineView.target = coordinator
        outlineView.action = #selector(Coordinator.performRowClick(_:))
        outlineView.doubleAction = #selector(Coordinator.performDefaultAction(_:))
        outlineView.observePointerInteractions()

        let scrollView = SidebarOutlineScrollView()
        scrollView.documentView = outlineView
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true

        coordinator.outlineView = outlineView
        outlineView.spaceActionHandler = { [weak coordinator = coordinator] in
            coordinator?.performSpaceAction() ?? false
        }
        outlineView.defaultActionHandler = { [weak coordinator = coordinator] in
            coordinator?.performKeyboardDefaultAction() ?? false
        }
        outlineView.accessoryFocusHandler = { [weak coordinator = coordinator] in
            coordinator?.focusSelectedAccessory() ?? false
        }
        outlineView.menuProvider = { [weak coordinator = coordinator] row in
            coordinator?.contextMenu(forRow: row)
        }
        outlineView.verticalMoveHandler = { [weak coordinator = coordinator] direction in
            coordinator?.moveVertically(direction) ?? false
        }
        outlineView.containerMoveHandler = { [weak coordinator = coordinator] in
            coordinator?.moveToParentContainer() ?? false
        }
        outlineView.childMoveHandler = { [weak coordinator = coordinator] in
            coordinator?.moveIntoContainer() ?? false
        }
        self.scrollView = scrollView
        coordinator.update(from: configuration, forceReload: true)
        scrollView.updateMeasuredHeight()
    }

    func update(_ configuration: SidebarOutlineConfiguration) {
        coordinator.update(from: configuration)
        scrollView.updateMeasuredHeight()
    }

    var hasVisibleRows: Bool { coordinator.hasVisibleRows }

    func focusBoundaryRow(for direction: SidebarOutlineNavigationDirection) -> Bool {
        coordinator.focusBoundaryRow(for: direction)
    }

    func refreshAccentColors() {
        outlineView.enumerateAvailableRowViews { rowView, _ in
            if let cell = rowView.view(atColumn: 0) as? SidebarOutlineRowCellView {
                cell.refreshAccentColors()
            }
        }
    }

    func detach() {
        coordinator.outlineView?.retirePointerObservation()
        coordinator.outlineView?.delegate = nil
        coordinator.outlineView?.dataSource = nil
        coordinator.outlineView?.spaceActionHandler = nil
        coordinator.outlineView?.defaultActionHandler = nil
        coordinator.outlineView?.accessoryFocusHandler = nil
        coordinator.outlineView?.menuProvider = nil
        coordinator.outlineView?.verticalMoveHandler = nil
        coordinator.outlineView?.containerMoveHandler = nil
        coordinator.outlineView?.childMoveHandler = nil
        coordinator.outlineView?.target = nil
        coordinator.outlineView?.action = nil
        coordinator.outlineView?.doubleAction = nil
        coordinator.detachNavigation()
        coordinator.outlineView = nil
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        static let columnIdentifier = NSUserInterfaceItemIdentifier("SidebarOutlineColumn")
        private static let rowCellIdentifier = NSUserInterfaceItemIdentifier("SidebarOutlineRowCell")
        private static let groupCellIdentifier = NSUserInterfaceItemIdentifier("SidebarOutlineGroupCell")
        private static let rowViewIdentifier = NSUserInterfaceItemIdentifier("SidebarOutlineRowView")

        fileprivate weak var outlineView: ReusableSidebarNSOutlineView?

        private var model = SidebarOutlineModel.empty
        private var loadedContentRevision: AnyHashable?
        private var expansionKey = ""
        private let expansionStore: SidebarOutlineExpansionStore
        private weak var navigationCoordinator: SidebarOutlineNavigationCoordinator?
        private var navigationSection: SidebarOutlineNavigationSection?
        private var externalSelectedItemIDs: Set<SidebarOutlineItemID> = []
        private var externalPrimarySelectedItemID: SidebarOutlineItemID?
        // A container can hold native row focus while Preview retains its last
        // accepted source. This never becomes a second source selection.
        private var focusedContainerID: SidebarOutlineItemID?
        private var itemStatuses: [SidebarOutlineItemID: SidebarOutlineItemStatus] = [:]
        private var lastScrollRequestID: UUID?
        private var lastExpansionCommandID: UUID?
        private var lastReportedExpansionState: SidebarOutlineExpansionState?
        private var selectionSyncDepth = 0
        private var expansionMutationDepth = 0
        private var isSynchronizingSelection: Bool { selectionSyncDepth > 0 }
        private var isProcessingExpansion: Bool { expansionMutationDepth > 0 }

        private func withSelectionSync<T>(_ body: () -> T) -> T {
            selectionSyncDepth += 1
            defer { selectionSyncDepth -= 1 }
            return body()
        }

        private func withExpansionMutation<T>(_ body: () -> T) -> T {
            expansionMutationDepth += 1
            defer { expansionMutationDepth -= 1 }
            return body()
        }

        private var onSelectionChange: (Set<SidebarOutlineItemID>, SidebarOutlineItemID?) -> Bool = { _, _ in true }
        private var onDefaultAction: ((SidebarOutlineItemID) -> Void)?
        private var onSpaceAction: ((SidebarOutlineItemID?) -> Void)?
        private var onAction: (SidebarOutlineItemID, SidebarOutlineAction) -> Void = { _, _ in }
        private var onExpansionStateChange: (SidebarOutlineExpansionState) -> Void = { _ in }

        init(expansionStore: SidebarOutlineExpansionStore) {
            self.expansionStore = expansionStore
        }

        func update(from view: SidebarOutlineConfiguration, forceReload: Bool = false) {
            onSelectionChange = view.onSelectionChange
            onDefaultAction = view.onDefaultAction
            onSpaceAction = view.onSpaceAction
            onAction = view.onAction
            onExpansionStateChange = view.onExpansionStateChange
            let itemStatusesChanged = itemStatuses != view.itemStatuses
            itemStatuses = view.itemStatuses
            navigationCoordinator = view.navigationCoordinator
            navigationSection = view.navigationSection
            withSelectionSync {
                outlineView?.allowsMultipleSelection = view.allowsMultipleSelection
                outlineView?.allowsEmptySelection = view.allowsEmptySelection
            }

            let needsReload = forceReload
                || loadedContentRevision != view.contentRevision
                || expansionKey != view.expansionKey

            if needsReload {
                model = view.modelBuilder()
                loadedContentRevision = view.contentRevision
                expansionKey = view.expansionKey
                withSelectionSync {
                    withExpansionMutation {
                        outlineView?.reloadData()
                        restoreExpansionState()
                    }
                }
                reportExpansionState()
            } else if itemStatusesChanged {
                updateVisibleItemStatuses()
            }

            applyExpansionCommandIfNeeded(view.expansionCommand)
            let explicitReveal = view.scrollRequest.map { $0.id != lastScrollRequestID } ?? false
            if explicitReveal { focusedContainerID = nil }
            synchronizeSelection(
                to: view.selectedItemIDs,
                primary: view.primarySelectedItemID,
                forceReveal: needsReload || explicitReveal
            )
            applyScrollRequestIfNeeded(view.scrollRequest)
        }

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            (item as? SidebarOutlineItem)?.children.count ?? model.roots.count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            if let item = item as? SidebarOutlineItem {
                return item.children[index]
            }
            return model.roots[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard let item = item as? SidebarOutlineItem else { return false }
            return !item.children.isEmpty
        }

        func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
            item is SidebarOutlineItem
        }

        func outlineView(
            _ outlineView: NSOutlineView,
            typeSelectStringFor tableColumn: NSTableColumn?,
            item: Any
        ) -> String? {
            guard let item = item as? SidebarOutlineItem else { return nil }
            return item.title
        }

        func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
            26
        }

        func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
            if let reused = outlineView.makeView(
                withIdentifier: Self.rowViewIdentifier,
                owner: self
            ) as? SidebarOutlineRowView {
                return reused
            }

            let rowView = SidebarOutlineRowView()
            rowView.identifier = Self.rowViewIdentifier
            return rowView
        }

        func outlineView(
            _ outlineView: NSOutlineView,
            viewFor tableColumn: NSTableColumn?,
            item: Any
        ) -> NSView? {
            guard let item = item as? SidebarOutlineItem else { return nil }
            if item.groupID != nil {
                let cell = groupCell(in: outlineView)
                cell.configure(title: item.title, count: item.children.count)
                return cell
            }

            let cell = rowCell(in: outlineView)
            cell.configure(
                title: item.title,
                isMissing: item.isMissing,
                status: itemStatuses[item.id],
                accessoryAction: item.accessoryAction
            ) { [weak self] action in
                self?.performRowAction(itemID: item.id, action: action, origin: .accessory)
            }
            return cell
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !isSynchronizingSelection, !isProcessingExpansion else { return }
            submitCurrentSelection()
        }

        func outlineViewItemDidExpand(_ notification: Notification) {
            updateExpansionState(for: notification, isExpanded: true)
        }

        func outlineViewItemDidCollapse(_ notification: Notification) {
            updateExpansionState(for: notification, isExpanded: false)
        }

        func outlineView(_ outlineView: NSOutlineView, shouldCollapseItem item: Any) -> Bool {
            guard let container = item as? SidebarOutlineItem else { return true }
            let selectedItems = outlineView.selectedRowIndexes.compactMap {
                outlineView.item(atRow: $0) as? SidebarOutlineItem
            }
            if selectedItems.contains(where: { isDescendant($0, of: container) }) {
                focusContainer(container)
            }
            return true
        }

        private func isDescendant(_ item: SidebarOutlineItem, of container: SidebarOutlineItem) -> Bool {
            var parent = model.parentGroupByItemID[item.id]
            while let candidate = parent {
                if candidate.id == container.id { return true }
                parent = model.parentGroupByItemID[candidate.id]
            }
            return false
        }

        private func focusContainer(_ item: SidebarOutlineItem) {
            guard let outlineView else { return }
            focusedContainerID = item.id
            withSelectionSync {
                let row = outlineView.row(forItem: item)
                if row >= 0 {
                    outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                    outlineView.scrollRowToVisible(row)
                }
            }
        }

        fileprivate func toggleGroup(_ item: SidebarOutlineItem) {
            guard let outlineView, item.groupID != nil else { return }
            withExpansionMutation {
                if outlineView.isItemExpanded(item) {
                    outlineView.collapseItem(item)
                } else {
                    outlineView.expandItem(item)
                }
            }
            reportExpansionState()
        }

        @objc fileprivate func performRowClick(_ sender: ReusableSidebarNSOutlineView) {
            handleRowClick(sender, activatesDefaultAction: false)
        }

        @objc fileprivate func performDefaultAction(_ sender: ReusableSidebarNSOutlineView) {
            handleRowClick(sender, activatesDefaultAction: true)
        }

        fileprivate func focusSelectedAccessory() -> Bool {
            guard let outlineView, let window = outlineView.window,
                  outlineView.window != nil, !outlineView.isHiddenOrHasHiddenAncestor,
                  outlineView.selectedRowIndexes.count == 1,
                  let item = outlineView.item(atRow: outlineView.selectedRow) as? SidebarOutlineItem,
                  item.accessoryAction != nil else { return false }
            outlineView.scrollRowToVisible(outlineView.selectedRow)
            guard let cell = outlineView.view(atColumn: 0, row: outlineView.selectedRow, makeIfNecessary: true)
                    as? SidebarOutlineRowCellView else { return false }
            return cell.focusAccessory(in: window, nextKeyView: outlineView.nextKeyView) { [weak outlineView, weak window] in
                guard let outlineView, let window else { return }
                _ = window.makeFirstResponder(outlineView)
            }
        }

        private func handleRowClick(_ sender: ReusableSidebarNSOutlineView, activatesDefaultAction: Bool) {
            let initialPhase = sender.pointerClickPhase
            defer {
                if let phaseEvent = sender.pointerClickPhase.event {
                    let phaseMatchesInitial = initialPhase.event?.eventNumber == phaseEvent.eventNumber
                    if !phaseMatchesInitial || activatesDefaultAction || phaseEvent.clickCount != 2 {
                        sender.clearPointerClick()
                    }
                }
            }
            guard sender === outlineView, sender.window != nil, !sender.isHiddenOrHasHiddenAncestor,
                  !isSynchronizingSelection, !isProcessingExpansion, sender.clickedRow >= 0,
                  sender.clickedRow < sender.numberOfRows,
                  let item = sender.item(atRow: sender.clickedRow) as? SidebarOutlineItem else { return }
            if clickIsInsideEmbeddedAccessory(in: sender) { return }
            if let phaseEvent = sender.pointerClickPhase.event,
               let currentEvent = NSApp.currentEvent,
               currentEvent.window === sender.window,
               currentEvent.type == .leftMouseDown,
               currentEvent.eventNumber != phaseEvent.eventNumber {
                sender.clearPointerClick()
            }
            let event = sender.pointerClickPhase.event
                ?? NSApp.currentEvent.flatMap { $0.window === sender.window ? $0 : nil }
            let ordinaryClick = event?.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty ?? false
            if item.groupID != nil {
                // The native disclosure button owns its own target/action and
                // modifier behavior. Only ordinary clicks in the rest of the
                // group row need this additional disclosure action.
                guard ordinaryClick, let event,
                      !sender.frameOfOutlineCell(atRow: sender.clickedRow).contains(
                        sender.convert(event.locationInWindow, from: nil)
                      ) else { return }
                focusContainer(item)
                toggleGroup(item)
                return
            }
            if ordinaryClick {
                switch sender.pointerClickPhase {
                case .idle:
                    break
                case .selectionEvaluated(_, let accepted):
                    guard accepted else { return }
                case .began:
                    // AppKit can skip selection notifications for an unchanged
                    // row or a double click after a veto. Ask for the clicked
                    // source once, then update native selection only on approval.
                    guard requestSelection([item.id], primary: item.id) else { return }
                    synchronizeSelection(to: externalSelectedItemIDs, primary: externalPrimarySelectedItemID, forceReveal: true)
                }
            }
            if activatesDefaultAction {
                _ = activateSourceDefaultAction(preferClickedRow: true)
            }
        }

        @discardableResult
        fileprivate func performKeyboardDefaultAction() -> Bool {
            guard let outlineView, outlineView.selectedRow >= 0,
                  let item = outlineView.item(atRow: outlineView.selectedRow) as? SidebarOutlineItem else {
                return activateSourceDefaultAction(preferClickedRow: false)
            }
            if item.groupID != nil {
                toggleGroup(item)
                return true
            }
            if onDefaultAction != nil {
                return activateSourceDefaultAction(preferClickedRow: false)
            }
            _ = submitCurrentSelection()
            return true
        }

        @discardableResult
        fileprivate func performSpaceAction() -> Bool {
            if let outlineView, outlineView.selectedRow >= 0,
               let item = outlineView.item(atRow: outlineView.selectedRow) as? SidebarOutlineItem,
               item.groupID != nil {
                toggleGroup(item)
                return true
            }
            guard !isSynchronizingSelection,
                  !isProcessingExpansion,
                  let onSpaceAction
            else {
                return false
            }

            onSpaceAction(selectedLeafItemID(preferClickedRow: false))
            return true
        }

        private func activateSourceDefaultAction(preferClickedRow: Bool) -> Bool {
            guard !isSynchronizingSelection,
                  !isProcessingExpansion,
                  let onDefaultAction
            else {
                return false
            }

            guard let itemID = selectedLeafItemID(preferClickedRow: preferClickedRow) else {
                // This outline owns the default action, but there is no row to act on.
                return true
            }
            onDefaultAction(itemID)
            return true
        }

        private func selectedLeafItemID(preferClickedRow: Bool) -> SidebarOutlineItemID? {
            guard let outlineView else { return nil }
            let row: Int
            if preferClickedRow, outlineView.clickedRow >= 0 {
                row = outlineView.clickedRow
            } else {
                row = outlineView.selectedRow
            }
            guard row >= 0,
                  let item = outlineView.item(atRow: row) as? SidebarOutlineItem,
                  item.groupID == nil
            else {
                return nil
            }
            return item.id
        }

        fileprivate func moveVertically(_ direction: SidebarOutlineNavigationDirection) -> Bool {
            if moveAcrossBoundary(direction) { return true }
            guard let outlineView, outlineView.numberOfRows > 0 else { return false }
            let targetRow: Int
            if outlineView.selectedRow >= 0 {
                let delta = direction == .down ? 1 : -1
                targetRow = min(max(outlineView.selectedRow + delta, 0), outlineView.numberOfRows - 1)
            } else {
                targetRow = direction == .down ? 0 : outlineView.numberOfRows - 1
            }
            outlineView.selectRowIndexes(IndexSet(integer: targetRow), byExtendingSelection: false)
            if outlineView.selectedRow >= 0 { outlineView.scrollRowToVisible(outlineView.selectedRow) }
            return true
        }

        private func moveAcrossBoundary(_ direction: SidebarOutlineNavigationDirection) -> Bool {
            guard isAtSelectionBoundary(for: direction),
                  let navigationCoordinator,
                  let navigationSection
            else {
                return false
            }
            return navigationCoordinator.moveFromOutline(
                from: navigationSection,
                direction: direction,
                restoreSourceFocus: { [weak self] in
                    self?.restoreKeyboardFocus()
                }
            )
        }

        fileprivate func detachNavigation() {
            navigationCoordinator = nil
            navigationSection = nil
        }

        fileprivate func moveToParentContainer() -> Bool {
            guard let outlineView, outlineView.window != nil, !outlineView.isHiddenOrHasHiddenAncestor,
                  outlineView.selectedRowIndexes.count == 1,
                  let item = outlineView.item(atRow: outlineView.selectedRow) as? SidebarOutlineItem else { return false }
            if outlineView.isItemExpanded(item) {
                outlineView.collapseItem(item)
                return true
            }
            if let parent = model.parentGroupByItemID[item.id], outlineView.row(forItem: parent) >= 0 {
                focusContainer(parent)
                return true
            }
            guard let navigationCoordinator, let navigationSection else { return false }
            return navigationCoordinator.focusHeader(in: navigationSection)
        }

        fileprivate func moveIntoContainer() -> Bool {
            guard let outlineView, outlineView.selectedRowIndexes.count == 1,
                  let container = outlineView.item(atRow: outlineView.selectedRow) as? SidebarOutlineItem,
                  container.groupID != nil, let child = container.children.first else { return false }
            guard outlineView.isItemExpanded(container) else {
                outlineView.expandItem(container)
                return true
            }
            let row = outlineView.row(forItem: child)
            guard row >= 0 else { return false }
            outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            if outlineView.selectedRow >= 0 { outlineView.scrollRowToVisible(outlineView.selectedRow) }
            return true
        }

        fileprivate func contextMenu(forRow row: Int) -> NSMenu? {
            guard let item = contextMenuItem(forRow: row) else { return nil }
            let menu = NSMenu()
            menu.autoenablesItems = false
            populateContextMenu(menu, for: item)
            return menu
        }

        private func contextMenuItem(forRow row: Int) -> SidebarOutlineItem? {
            guard let outlineView, outlineView.window != nil, !outlineView.isHiddenOrHasHiddenAncestor,
                  row >= 0,
                  let item = outlineView.item(atRow: row) as? SidebarOutlineItem,
                  !item.contextActions.isEmpty
            else { return nil }
            return item
        }

        private func populateContextMenu(_ menu: NSMenu, for item: SidebarOutlineItem) {
            for action in item.contextActions {
                if action == .moveToTrash, !menu.items.isEmpty {
                    menu.addItem(.separator())
                }
                let menuItem = NSMenuItem(
                    title: action.title,
                    action: #selector(performContextAction(_:)),
                    keyEquivalent: ""
                )
                menuItem.image = NSImage(systemSymbolName: action.systemImage, accessibilityDescription: nil)
                menuItem.target = self
                menuItem.representedObject = SidebarOutlineMenuAction(itemID: item.id, action: action)
                menu.addItem(menuItem)
            }
        }

        @objc private func performContextAction(_ sender: NSMenuItem) {
            guard let representedAction = sender.representedObject as? SidebarOutlineMenuAction else { return }
            performRowAction(itemID: representedAction.itemID, action: representedAction.action, origin: .contextMenu)
        }

        private func clickIsInsideEmbeddedAccessory(in outlineView: NSOutlineView) -> Bool {
            guard let event = NSApp.currentEvent, event.window === outlineView.window else { return false }
            let point = outlineView.convert(event.locationInWindow, from: nil)
            var hitView = outlineView.hitTest(point)
            while let view = hitView, view !== outlineView {
                if view is EmbeddedAccessoryButton { return true }
                hitView = view.superview
            }
            return false
        }

        private enum RowActionOrigin { case accessory, contextMenu }

        private func performRowAction(itemID: SidebarOutlineItemID, action: SidebarOutlineAction, origin: RowActionOrigin) {
            guard let outlineView, outlineView.window != nil, !outlineView.isHiddenOrHasHiddenAncestor,
                  let item = model.itemsByID[itemID], outlineView.row(forItem: item) >= 0 else { return }
            let allowed: Bool
            switch origin {
            case .accessory: allowed = item.accessoryAction == action
            case .contextMenu: allowed = item.contextActions.contains(action)
            }
            guard allowed else { return }
            onAction(itemID, action)
        }

        private func rowCell(in outlineView: NSOutlineView) -> SidebarOutlineRowCellView {
            if let reused = outlineView.makeView(
                withIdentifier: Self.rowCellIdentifier,
                owner: self
            ) as? SidebarOutlineRowCellView {
                return reused
            }
            let cell = SidebarOutlineRowCellView()
            cell.identifier = Self.rowCellIdentifier
            return cell
        }

        private func groupCell(in outlineView: NSOutlineView) -> SidebarOutlineGroupCellView {
            if let reused = outlineView.makeView(
                withIdentifier: Self.groupCellIdentifier,
                owner: self
            ) as? SidebarOutlineGroupCellView {
                return reused
            }
            let cell = SidebarOutlineGroupCellView()
            cell.identifier = Self.groupCellIdentifier
            return cell
        }

        @discardableResult
        private func submitCurrentSelection() -> Bool {
            guard let outlineView else { return false }
            let selectedRows = outlineView.selectedRowIndexes
            let selectedItems = selectedRows.compactMap { row in
                outlineView.item(atRow: row) as? SidebarOutlineItem
            }
            if selectedItems.count == 1, let item = selectedItems.first, item.groupID != nil {
                focusedContainerID = item.id
                return true
            }
            let proposedIDs = Set(selectedItems.filter { $0.groupID == nil }.map(\.id))
            let primaryID = primarySelectionID(in: outlineView, proposedIDs: proposedIDs)

            return requestSelection(proposedIDs, primary: primaryID)
        }

        private func requestSelection(_ proposedIDs: Set<SidebarOutlineItemID>, primary: SidebarOutlineItemID?) -> Bool {
            let pointerEvent = outlineView?.pointerClickPhase.event
            if let pointerEvent {
                outlineView?.markPointerClickHandled(pointerEvent, accepted: false)
            }
            let accepted = onSelectionChange(proposedIDs, primary)
            if let pointerEvent {
                outlineView?.markPointerClickHandled(pointerEvent, accepted: accepted)
            }
            if accepted {
                focusedContainerID = nil
                externalSelectedItemIDs = proposedIDs
                externalPrimarySelectedItemID = primary
                return true
            } else {
                synchronizeSelection(
                    to: externalSelectedItemIDs,
                    primary: externalPrimarySelectedItemID,
                    forceReveal: true
                )
                return false
            }
        }

        private func isAtSelectionBoundary(for direction: SidebarOutlineNavigationDirection) -> Bool {
            guard let outlineView else { return false }
            guard outlineView.numberOfRows > 0 else { return true }
            guard outlineView.selectedRowIndexes.count == 1 else { return false }
            switch direction {
            case .up:
                return outlineView.selectedRow == 0
            case .down:
                return outlineView.selectedRow == outlineView.numberOfRows - 1
            }
        }

        var hasVisibleRows: Bool {
            guard let outlineView, outlineView.window != nil, !outlineView.isHiddenOrHasHiddenAncestor else { return false }
            return outlineView.numberOfRows > 0
        }

        func focusBoundaryRow(for direction: SidebarOutlineNavigationDirection) -> Bool {
            guard let outlineView, outlineView.window != nil, !outlineView.isHiddenOrHasHiddenAncestor else { return false }
            guard outlineView.numberOfRows > 0 else { return false }
            let targetRow = direction == .down ? 0 : outlineView.numberOfRows - 1

            outlineView.window?.makeFirstResponder(outlineView)
            withSelectionSync {
                outlineView.selectRowIndexes(IndexSet(integer: targetRow), byExtendingSelection: false)
                outlineView.scrollRowToVisible(targetRow)
            }
            return submitCurrentSelection()
        }

        func restoreKeyboardFocus() {
            guard let outlineView else { return }
            outlineView.window?.makeFirstResponder(outlineView)
        }

        private func primarySelectionID(
            in outlineView: ReusableSidebarNSOutlineView,
            proposedIDs: Set<SidebarOutlineItemID>
        ) -> SidebarOutlineItemID? {
            if outlineView.selectedRow >= 0,
               let item = outlineView.item(atRow: outlineView.selectedRow) as? SidebarOutlineItem,
               proposedIDs.contains(item.id) {
                return item.id
            }
            if let externalPrimarySelectedItemID,
               proposedIDs.contains(externalPrimarySelectedItemID) {
                return externalPrimarySelectedItemID
            }
            return proposedIDs.first
        }

        private func synchronizeSelection(
            to selectedItemIDs: Set<SidebarOutlineItemID>,
            primary: SidebarOutlineItemID?,
            forceReveal: Bool = false
        ) {
            guard let outlineView else { return }
            let selectionChanged = externalSelectedItemIDs != selectedItemIDs
                || externalPrimarySelectedItemID != primary
            externalSelectedItemIDs = selectedItemIDs
            externalPrimarySelectedItemID = primary

            guard forceReveal || selectionChanged else { return }

            if selectionChanged { focusedContainerID = nil }
            if let focusedContainerID,
               let item = model.itemsByID[focusedContainerID], item.groupID != nil,
               outlineView.row(forItem: item) >= 0 {
                focusContainer(item)
                return
            }
            focusedContainerID = nil

            for itemID in selectedItemIDs {
                expandParentIfNeeded(for: itemID)
            }
            let selectedRows = IndexSet(selectedItemIDs.compactMap { itemID in
                guard let item = model.itemsByID[itemID] else { return nil }
                let row = outlineView.row(forItem: item)
                return row >= 0 ? row : nil
            })

            withSelectionSync {
                var primaryRow: Int?
                if let primary,
                   let item = model.itemsByID[primary] {
                    let row = outlineView.row(forItem: item)
                    if row >= 0 { primaryRow = row }
                }
                if let primaryRow, selectedRows.contains(primaryRow) {
                    // AppKit makes the last added row primary. Restore the other
                    // highlights first so reloads and vetoes retain that native lead.
                    var otherRows = selectedRows
                    otherRows.remove(primaryRow)
                    outlineView.selectRowIndexes(otherRows, byExtendingSelection: false)
                    outlineView.selectRowIndexes(IndexSet(integer: primaryRow), byExtendingSelection: true)
                } else {
                    outlineView.selectRowIndexes(selectedRows, byExtendingSelection: false)
                }
                if let primaryRow { outlineView.scrollRowToVisible(primaryRow) }
            }
        }

        private func applyScrollRequestIfNeeded(_ request: SidebarOutlineScrollRequest?) {
            guard let request, request.id != lastScrollRequestID else { return }
            guard let outlineView, let item = model.itemsByID[request.itemID] else { return }
            expandParentIfNeeded(for: request.itemID)
            let row = outlineView.row(forItem: item)
            guard row >= 0 else { return }
            outlineView.scrollRowToVisible(row)
            // A request is consumed only after its item exists. Later content
            // refreshes must preserve disclosure changes made by the operator.
            lastScrollRequestID = request.id
        }

        private func expandParentIfNeeded(for itemID: SidebarOutlineItemID) {
            guard let outlineView else { return }
            var parents: [SidebarOutlineItem] = []
            var parent = model.parentGroupByItemID[itemID]
            while let candidate = parent {
                parents.append(candidate)
                parent = model.parentGroupByItemID[candidate.id]
            }
            for ancestor in parents.reversed() {
                outlineView.expandItem(ancestor)
                if let groupID = ancestor.groupID {
                    expansionStore.expandedGroupIDs[expansionKey, default: []].insert(groupID)
                }
            }
        }

        private func applyExpansionCommandIfNeeded(_ command: SidebarOutlineExpansionCommand?) {
            guard let command, command.id != lastExpansionCommandID, let outlineView else { return }
            lastExpansionCommandID = command.id

            withExpansionMutation {
                switch command.action {
                case .expandAll:
                    expansionStore.expandedGroupIDs[expansionKey] = Set(model.groupItemsByID.keys)
                    for item in model.roots where item.groupID != nil {
                        outlineView.expandItem(item, expandChildren: true)
                    }
                case .collapseAll:
                    expansionStore.expandedGroupIDs[expansionKey] = []
                    for item in model.roots where item.groupID != nil {
                        outlineView.collapseItem(item, collapseChildren: true)
                    }
                }
            }
            reportExpansionState()
        }

        private func restoreExpansionState() {
            guard let outlineView else { return }
            let groupIDs = expansionStore.expandedGroupIDs[expansionKey, default: []]
            for groupID in groupIDs {
                if let item = model.groupItemsByID[groupID] {
                    outlineView.expandItem(item)
                }
            }
        }

        private func updateExpansionState(for notification: Notification, isExpanded: Bool) {
            guard let item = notification.userInfo?["NSObject"] as? SidebarOutlineItem,
                  let groupID = item.groupID
            else {
                return
            }
            if isExpanded {
                expansionStore.expandedGroupIDs[expansionKey, default: []].insert(groupID)
            } else {
                expansionStore.expandedGroupIDs[expansionKey, default: []].remove(groupID)
            }
            if !isProcessingExpansion {
                reportExpansionState()
            }
        }

        private func reportExpansionState() {
            (outlineView?.enclosingScrollView as? SidebarOutlineScrollView)?.updateMeasuredHeight()
            let groupIDs = Set(model.groupItemsByID.keys)
            let expandedCount = expansionStore.expandedGroupIDs[expansionKey, default: []]
                .intersection(groupIDs)
                .count
            let state = SidebarOutlineExpansionState(
                key: expansionKey,
                groupCount: groupIDs.count,
                expandedGroupCount: expandedCount
            )
            guard lastReportedExpansionState != state else { return }
            lastReportedExpansionState = state
            DispatchQueue.main.async { [weak self] in
                guard let self, self.expansionKey == state.key else { return }
                self.onExpansionStateChange(state)
            }
        }

        private func updateVisibleItemStatuses() {
            guard let outlineView else { return }
            for row in 0..<outlineView.numberOfRows {
                guard let cell = outlineView.view(
                    atColumn: 0,
                    row: row,
                    makeIfNecessary: false
                ) as? SidebarOutlineRowCellView,
                    let item = outlineView.item(atRow: row) as? SidebarOutlineItem
                else {
                    continue
                }
                cell.configureStatus(itemStatuses[item.id])
            }
        }
    }
}

/// Keep short lists at their document height, and let longer lists scroll within
/// their section's viewport limit. Source-list padding is part of the document
/// height AppKit reports through `fittingSize`. Measure from content updates and
/// one deferred pass after AppKit tiles — never from every `layout()` call.
@MainActor
final class SidebarOutlineScrollView: NSScrollView {
    var maximumHeight: CGFloat = 240 {
        didSet {
            guard abs(maximumHeight - oldValue) > 0.5 else { return }
            updateMeasuredHeight()
        }
    }
    private lazy var measuredHeight = heightAnchor.constraint(equalToConstant: 0)
    private var deferredRemeasureScheduled = false

    func updateMeasuredHeight() {
        applyMeasuredHeight()
        // Source-list insets can settle on the next turn after reload/expand.
        // One coalesced follow-up replaces the old layout()-driven remeasure.
        guard !deferredRemeasureScheduled else { return }
        deferredRemeasureScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.deferredRemeasureScheduled = false
            self.applyMeasuredHeight()
        }
    }

    private func applyMeasuredHeight() {
        let contentHeight = documentView?.fittingSize.height ?? 0
        let height = min(maximumHeight, contentHeight)
        guard abs(measuredHeight.constant - height) > 0.5 || !measuredHeight.isActive else { return }
        measuredHeight.constant = height
        measuredHeight.isActive = true
    }
}

private final class ReusableSidebarNSOutlineView: NSOutlineView, NSGestureRecognizerDelegate {
    var spaceActionHandler: (() -> Bool)?
    var defaultActionHandler: (() -> Bool)?
    var accessoryFocusHandler: (() -> Bool)?
    var menuProvider: ((Int) -> NSMenu?)?
    var verticalMoveHandler: ((SidebarOutlineNavigationDirection) -> Bool)?
    var containerMoveHandler: (() -> Bool)?
    var childMoveHandler: (() -> Bool)?
    private(set) var pointerClickPhase: PointerClickPhase = .idle
    private let pointerObserver = NSClickGestureRecognizer(target: nil, action: nil)

    func beginPointerClick(_ event: NSEvent) {
        pointerClickPhase = .began(event)
    }

    func markPointerClickHandled(_ event: NSEvent, accepted: Bool) {
        guard pointerClickPhase.event?.eventNumber == event.eventNumber else { return }
        pointerClickPhase = .selectionEvaluated(event, accepted: accepted)
    }

    func clearPointerClick() {
        pointerClickPhase = .idle
    }

    private var acceptsSidebarInput: Bool {
        dataSource != nil && window != nil && !isHiddenOrHasHiddenAncestor
    }

    func observePointerInteractions() {
        pointerObserver.delaysPrimaryMouseButtonEvents = false
        pointerObserver.delegate = self
        addGestureRecognizer(pointerObserver)
    }

    func retirePointerObservation() {
        pointerObserver.delegate = nil
        removeGestureRecognizer(pointerObserver)
        clearPointerClick()
    }

    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        guard gestureRecognizer === pointerObserver, acceptsSidebarInput, event.type == .leftMouseDown else { return false }
        guard !isInsideInteractiveButton(for: event) else { return false }
        beginPointerClick(event)
        // Observe the new primary-click stream before native table gestures,
        // then opt out without recognizing, delaying or preventing their input.
        return false
    }

    override func mouseDown(with event: NSEvent) {
        defer { clearPointerClick() }
        super.mouseDown(with: event)
    }

    private func isInsideInteractiveButton(for event: NSEvent) -> Bool {
        let location = convert(event.locationInWindow, from: nil)
        let hitRow = row(at: location)
        if hitRow >= 0, frameOfOutlineCell(atRow: hitRow).contains(location) {
            return true
        }
        let hitPoint = superview?.convert(event.locationInWindow, from: nil) ?? location
        var candidate = hitTest(hitPoint)
        while let view = candidate, view !== self {
            if view is NSButton { return true }
            candidate = view.superview
        }
        return false
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = frame.width != newSize.width
        super.setFrameSize(newSize)

        // AppKit can leave the column at its old width after a very narrow
        // initial layout. Fit it when the viewport resizes without reloading
        // rows or disturbing selection, expansion, or scroll position.
        if widthChanged, newSize.width > 0 {
            sizeLastColumnToFit()
        }
    }

    override func moveUp(_ sender: Any?) {
        guard acceptsSidebarInput else { return }
        _ = verticalMoveHandler?(.up)
    }

    override func moveDown(_ sender: Any?) {
        guard acceptsSidebarInput else { return }
        _ = verticalMoveHandler?(.down)
    }

    override func moveLeft(_ sender: Any?) {
        guard acceptsSidebarInput else { return }
        _ = containerMoveHandler?()
    }

    override func moveRight(_ sender: Any?) {
        guard acceptsSidebarInput else { return }
        _ = childMoveHandler?()
    }

    override func keyDown(with event: NSEvent) {
        guard acceptsSidebarInput else { return }
        clearPointerClick()
        let disallowedModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        if event.modifierFlags.intersection(disallowedModifiers).isEmpty {
            if event.isARepeat && [UInt16(49), 36, 76].contains(event.keyCode) {
                // Activation happens once per press; arrow navigation below
                // keeps AppKit's normal key-repeat behavior.
                return
            }
            if (123...126).contains(event.keyCode) {
                // NSOutlineView handles arrows internally instead of calling
                // responder selectors. Route plain arrows through AppKit's key
                // bindings so hierarchy and section boundaries share commands.
                interpretKeyEvents([event])
                return
            }
            if event.keyCode == 48, accessoryFocusHandler?() == true {
                return
            }
            if event.keyCode == 49, spaceActionHandler?() == true {
                return
            }
            if (event.keyCode == 36 || event.keyCode == 76),
               defaultActionHandler?() == true {
                return
            }
        }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let location = convert(event.locationInWindow, from: nil)
        return menuProvider?(row(at: location))
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard acceptsSidebarInput, selectedRow >= 0, menuProvider?(selectedRow) != nil else { return false }
        // Use AppKit's selected-row anchor and the same event menu provider as
        // the native keyboard command, independently of the last clicked row.
        showContextMenuForSelection(nil)
        return true
    }
}

private enum PointerClickPhase {
    case idle
    case began(NSEvent)
    case selectionEvaluated(NSEvent, accepted: Bool)

    var event: NSEvent? {
        switch self {
        case .idle: return nil
        case .began(let event), .selectionEvaluated(let event, _): return event
        }
    }
}

private final class SidebarOutlineMenuAction: NSObject {
    let itemID: SidebarOutlineItemID
    let action: SidebarOutlineAction

    init(itemID: SidebarOutlineItemID, action: SidebarOutlineAction) {
        self.itemID = itemID
        self.action = action
    }
}

private final class SidebarOutlineRowView: NSTableRowView {
    private var hoverTrackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet {
            guard isHovered != oldValue else { return }
            needsDisplay = true
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        isHovered = false
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()

        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }

        let trackingArea = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        )
        addTrackingArea(trackingArea)
        hoverTrackingArea = trackingArea
        updateHoverStateFromCurrentMouseLocation()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard window?.isKeyWindow == true, isHovered, !isSelected else { return }

        NSColor.labelColor.withAlphaComponent(SidebarHighlightMetrics.hoverOpacity).setFill()
        NSBezierPath(
            roundedRect: bounds.insetBy(
                dx: SidebarHighlightMetrics.horizontalInset,
                dy: SidebarHighlightMetrics.verticalInset
            ),
            xRadius: SidebarHighlightMetrics.cornerRadius,
            yRadius: SidebarHighlightMetrics.cornerRadius
        ).fill()
    }

    private func updateHoverStateFromCurrentMouseLocation() {
        guard let window, window.isKeyWindow else {
            isHovered = false
            return
        }

        let mouseLocation = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        isHovered = bounds.contains(mouseLocation)
    }
}

/// Row titles are display labels. Let the native outline own their pointer
/// gestures, including context clicks, while accessibility still reads the text.
private final class SidebarOutlineLabelField: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class SidebarOutlineRowCellView: NSTableCellView {
    private let titleField = SidebarOutlineLabelField(labelWithString: "")
    private let statusImageView = NSImageView()
    private let accessoryButton = EmbeddedAccessoryButton()
    private var accessoryAction: SidebarOutlineAction?
    private var onAccessoryAction: ((SidebarOutlineAction) -> Void)?
    private var rowTitle = ""
    private var rowStatus: SidebarOutlineItemStatus?
    private var rowIsMissing = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 13)
        titleField.lineBreakMode = .byTruncatingMiddle
        titleField.maximumNumberOfLines = 1
        textField = titleField
        addSubview(titleField)

        statusImageView.translatesAutoresizingMaskIntoConstraints = false
        statusImageView.imageScaling = .scaleProportionallyDown
        statusImageView.setAccessibilityElement(false)

        accessoryButton.translatesAutoresizingMaskIntoConstraints = false
        accessoryButton.imagePosition = .imageOnly
        accessoryButton.imageScaling = .scaleProportionallyDown
        accessoryButton.isBordered = false
        accessoryButton.setButtonType(.momentaryPushIn)
        accessoryButton.ignoresMultiClick = true
        accessoryButton.refusesFirstResponder = false
        accessoryButton.focusRingType = .default
        accessoryButton.target = self
        accessoryButton.action = #selector(performAccessoryAction)

        let trailingStack = NSStackView(views: [statusImageView, accessoryButton])
        trailingStack.translatesAutoresizingMaskIntoConstraints = false
        trailingStack.orientation = .horizontal
        trailingStack.alignment = .centerY
        trailingStack.spacing = 4
        addSubview(trailingStack)

        NSLayoutConstraint.activate([
            titleField.leadingAnchor.constraint(equalTo: leadingAnchor),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: trailingStack.leadingAnchor, constant: -6),
            trailingStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            trailingStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            statusImageView.widthAnchor.constraint(equalToConstant: 16),
            statusImageView.heightAnchor.constraint(equalToConstant: 16),
            accessoryButton.widthAnchor.constraint(equalToConstant: 20),
            accessoryButton.heightAnchor.constraint(equalToConstant: 20)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        title: String,
        isMissing: Bool,
        status: SidebarOutlineItemStatus?,
        accessoryAction: SidebarOutlineAction?,
        onAccessoryAction: @escaping (SidebarOutlineAction) -> Void
    ) {
        rowTitle = title
        rowIsMissing = isMissing
        titleField.stringValue = title
        titleField.toolTip = title
        titleField.textColor = isMissing ? .secondaryLabelColor : .labelColor
        self.accessoryAction = accessoryAction
        self.onAccessoryAction = onAccessoryAction
        accessoryButton.onBackTab = nil

        configureStatus(status)

        let showsAccessory = accessoryAction != nil
        accessoryButton.isHidden = !showsAccessory
        accessoryButton.setAccessibilityHidden(!showsAccessory)
        accessoryButton.image = accessoryAction.flatMap {
            NSImage(systemSymbolName: $0.systemImage, accessibilityDescription: $0.title)
        }
        accessoryButton.toolTip = accessoryAction?.title
        accessoryButton.contentTintColor = accessoryAction == .addToPlaylist
            ? AccentColorProvider.nsColor
            : .secondaryLabelColor
        if let accessoryAction {
            accessoryButton.setControlAccessibility(label: "\(accessoryAction.title) \(title)")
        }

        setAccessibilityLabel(title)
        var valueParts: [String] = []
        if isMissing { valueParts.append("Unavailable") }
        if let status { valueParts.append(status.accessibilityLabel) }
        setAccessibilityValue(valueParts.isEmpty ? nil : valueParts.joined(separator: ", "))
        setAccessibilityHelp(isMissing ? "File missing" : nil)

        var accessibilityActions: [NSAccessibilityCustomAction] = []
        if let accessoryAction {
            accessibilityActions.append(NSAccessibilityCustomAction(
                name: accessoryAction.title,
                target: self,
                selector: #selector(performAccessibleAccessoryAction)
            ))
        }
        setAccessibilityCustomActions(accessibilityActions.isEmpty ? nil : accessibilityActions)
    }

    func configureStatus(_ status: SidebarOutlineItemStatus?) {
        rowStatus = status
        statusImageView.isHidden = status == nil
        statusImageView.image = status.flatMap {
            NSImage(systemSymbolName: $0.systemImage, accessibilityDescription: nil)
        }
        statusImageView.contentTintColor = status == .playingAudio
            ? AccentColorProvider.nsColor
            : .secondaryLabelColor
        var valueParts: [String] = []
        if rowIsMissing { valueParts.append("Unavailable") }
        if let status { valueParts.append(status.accessibilityLabel) }
        setAccessibilityValue(valueParts.isEmpty ? nil : valueParts.joined(separator: ", "))
    }

    func refreshAccentColors() {
        accessoryButton.contentTintColor = accessoryAction == .addToPlaylist
            ? AccentColorProvider.nsColor
            : .secondaryLabelColor
        statusImageView.contentTintColor = rowStatus == .playingAudio
            ? AccentColorProvider.nsColor
            : .secondaryLabelColor
    }

    func focusAccessory(in window: NSWindow, nextKeyView: NSView?, onBackTab: @escaping () -> Void) -> Bool {
        guard accessoryAction != nil, accessoryButton.isEnabled, !accessoryButton.isHidden else { return false }
        accessoryButton.onBackTab = onBackTab
        accessoryButton.nextKeyView = nextKeyView
        return window.makeFirstResponder(accessoryButton)
    }

    @objc private func performAccessibleAccessoryAction() -> Bool {
        guard let accessoryAction else { return false }
        onAccessoryAction?(accessoryAction)
        return true
    }

    @objc private func performAccessoryAction() {
        guard let accessoryAction else { return }
        onAccessoryAction?(accessoryAction)
    }
}

private final class SidebarOutlineGroupCellView: NSTableCellView {
    private let titleField = NSTextField(labelWithString: "")
    private let countField = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.font = .systemFont(ofSize: 13, weight: .semibold)
        titleField.textColor = .labelColor
        titleField.lineBreakMode = .byTruncatingTail
        textField = titleField
        addSubview(titleField)

        countField.translatesAutoresizingMaskIntoConstraints = false
        countField.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        countField.textColor = .secondaryLabelColor
        countField.setContentHuggingPriority(.required, for: .horizontal)
        countField.setAccessibilityElement(false)
        addSubview(countField)

        NSLayoutConstraint.activate([
            titleField.leadingAnchor.constraint(equalTo: leadingAnchor),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: countField.leadingAnchor, constant: -6),
            countField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            countField.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(title: String, count: Int) {
        titleField.stringValue = title
        countField.stringValue = "\(count)"
        let itemWord = count == 1 ? "item" : "items"
        setAccessibilityLabel("\(title), \(count) \(itemWord)")
    }
}
