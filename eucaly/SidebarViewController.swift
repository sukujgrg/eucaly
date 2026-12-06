import AppKit
import Combine

@MainActor
final class SidebarViewController: NSViewController {
    private enum Lifecycle {
        case attached(configuration: SidebarConfiguration, appliedIdentity: SidebarConfigurationContentIdentity?)
        case detached
    }
    private var lifecycle: Lifecycle
    private var configuration: SidebarConfiguration? {
        if case .attached(let configuration, _) = lifecycle { return configuration }
        return nil
    }
    private var fallbackControlPlane: WorkspaceControlPlane?
    private let defaults: UserDefaults
    private let expansionStore = SidebarOutlineExpansionStore()
    private let navigation = SidebarOutlineNavigationCoordinator()
    private let libraryModels = LibraryOutlineModelStore()
    private var libraryTask: Task<Void, Never>?
    private var requestedLibraryRevision: LibraryOutlineRevision?
    private var libraryExpansionState = SidebarOutlineExpansionState.empty
    private var libraryExpansionCommand: SidebarOutlineExpansionCommand?
    private var lastScrollRequestID: UUID?
    private var subscriptions: Set<AnyCancellable> = []
    private var preferenceSubscription: AnyCancellable?
    private var chromeThemeSubscription: AnyCancellable?
    private var isApplyingSnapshot = false
    /// Explicit fill ownership for the sidebar column (material vs token surface).
    private var appliedSurfaceStyle: ChromeSurfaceStyle?
    private var isDetached: Bool {
        if case .detached = lifecycle { return true }
        return false
    }
    private var sessionRefreshScheduled = false
    private var progressRefreshScheduled = false
    private var grouping: LibraryGrouping

    let scrollView = NSScrollView()
    /// Column host: workspace switcher row above the scrolling sections.
    private let column = NSStackView()
    /// Keeps the workspace row below the Close button. The column still fills
    /// under the titlebar; only interactive chrome is inset.
    private let titlebarSpacer = NSView()
    private var titlebarSpacerHeight: NSLayoutConstraint?
    private var workspaceChrome: WorkspaceSidebarAccessoryController?
    /// Pinned Workspaces control ahead of section chrome in the Tab chain.
    weak var keyViewPredecessor: NSView?
    /// Workspace detail host that receives Tab after the last sidebar control.
    weak var keyViewSuccessor: NSView?
    private let document = SidebarDocumentStackView()
    private var sections: [SidebarSection: SidebarSectionView] = [:]
    private lazy var libraryOutline = makeOutline(section: .library)
    private lazy var playlistOutline = makeOutline(section: .playlist)
    private lazy var audioOutline = makeOutline(section: .audio)
    private lazy var windowOutline = makeOutline(section: .windows)

    private let failureNotice = NSStackView()
    private let failurePath = NSTextField(wrappingLabelWithString: "")
    private let failureMessage = NSTextField(wrappingLabelWithString: "")
    private let retainedLibraryNotice = NSTextField(wrappingLabelWithString: "Showing the last available Library and Audio lists.")
    private let libraryCaption = NSTextField(labelWithString: "")
    private let playlistCaption = NSTextField(labelWithString: "No playlist items")
    private let audioCaption = NSTextField(labelWithString: "No audio or video files in Library")

    private var libraryImport: NSButton!
    private var audioImport: NSButton!
    private var retryLibrary: NSButton!
    private var removePlaylist: NSButton!
    private var movePlaylistUp: NSButton!
    private var movePlaylistDown: NSButton!
    private var pickWindow: NSButton!
    private var clearWindow: NSButton!
    private var playAudio: NSButton!
    private var stopAudio: NSButton!
    private var clearAudio: NSButton!
    private var loopAudio: NSButton!
    private var toggleGroups: NSButton!
    let groupingPopup = NSPopUpButton()
    let windowSettingsButton = NSPopUpButton(frame: .zero, pullsDown: true)
    let volumeSlider = SidebarAudioSlider()
    let positionSlider = SidebarAudioSlider()
    private let volumeLabel = NSTextField(labelWithString: "")
    private let currentTime = NSTextField(labelWithString: "")
    private let duration = NSTextField(labelWithString: "")

    init(configuration: SidebarConfiguration, defaults: UserDefaults = .standard) {
        self.lifecycle = .attached(configuration: configuration, appliedIdentity: nil)
        // Hosted sidebars receive the shared plane; standalone fixtures get one
        // private plane for preflight instead of rebuilding it on every refresh.
        self.fallbackControlPlane = configuration.controlPlane == nil
            ? configuration.session.outputCoordinator.makeControlPlane() : nil
        self.defaults = defaults
        grouping = defaults.string(forKey: "sidebar.libraryGrouping").flatMap(LibraryGrouping.init(rawValue:)) ?? .kind
        super.init(nibName: nil, bundle: nil)
        loadViewIfNeeded()
        observeSession()
        preferenceSubscription = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.restorePreferences() }
        chromeThemeSubscription = NotificationCenter.default.publisher(for: .chromeThemeDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyChromeSurfaceStyle() }
        update(configuration)
        applyChromeSurfaceStyle()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        // Workspace row + scrolling sections share one sidebar column so the
        // switcher is not a stitched split accessory over the scroll surface.
        column.orientation = .vertical
        column.alignment = .width
        column.distribution = .fill
        column.spacing = 0
        column.translatesAutoresizingMaskIntoConstraints = false
        view = column

        titlebarSpacer.translatesAutoresizingMaskIntoConstraints = false
        titlebarSpacer.setAccessibilityElement(false)
        titlebarSpacerHeight = titlebarSpacer.heightAnchor.constraint(equalToConstant: 0)
        titlebarSpacerHeight?.isActive = true
        column.addArrangedSubview(titlebarSpacer)

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.setContentHuggingPriority(.defaultLow, for: .vertical)
        scrollView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        document.orientation = .vertical
        document.alignment = .leading
        document.spacing = 12
        document.edgeInsets = NSEdgeInsets(top: 10, left: SidebarSectionMetrics.outerInset, bottom: 10, right: SidebarSectionMetrics.outerInset)
        document.detachesHiddenViews = true
        document.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = document
        document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor).isActive = true
        column.addArrangedSubview(scrollView)

        buildFailureNotice()
        appendDocument(failureNotice)
        for section in SidebarSection.allCases {
            let sectionView = SidebarSectionView(section: section, target: self, action: #selector(toggleSection(_:)))
            sections[section] = sectionView
            appendDocument(sectionView)
            sectionView.setExpanded(expandedPreference(section))
        }
        applyChromeSurfaceStyle()
        buildLibrary()
        buildPlaylist()
        buildAudio()
        buildWindows()
        configureSectionNavigation()
        repairKeyViewLoop()
    }

    /// Installs the workspace switcher as the first row of the sidebar column.
    func attachWorkspaceChrome(_ chrome: WorkspaceSidebarAccessoryController) {
        if let workspaceChrome {
            workspaceChrome.view.removeFromSuperview()
            if workspaceChrome !== chrome { workspaceChrome.detach() }
        }
        workspaceChrome = chrome
        _ = chrome.view
        chrome.view.translatesAutoresizingMaskIntoConstraints = false
        if let scrollIndex = column.arrangedSubviews.firstIndex(of: scrollView) {
            column.insertArrangedSubview(chrome.view, at: scrollIndex)
        } else {
            column.addArrangedSubview(chrome.view)
        }
        chrome.applyChromeSurfaceStyle()
        applyChromeSurfaceStyle()
        repairKeyViewLoop()
    }

    private var outlineMaximumHeightPassScheduled = false

    override func viewDidLayout() {
        super.viewDidLayout()
        guard !isDetached else { return }
        applyTitlebarClearance()
        // Defer constraint writes off the layout pass. Measuring fittingSize or
        // mutating height anchors here re-enters Auto Layout for every section.
        guard !outlineMaximumHeightPassScheduled else { return }
        outlineMaximumHeightPassScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.outlineMaximumHeightPassScheduled = false
            self.applyOutlineMaximumHeights()
        }
    }

    private func applyOutlineMaximumHeights() {
        guard !isDetached else { return }
        applyOutlineMaximumHeight(
            libraryOutline.scrollView,
            max(160, min(320, view.bounds.height * 0.35)))
        applyOutlineMaximumHeight(
            audioOutline.scrollView,
            max(120, min(240, view.bounds.height * 0.25)))
        let standardMaximum = max(104, min(208, view.bounds.height * 0.22))
        applyOutlineMaximumHeight(playlistOutline.scrollView, standardMaximum)
        applyOutlineMaximumHeight(windowOutline.scrollView, standardMaximum)
    }

    private func applyOutlineMaximumHeight(_ scrollView: SidebarOutlineScrollView, _ maximum: CGFloat) {
        guard abs(scrollView.maximumHeight - maximum) > 0.5 else { return }
        scrollView.maximumHeight = maximum
    }

    func update(_ configuration: SidebarConfiguration) {
        guard case .attached(let previousConfiguration, let appliedIdentity) = lifecycle else { return }
        let sessionChanged = previousConfiguration.session !== configuration.session
        let nextIdentity = SidebarConfigurationContentIdentity(configuration)
        let contentUnchanged = appliedIdentity == nextIdentity
        // Install commands and values together before AppKit applies selection.
        lifecycle = .attached(configuration: configuration, appliedIdentity: appliedIdentity)
        if configuration.controlPlane != nil {
            fallbackControlPlane = nil
        } else if fallbackControlPlane == nil {
            fallbackControlPlane = configuration.session.outputCoordinator.makeControlPlane()
        }
        if sessionChanged { observeSession() }
        // Identical data: keep closures/session wiring, skip redundant AppKit apply.
        if contentUnchanged, !sessionChanged { return }
        lifecycle = .attached(configuration: configuration, appliedIdentity: nextIdentity)
        isApplyingSnapshot = true
        defer { isApplyingSnapshot = false }
        if let request = configuration.libraryScrollRequest, request.id != lastScrollRequestID {
            lastScrollRequestID = request.id
            setExpanded(true, section: .library)
        }
        libraryImport.isEnabled = configuration.libraryRootURL != nil
        audioImport.isEnabled = configuration.libraryRootURL != nil
        retryLibrary.isEnabled = !configuration.isLibraryLoading
        let playlistMoves = PlaylistMoveAvailability(
            selectedIDs: Set(configuration.selectedPlaylistEntryIDs),
            orderedIDs: configuration.playlistItems.map(\.id))
        removePlaylist.isEnabled = !playlistMoves.selectedIDs.isEmpty
        movePlaylistUp.isEnabled = playlistMoves.canMoveUp
        movePlaylistDown.isEnabled = playlistMoves.canMoveDown
        pickWindow.title = configuration.captureWindows.isEmpty ? "Pick Window…" : "Replace Window…"
        pickWindow.sidebarAccessibilityElement.setAccessibilityLabel(configuration.captureWindows.isEmpty ? "Pick Window" : "Replace Window")
        pickWindow.toolTip = configuration.captureWindows.isEmpty ? "Choose a window to preview" : "Choose a different window to preview"
        clearWindow.isEnabled = !configuration.captureWindows.isEmpty
        updateWindowSettings()
        sections[.windows]?.isHidden = !configuration.isWindowCaptureSupported
        updateFailureNotice()
        refreshAudioState()
        updateOutlines()
        prepareLibraryIfNeeded()
        repairKeyViewLoop()
    }

    /// Chains the pinned Workspaces control, visible section headers and
    /// controls, then connects to the detail host so Tab leaves and returns
    /// predictably while autorecalculation stays off.
    func repairKeyViewLoop() {
        guard !isDetached else { return }
        var keys: [NSView] = []
        if let predecessor = keyViewPredecessor, !predecessor.isHiddenOrHasHiddenAncestor {
            keys.append(predecessor)
        }
        if !failureNotice.isHidden {
            keys.append(retryLibrary)
        }
        for section in SidebarSection.allCases {
            guard let sectionView = sections[section], !sectionView.isHidden else { continue }
            keys.append(sectionView.header)
            guard sectionView.isExpanded else { continue }
            keys.append(contentsOf: keyableControls(in: section))
        }
        guard let first = keys.first else { return }
        for (current, next) in zip(keys, keys.dropFirst()) {
            current.nextKeyView = next
        }
        if let successor = keyViewSuccessor {
            keys.last?.nextKeyView = successor
            successor.nextKeyView = first
        } else {
            keys.last?.nextKeyView = first
        }
        // Keep the explicit chain; AppKit's geometry rebuild would discard it.
        view.window?.autorecalculatesKeyViewLoop = false
    }

    private func keyableControls(in section: SidebarSection) -> [NSView] {
        switch section {
        case .library:
            return [libraryImport, groupingPopup, toggleGroups, libraryOutline.outlineView]
                .filter { !$0.isHiddenOrHasHiddenAncestor }
        case .playlist:
            return [removePlaylist, movePlaylistUp, movePlaylistDown, playlistOutline.outlineView]
                .filter { !$0.isHiddenOrHasHiddenAncestor }
        case .audio:
            return [audioImport, playAudio, stopAudio, clearAudio, loopAudio,
                    audioOutline.outlineView, volumeSlider, positionSlider]
                .filter { !$0.isHiddenOrHasHiddenAncestor }
        case .windows:
            return [pickWindow, clearWindow, windowSettingsButton, windowOutline.outlineView]
                .filter { !$0.isHiddenOrHasHiddenAncestor }
        }
    }

#if DEBUG
    var pendingLibraryPreparationForTests: Task<Void, Never>? { libraryTask }
#endif

    /// Closing controls releases UI observers and delegates only. The app keeps
    /// its session, players, captures and outputs alive independently.
    func detach() {
        guard !isDetached else { return }
        // AppKit can retain a dismantled split during a fullscreen transition.
        // Retire the callbacks here rather than retaining its ContentView state
        // until the cached native controller itself is eventually released.
        lifecycle = .detached
        fallbackControlPlane = nil
        libraryTask?.cancel()
        libraryTask = nil
        subscriptions.removeAll()
        preferenceSubscription = nil
        chromeThemeSubscription = nil
        workspaceChrome?.detach()
        workspaceChrome = nil
        navigation.removeAllRegistrations()
        sections.values.forEach { $0.header.navigationHandler = nil }
        [libraryOutline, playlistOutline, audioOutline, windowOutline].forEach { $0.detach() }
    }

    /// Push the workspace row below the unified titlebar. Full-size content
    /// draws under the Close button; this spacer is that overlap only.
    private func applyTitlebarClearance() {
        guard let window = view.window, let titlebarSpacerHeight else { return }
        let topInWindow = view.convert(CGPoint(x: 0, y: view.bounds.maxY), to: nil).y
        let clearance = max(0, topInWindow - window.contentLayoutRect.maxY)
        guard abs(titlebarSpacerHeight.constant - clearance) > 0.5 else { return }
        titlebarSpacerHeight.constant = clearance
    }

    func applyChromeSurfaceStyle() {
        let style = ChromeThemeProvider.shared.surfaceStyle
        appliedSurfaceStyle = style
        workspaceChrome?.applyChromeSurfaceStyle()
        switch style {
        case .systemMaterial:
            scrollView.drawsBackground = false
            scrollView.backgroundColor = .clear
            document.wantsLayer = false
            document.layer?.backgroundColor = nil
            column.wantsLayer = false
            column.layer?.backgroundColor = nil
            enclosingSidebarEffectView()?.state = .followsWindowActiveState
        case .tokenSurface:
            let surface = ChromeThemeProvider.shared.color(.surface)
            scrollView.drawsBackground = true
            scrollView.backgroundColor = surface
            document.wantsLayer = true
            document.layer?.backgroundColor = surface.cgColor
            column.wantsLayer = true
            column.layer?.backgroundColor = surface.cgColor
            // Inactive effect view drops vibrancy so the opaque surface owns the column.
            if let effect = enclosingSidebarEffectView() {
                effect.state = .inactive
                effect.wantsLayer = true
                effect.layer?.backgroundColor = surface.cgColor
            }
        }
    }

    private func enclosingSidebarEffectView() -> NSVisualEffectView? {
        var node: NSView? = view
        while let current = node {
            if let effect = current as? NSVisualEffectView { return effect }
            node = current.superview
        }
        return nil
    }

    private func observeSession() {
        guard let configuration else { return }
        subscriptions.removeAll()
        // objectWillChange precedes assignment. Read the new state on the next
        // main-queue boundary, keeping progress refreshes out of list updates.
        configuration.session.objectWillChange.sink { [weak self] _ in
            self?.scheduleRefresh(progressOnly: false)
        }.store(in: &subscriptions)
        configuration.session.playbackProgress.objectWillChange.sink { [weak self] _ in
            self?.scheduleRefresh(progressOnly: true)
        }.store(in: &subscriptions)
        configuration.session.outputCoordinator.profiles.$mode.dropFirst().sink { [weak self] _ in
            self?.scheduleRefresh(progressOnly: false)
        }.store(in: &subscriptions)
    }

    private func scheduleRefresh(progressOnly: Bool) {
        guard !isDetached else { return }
        if progressOnly {
            guard !progressRefreshScheduled else { return }
            progressRefreshScheduled = true
        } else {
            guard !sessionRefreshScheduled else { return }
            sessionRefreshScheduled = true
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, !isDetached else { return }
            if progressOnly {
                progressRefreshScheduled = false
                refreshProgressControls()
            } else {
                sessionRefreshScheduled = false
                refreshAudioState()
                updateAudioOutline()
            }
        }
    }

    private func appendDocument(_ child: NSView) {
        document.addArrangedSubview(child)
        child.widthAnchor.constraint(equalTo: document.widthAnchor, constant: -2 * SidebarSectionMetrics.outerInset).isActive = true
    }

    private func actionRow(_ children: [NSView]) -> NSStackView {
        let row = NSStackView(views: children)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 0, left: SidebarSectionMetrics.contentInset, bottom: 0, right: SidebarSectionMetrics.contentInset)
        return row
    }

    private func flexibleSpace() -> NSView {
        let space = NSView()
        space.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return space
    }

    private func button(_ title: String, symbol: String? = nil, identifier: String, help: String, iconOnly: Bool = false) -> NSButton {
        let button = NSButton(title: title, target: self, action: #selector(performAction(_:)))
        button.identifier = NSUserInterfaceItemIdentifier(identifier)
        button.sidebarAccessibilityElement.setAccessibilityIdentifier(identifier)
        button.sidebarAccessibilityElement.setAccessibilityLabel(help)
        button.toolTip = help
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        if let symbol {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = iconOnly ? .imageOnly : .imageLeading
        }
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    private func caption(_ field: NSTextField) -> NSView {
        field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        field.textColor = .secondaryLabelColor
        field.lineBreakMode = .byTruncatingTail
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return actionRow([field, flexibleSpace()])
    }

    private func buildLibrary() {
        libraryImport = button("Import…", symbol: "square.and.arrow.down", identifier: "sidebar.library.import", help: "Import files into Library", iconOnly: true)
        groupingPopup.addItems(withTitles: LibraryGrouping.allCases.map(\.title))
        for (index, grouping) in LibraryGrouping.allCases.enumerated() {
            groupingPopup.item(at: index)?.representedObject = grouping.rawValue
        }
        groupingPopup.controlSize = .small
        groupingPopup.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        groupingPopup.target = self
        groupingPopup.action = #selector(changeGrouping(_:))
        groupingPopup.sidebarAccessibilityElement.setAccessibilityLabel("Library grouping")
        groupingPopup.sidebarAccessibilityElement.setAccessibilityIdentifier("sidebar.library.grouping")
        groupingPopup.selectItem(at: LibraryGrouping.allCases.firstIndex(of: grouping) ?? 0)
        toggleGroups = button("Collapse Groups", symbol: "rectangle.compress.vertical", identifier: "sidebar.library.toggleGroups", help: "Collapse all kinds", iconOnly: true)
        sections[.library]?.append(actionRow([libraryImport, groupingPopup, toggleGroups, flexibleSpace()]))
        sections[.library]?.append(libraryOutline.scrollView)
        sections[.library]?.append(caption(libraryCaption))
    }

    private func buildPlaylist() {
        removePlaylist = button("Remove Selected", symbol: "minus.circle", identifier: "sidebar.playlist.remove", help: "Remove Selected from Playlist", iconOnly: true)
        movePlaylistUp = button("Move Up", symbol: "arrow.up", identifier: "sidebar.playlist.up", help: "Move Selected Up", iconOnly: true)
        movePlaylistDown = button("Move Down", symbol: "arrow.down", identifier: "sidebar.playlist.down", help: "Move Selected Down", iconOnly: true)
        sections[.playlist]?.append(actionRow([removePlaylist, movePlaylistUp, movePlaylistDown, flexibleSpace()]))
        sections[.playlist]?.append(playlistOutline.scrollView)
        sections[.playlist]?.append(caption(playlistCaption))
    }

    private func buildAudio() {
        audioImport = button("Import…", symbol: "square.and.arrow.down", identifier: "sidebar.audio.import", help: "Import audio or video files for background audio", iconOnly: true)
        playAudio = button("Play", symbol: "play.fill", identifier: "sidebar.audio.play", help: "Play Background Audio", iconOnly: true)
        stopAudio = button("Stop", symbol: "stop.fill", identifier: "sidebar.audio.stop", help: "Stop Background Audio", iconOnly: true)
        clearAudio = button("Clear", symbol: "xmark.circle", identifier: "sidebar.audio.clear", help: "Clear Background Audio", iconOnly: true)
        loopAudio = button("Loop", symbol: "repeat", identifier: "sidebar.audio.loop", help: "Loop Background Audio", iconOnly: true)
        loopAudio.setButtonType(.pushOnPushOff)
        sections[.audio]?.append(actionRow([audioImport, playAudio, stopAudio, clearAudio, loopAudio, flexibleSpace()]))
        sections[.audio]?.append(audioOutline.scrollView)
        sections[.audio]?.append(caption(audioCaption))
        configureSlider(volumeSlider, label: "Background audio volume", identifier: "sidebar.audio.volume", action: #selector(changeVolume(_:)))
        volumeSlider.minValue = 0
        volumeSlider.maxValue = 1
        volumeSlider.isContinuous = true
        configureSlider(positionSlider, label: "Background audio position", identifier: "sidebar.audio.position", action: #selector(changePosition(_:)))
        // Track locally while dragging and commit the seek on release. Keyboard
        // and accessibility adjustments still send one native control action.
        positionSlider.isContinuous = false
        for label in [volumeLabel, currentTime, duration] {
            label.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            label.textColor = .secondaryLabelColor
            label.sidebarAccessibilityElement.setAccessibilityElement(false)
            label.widthAnchor.constraint(equalToConstant: 36).isActive = true
        }
        volumeLabel.alignment = .right
        currentTime.alignment = .right
        let volumeTrailingSpace = NSView()
        volumeTrailingSpace.widthAnchor.constraint(equalToConstant: 36).isActive = true
        sections[.audio]?.append(actionRow([volumeLabel, volumeSlider, volumeTrailingSpace]))
        sections[.audio]?.append(actionRow([currentTime, positionSlider, duration]))
    }

    private func configureSlider(_ slider: NSSlider, label: String, identifier: String, action: Selector) {
        slider.controlSize = .small
        slider.target = self
        slider.action = action
        slider.sidebarAccessibilityElement.setAccessibilityLabel(label)
        slider.sidebarAccessibilityElement.setAccessibilityIdentifier(identifier)
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        slider.widthAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
    }

    private func buildWindows() {
        pickWindow = button("Pick Window…", identifier: "sidebar.window.pick", help: "Choose a window to preview")
        clearWindow = button("Clear", symbol: "xmark.circle", identifier: "sidebar.window.clear", help: "Clear Selected Window", iconOnly: true)
        windowSettingsButton.controlSize = .small
        windowSettingsButton.bezelStyle = .rounded
        windowSettingsButton.imagePosition = .imageOnly
        (windowSettingsButton.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        windowSettingsButton.setContentHuggingPriority(.required, for: .horizontal)
        windowSettingsButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        windowSettingsButton.sidebarAccessibilityElement.setAccessibilityLabel("Window Capture Settings")
        windowSettingsButton.sidebarAccessibilityElement.setAccessibilityIdentifier("sidebar.window.settings")
        let menu = NSMenu()
        menu.autoenablesItems = false
        let icon = NSMenuItem(title: "Window Capture Settings", action: nil, keyEquivalent: "")
        icon.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: nil)
        menu.addItem(icon)
        menu.addItem(.sectionHeader(title: "Frame Rate"))
        for rate in [24, 30, 60] {
            let item = NSMenuItem(title: "\(rate) fps", action: #selector(changeFrameRate(_:)), keyEquivalent: "")
            item.target = self
            item.tag = rate
            menu.addItem(item)
        }
        windowSettingsButton.menu = menu
        sections[.windows]?.append(actionRow([pickWindow, clearWindow, windowSettingsButton, flexibleSpace()]))
        sections[.windows]?.append(windowOutline.scrollView)
    }

    private func updateWindowSettings() {
        guard let configuration else { return }
        let rate = configuration.windowCaptureFrameRate
        for item in windowSettingsButton.itemArray where [24, 30, 60].contains(item.tag) {
            item.state = item.tag == rate ? .on : .off
        }
        windowSettingsButton.toolTip = "Window capture settings — \(rate) fps"
        windowSettingsButton.sidebarAccessibilityElement.setAccessibilityValueDescription("\(rate) frames per second")
    }

    private func buildFailureNotice() {
        failureNotice.orientation = .vertical
        failureNotice.alignment = .leading
        failureNotice.spacing = 6
        failureNotice.setAccessibilityElement(true)
        failureNotice.setAccessibilityRole(.group)
        failureNotice.setAccessibilityLabel("Library refresh error")
        let title = NSTextField(wrappingLabelWithString: "Library couldn’t be refreshed")
        title.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        failurePath.maximumNumberOfLines = 2
        failurePath.lineBreakMode = .byTruncatingMiddle
        for field in [failurePath, failureMessage, retainedLibraryNotice] {
            field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            field.textColor = .secondaryLabelColor
        }
        retryLibrary = button("Retry", identifier: "sidebar.library.retry", help: "Refresh Library and Audio")
        for child in [title, failurePath, failureMessage, retainedLibraryNotice] {
            failureNotice.addArrangedSubview(child)
            child.widthAnchor.constraint(equalTo: failureNotice.widthAnchor).isActive = true
        }
        failureNotice.addArrangedSubview(retryLibrary)
    }

    private func updateFailureNotice() {
        guard let configuration else { return }
        let wasHidden = failureNotice.isHidden
        failureNotice.isHidden = configuration.libraryLoadFailure == nil
        if let failure = configuration.libraryLoadFailure {
            failurePath.stringValue = failure.url.path
            failurePath.toolTip = failure.url.path
            failureMessage.stringValue = failure.message
            retainedLibraryNotice.isHidden = configuration.libraryFiles.isEmpty && configuration.audioFiles.isEmpty
            failureNotice.setAccessibilityValue([failure.url.path, failure.message]
                .filter { !$0.isEmpty }.joined(separator: ". "))
        } else {
            failureNotice.setAccessibilityValue(nil)
        }
        if wasHidden != failureNotice.isHidden {
            repairKeyViewLoop()
        }
    }

    private func expandedPreference(_ section: SidebarSection) -> Bool {
        defaults.object(forKey: section.preferenceKey) as? Bool ?? section.defaultExpanded
    }

    private func setExpanded(_ expanded: Bool, section: SidebarSection) {
        guard !isDetached else { return }
        applySectionExpansion(expanded, section: section)
        defaults.set(expanded, forKey: section.preferenceKey)
    }

    private func applySectionExpansion(_ expanded: Bool, section: SidebarSection) {
        guard !isDetached else { return }
        sections[section]?.setExpanded(expanded)
        if expanded {
            switch section {
            case .library:
                groupingPopup.selectItem(at: LibraryGrouping.allCases.firstIndex(of: grouping) ?? 0)
            case .audio:
                refreshAudioState()
            case .windows:
                updateWindowSettings()
            case .playlist:
                break
            }
        }
        repairKeyViewLoop()
    }

    private func restorePreferences() {
        guard !isDetached else { return }
        var changed = false
        for section in SidebarSection.allCases where sections[section]?.isExpanded != expandedPreference(section) {
            applySectionExpansion(expandedPreference(section), section: section)
            changed = true
        }
        let savedGrouping = defaults.string(forKey: "sidebar.libraryGrouping").flatMap(LibraryGrouping.init(rawValue:)) ?? .kind
        if savedGrouping != grouping {
            grouping = savedGrouping
            groupingPopup.selectItem(at: LibraryGrouping.allCases.firstIndex(of: grouping) ?? 0)
            prepareLibraryIfNeeded()
            changed = true
        }
        if changed { updateOutlines() }
    }

    @objc private func toggleSection(_ sender: SidebarSectionHeaderButton) {
        guard acceptsAction(from: sender), let section = sections[sender.section] else { return }
        setExpanded(!section.isExpanded, section: sender.section)
        updateOutlines()
    }

    private func acceptsAction(from control: NSView) -> Bool {
        !isDetached && !isApplyingSnapshot && control.window != nil
            && control.isDescendant(of: view) && !control.isHiddenOrHasHiddenAncestor
    }

    @objc private func changeGrouping(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let grouping = LibraryGrouping(rawValue: raw),
              acceptsAction(from: sender), sender.isEnabled else { return }
        self.grouping = grouping
        defaults.set(raw, forKey: "sidebar.libraryGrouping")
        updateLibraryOutline()
        prepareLibraryIfNeeded()
    }

    /// Applies a local optimistic edit to the attached configuration and
    /// invalidates `appliedIdentity` so a subsequent `update(_:)` with the
    /// unchanged/reverted upstream configuration still reconciles AppKit controls.
    private func mutateLocalConfiguration(_ change: (inout SidebarConfiguration) -> Void) {
        guard case .attached(var configuration, _) = lifecycle else { return }
        change(&configuration)
        lifecycle = .attached(configuration: configuration, appliedIdentity: nil)
    }

    @objc private func changeFrameRate(_ sender: NSMenuItem) {
        let rate = sender.tag
        guard let configuration, acceptsAction(from: windowSettingsButton), windowSettingsButton.isEnabled,
              sender.menu === windowSettingsButton.menu, [24, 30, 60].contains(rate) else { return }
        mutateLocalConfiguration { $0.windowCaptureFrameRate = rate }
        updateWindowSettings()
        configuration.setWindowCaptureFrameRate(rate)
    }

    @objc private func changeVolume(_ sender: NSSlider) {
        guard let configuration, acceptsAction(from: sender), sender.isEnabled else { return }
        let value = min(1, max(0, sender.doubleValue))
        mutateLocalConfiguration { $0.backgroundAudioVolumeDraft = value }
        configuration.setBackgroundAudioVolumeDraft(value)
        guard let current = self.configuration else { return }
        current.onApplyBackgroundAudioVolume(value)
        updateVolumeValue()
    }

    @objc private func changePosition(_ sender: NSSlider) {
        guard let configuration, acceptsAction(from: sender), sender.isEnabled else { return }
        configuration.onSeekBackgroundAudio(sender.doubleValue)
        currentTime.stringValue = audioTimeLabel(sender.doubleValue)
        positionSlider.sidebarAccessibilityElement.setAccessibilityValueDescription("\(currentTime.stringValue) of \(duration.stringValue)")
    }

    @objc private func performAction(_ sender: NSButton) {
        guard let configuration, acceptsAction(from: sender), sender.isEnabled else { return }
        switch sender.identifier?.rawValue {
        case "sidebar.library.import": configuration.onImportToLibrary()
        case "sidebar.library.retry": configuration.onRetryLibraryLoad()
        case "sidebar.audio.import": configuration.onImportToAudio()
        case "sidebar.playlist.remove": configuration.onRemoveSelectedFromPlaylist()
        case "sidebar.playlist.up": configuration.onMovePlaylistUp()
        case "sidebar.playlist.down": configuration.onMovePlaylistDown()
        case "sidebar.window.pick": configuration.onPickWindow()
        case "sidebar.window.clear": configuration.onClearSelectedWindow()
        case "sidebar.audio.play": performAudio(AudioSidebarInteraction.toggleAction(selectedURL: configuration.selectedAudioURL, activeURL: activeAudioURL))
        case "sidebar.audio.stop": configuration.onStopBackgroundAudio()
        case "sidebar.audio.clear":
            if configuration.onClearBackgroundAudio() {
                mutateLocalConfiguration { $0.selectedAudioURL = nil }
                self.configuration?.setSelectedAudioURL(nil)
            }
        case "sidebar.audio.loop":
            let requestedLoop = sender.state == .on
            if configuration.setBackgroundAudioLoop(requestedLoop) {
                mutateLocalConfiguration { $0.backgroundAudioLoop = requestedLoop }
            }
            guard let current = self.configuration else { return }
            sender.state = current.backgroundAudioLoop ? .on : .off
        case "sidebar.library.toggleGroups":
            libraryExpansionCommand = SidebarOutlineExpansionCommand(action: libraryExpansionState.areAllGroupsCollapsed ? .expandAll : .collapseAll)
            updateLibraryOutline()
        default: break
        }
    }

    private var activeAudioURL: URL? { configuration?.session.backgroundAudioURL?.standardizedFileURL }

    private func performAudio(_ intent: AudioSidebarPlaybackIntent) {
        guard let configuration else { return }
        let workspaceID = configuration.session.outputSourceID
        let plane = configuration.controlPlane ?? fallbackControlPlane
        switch intent {
        case .none:
            break
        case .selectAndPlay(let url):
            guard plane.map({ admitsFileAdmissionFailure($0.preflightSelectBackgroundAudio(workspaceID: workspaceID, url: url)) }) == true else { return }
            configuration.onSelectBackgroundAudio(url)
        case .togglePlayback:
            guard plane.map({ $0.preflight(.toggleBackgroundAudio(workspaceID: workspaceID)) == nil }) == true else { return }
            configuration.onPlayPauseBackgroundAudio()
        }
    }

    /// A file-admission failure stays actionable so the click can show the warning.
    /// Recovery and every other rejection stay disabled.
    private func admitsFileAdmissionFailure(_ rejection: WorkspaceCommandRejection?) -> Bool {
        switch rejection {
        case nil, .operationFailed: true
        default: false
        }
    }

    private func refreshAudioState() {
        guard let configuration else { return }
        let session = configuration.session
        let workspaceID = session.outputSourceID
        let plane = configuration.controlPlane ?? fallbackControlPlane
        let playing = session.isBackgroundAudioPlaying && (configuration.selectedAudioURL?.standardizedFileURL ?? activeAudioURL) == activeAudioURL
        playAudio.image = NSImage(systemSymbolName: playing ? "pause.fill" : "play.fill", accessibilityDescription: nil)
        playAudio.sidebarAccessibilityElement.setAccessibilityLabel(playing ? "Pause Background Audio" : "Play Background Audio")
        playAudio.toolTip = playing ? "Pause Background Audio" : "Play Background Audio"
        switch AudioSidebarInteraction.toggleAction(selectedURL: configuration.selectedAudioURL, activeURL: activeAudioURL) {
        case .none:
            playAudio.isEnabled = false
        case .togglePlayback:
            playAudio.isEnabled = plane.map { $0.preflight(.toggleBackgroundAudio(workspaceID: workspaceID)) == nil } ?? false
        case .selectAndPlay(let url):
            playAudio.isEnabled = plane.map {
                admitsFileAdmissionFailure($0.preflightSelectBackgroundAudio(workspaceID: workspaceID, url: url))
            } ?? false
        }
        stopAudio.isEnabled = plane.map { $0.preflight(.stopBackgroundAudio(workspaceID: workspaceID)) == nil } ?? false
        clearAudio.isEnabled = activeAudioURL != nil
            && (plane.map { $0.preflight(.clearBackgroundAudio(workspaceID: workspaceID)) == nil } ?? false)
        loopAudio.isEnabled = plane.map {
            $0.preflight(.setBackgroundAudioLooping(workspaceID: workspaceID, looping: !configuration.backgroundAudioLoop)) == nil
        } ?? false
        loopAudio.state = configuration.backgroundAudioLoop ? .on : .off
        loopAudio.sidebarAccessibilityElement.setAccessibilityValueDescription(
            configuration.backgroundAudioLoop ? "Loop on" : "Loop off")
        volumeSlider.isEnabled = activeAudioURL != nil
            && (plane.map {
                $0.preflight(.setBackgroundAudioVolume(workspaceID: workspaceID, volume: configuration.backgroundAudioVolumeDraft)) == nil
            } ?? false)
        if !volumeSlider.isTracking { volumeSlider.doubleValue = configuration.backgroundAudioVolumeDraft }
        updateVolumeValue()
        refreshProgressControls()
    }

    private func updateVolumeValue() {
        let value = "\(Int((volumeSlider.doubleValue * 100).rounded()))%"
        volumeLabel.stringValue = value
        volumeSlider.sidebarAccessibilityElement.setAccessibilityValueDescription(value)
        volumeSlider.toolTip = "Background music volume for network outputs and local playback. For local listening of network program audio, use the Output menu → Listen on This Mac."
    }

    private func refreshProgressControls() {
        guard let configuration else { return }
        let progress = configuration.session.playbackProgress
        positionSlider.isEnabled = activeAudioURL != nil && progress.backgroundAudioDuration > 0
        guard !positionSlider.isTracking else { return }
        positionSlider.maxValue = max(1, progress.backgroundAudioDuration)
        positionSlider.doubleValue = progress.backgroundAudioCurrentTime
        currentTime.stringValue = audioTimeLabel(progress.backgroundAudioCurrentTime)
        duration.stringValue = audioTimeLabel(progress.backgroundAudioDuration)
        positionSlider.sidebarAccessibilityElement.setAccessibilityValueDescription("\(currentTime.stringValue) of \(duration.stringValue)")
    }

    private func audioTimeLabel(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let value = Int(seconds.rounded(.down))
        return "\(value / 60):\(String(format: "%02d", value % 60))"
    }

    private func makeOutline(section: SidebarSection) -> SidebarOutlineController {
        let controller = SidebarOutlineController(configuration: SidebarOutlineConfiguration(
            contentRevision: 0, modelBuilder: { .empty }, selectedItemIDs: [], primarySelectedItemID: nil,
            expansionStore: expansionStore, allowsEmptySelection: true, onSelectionChange: { _, _ in true }
        ))
        controller.outlineView.setAccessibilityLabel("\(section.title) items")
        controller.outlineView.setAccessibilityIdentifier("sidebar.\(section.rawValue).outline")
        return controller
    }

    private var libraryRevision: LibraryOutlineRevision? {
        guard let configuration else { return nil }
        return LibraryOutlineRevision(libraryRevision: configuration.libraryRevision, grouping: grouping, libraryRootURL: configuration.libraryRootURL?.standardizedFileURL)
    }

    private var libraryExpansionKey: String { "library:\(grouping.rawValue)" }

    private func prepareLibraryIfNeeded() {
        guard let configuration, let revision = libraryRevision else { return }
        guard requestedLibraryRevision != revision else { return }
        requestedLibraryRevision = revision
        libraryTask?.cancel()
        guard !configuration.libraryFiles.isEmpty else { return }
        libraryTask = Task { [weak self] in
            guard let self, libraryRevision == revision else { return }
            await libraryModels.prepare(revision: revision) { [weak self] in
                guard let configuration = self?.configuration else { return [] }
                return configuration.libraryFiles.map {
                    LibraryOutlineSourceItem(url: $0.standardizedFileURL, title: configuration.displayName($0))
                }
            }
            guard !Task.isCancelled, !isDetached, libraryRevision == revision else { return }
            updateLibraryOutline()
        }
    }

    private func updateOutlines() {
        updateLibraryOutline()
        updatePlaylistOutline()
        updateAudioOutline()
        updateWindowOutline()
    }

    private func navigationSection(_ section: SidebarSection) -> SidebarOutlineNavigationSection? {
        guard !isDetached, sections[section]?.isExpanded == true, sections[section]?.isHidden == false else { return nil }
        return navigationIdentity(section)
    }

    private func navigationIdentity(_ section: SidebarSection) -> SidebarOutlineNavigationSection {
        switch section {
        case .library: return .library
        case .playlist: return .playlist
        case .windows: return .window
        case .audio: return .audio
        }
    }

    private func outline(for section: SidebarSection) -> SidebarOutlineController {
        switch section {
        case .library: libraryOutline
        case .playlist: playlistOutline
        case .audio: audioOutline
        case .windows: windowOutline
        }
    }

    private func setOutlineHidden(_ hidden: Bool, section: SidebarSection) {
        guard !isDetached else { return }
        let outline = outline(for: section)
        if hidden, !outline.scrollView.isHidden,
           let responder = view.window?.firstResponder as? NSView,
           responder === outline.outlineView || responder.isDescendant(of: outline.outlineView) {
            _ = focusHeader(section)
        }
        outline.scrollView.isHidden = hidden
        repairKeyViewLoop()
    }

    private func configureSectionNavigation() {
        for section in SidebarSection.allCases {
            navigation.register(
                for: navigationIdentity(section),
                isAvailable: { [weak self] in
                    guard let self, !isDetached, let view = sections[section],
                          view.window != nil else { return false }
                    return !view.isHiddenOrHasHiddenAncestor
                },
                hasVisibleRows: { [weak self] in
                    guard let self, !isDetached, sections[section]?.isExpanded == true else { return false }
                    return outline(for: section).hasVisibleRows
                },
                focusHeader: { [weak self] in self?.focusHeader(section) ?? false },
                focusBoundaryRow: { [weak self] direction in
                    guard let self, !isDetached else { return false }
                    return outline(for: section).focusBoundaryRow(for: direction)
                }
            )
            sections[section]?.header.navigationHandler = { [weak self] command in
                self?.navigateSection(section, command: command)
            }
        }
    }

    private func focusHeader(_ section: SidebarSection) -> Bool {
        guard !isDetached, let header = sections[section]?.header,
              let window = header.window, !header.isHiddenOrHasHiddenAncestor else { return false }
        header.scrollToVisible(header.bounds)
        return window.makeFirstResponder(header)
    }

    private func navigateSection(_ section: SidebarSection, command: SidebarSectionNavigationCommand) {
        guard !isDetached, let sectionView = sections[section], !sectionView.isHiddenOrHasHiddenAncestor else { return }
        switch command {
        case .up, .down:
            _ = navigation.moveFromHeader(
                from: navigationIdentity(section), direction: command == .up ? .up : .down,
                restoreSourceFocus: { [weak self] in _ = self?.focusHeader(section) }
            )
        case .right:
            if !sectionView.isExpanded {
                setExpanded(true, section: section)
                updateOutlines()
            } else if outline(for: section).hasVisibleRows,
                      !outline(for: section).focusBoundaryRow(for: .down) {
                _ = focusHeader(section)
            }
        case .left:
            if sectionView.isExpanded {
                setExpanded(false, section: section)
                updateOutlines()
            }
        }
    }

    private func updateLibraryOutline() {
        guard let configuration, let revision = libraryRevision else { return }
        let presentation = libraryModels.presentation
        let isPrepared = presentation?.revision == revision
        let sameSource = presentation.map {
            $0.revision.grouping == grouping && $0.revision.libraryRootURL == revision.libraryRootURL
        } ?? false
        let hideOutline = configuration.libraryFiles.isEmpty || (!isPrepared && !sameSource)
        setOutlineHidden(hideOutline, section: .library)
        libraryCaption.superview?.isHidden = !libraryOutline.scrollView.isHidden || (configuration.libraryFiles.isEmpty && configuration.libraryLoadFailure != nil)
        libraryCaption.stringValue = configuration.libraryFiles.isEmpty
            ? (configuration.isLibraryLoading ? "Loading library…" : "No supported files in Library")
            : "Preparing \(grouping.title) view…"
        // Same-source preparation keeps the last complete list visible so its
        // native keyboard ownership survives. A new root/grouping waits at its
        // header; an actual empty inventory clears the native model below.
        guard configuration.libraryFiles.isEmpty || isPrepared else {
            updateGroupButton()
            return
        }
        let model = configuration.libraryFiles.isEmpty ? .empty : presentation!.model
        let selected: SidebarOutlineItemID? = if case .library(let url) = configuration.sidebarSelection { .library(url.standardizedFileURL) } else { nil }
        let selectedIDs = Set(configuration.selectedLibraryURLs.map { SidebarOutlineItemID.library($0.standardizedFileURL) })
        libraryOutline.update(SidebarOutlineConfiguration(
            contentRevision: AnyHashable(revision),
            expansionKey: libraryExpansionKey, modelBuilder: { model },
            selectedItemIDs: selectedIDs.isEmpty ? (selected.map { [$0] } ?? []) : selectedIDs,
            primarySelectedItemID: selected,
            scrollRequest: configuration.libraryScrollRequest.map { .init(id: $0.id, itemID: .library($0.url.standardizedFileURL)) },
            expansionCommand: libraryExpansionCommand, expansionStore: expansionStore,
            navigationSection: libraryOutline.scrollView.isHidden ? nil : navigationSection(.library), navigationCoordinator: navigation,
            allowsMultipleSelection: true, allowsEmptySelection: true,
            onSelectionChange: { [weak self] ids, primary in
                guard let self, let configuration = self.configuration, !isApplyingSnapshot else { return false }
                guard let primary else {
                    return configuration.onSelectionRequest(.cleared)
                }
                guard case .library(let primaryURL) = primary,
                      configuration.libraryFiles.contains(where: { $0.standardizedFileURL == primaryURL }) else { return false }
                let selectedSet = Set(ids.compactMap { id -> URL? in
                    guard case .library(let url) = id else { return nil }
                    return url.standardizedFileURL
                })
                // Visible outline order (Kind/Folder/None), not inventory scan order.
                let visualOrder = model.leafLibraryURLs
                let urls = SidebarSelectionOrdering.updatingOrder(
                    previous: configuration.selectedLibraryURLs.map(\.standardizedFileURL),
                    newSet: selectedSet.isEmpty ? [primaryURL.standardizedFileURL] : selectedSet,
                    visualOrder: visualOrder
                )
                return configuration.onSelectionRequest(
                    SidebarSelectionChange(primary: .library(primaryURL), libraryURLs: urls)
                )
            }, onAction: { [weak self] item, action in
                guard let self, let configuration = self.configuration, !isApplyingSnapshot, case .library(let url) = item,
                      configuration.libraryFiles.contains(where: { $0.standardizedFileURL == url }) else { return }
                switch action {
                case .addToPlaylist: configuration.onAddLibraryItemToPlaylist(url)
                case .revealInFinder: NSWorkspace.shared.activateFileViewerSelecting([url])
                case .moveToTrash: configuration.onMoveFileToTrash(url)
                case .remove: break
                }
            }, onExpansionStateChange: { [weak self] state in
                guard let self, !isDetached, state.key == libraryExpansionKey else { return }
                libraryExpansionState = state
                updateGroupButton()
            }
        ))
        updateGroupButton()
    }

    private func updateGroupButton() {
        guard let revision = libraryRevision else { return }
        let collapsed = libraryExpansionState.key == libraryExpansionKey && libraryExpansionState.areAllGroupsCollapsed
        toggleGroups.isEnabled = grouping != .none && libraryModels.presentation?.revision == revision && libraryExpansionState.key == libraryExpansionKey && libraryExpansionState.groupCount > 0
        let action = collapsed ? "Expand" : "Collapse"
        let help = grouping == .none ? "Choose Kind or Folder grouping to collapse sections" : "\(action) all \(grouping == .kind ? "kinds" : "folders")"
        toggleGroups.toolTip = help
        toggleGroups.sidebarAccessibilityElement.setAccessibilityLabel(help)
        toggleGroups.image = NSImage(systemSymbolName: collapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical", accessibilityDescription: nil)
    }

    private func updatePlaylistOutline() {
        guard let configuration else { return }
        let items = configuration.playlistItems
        setOutlineHidden(items.isEmpty, section: .playlist)
        playlistCaption.superview?.isHidden = !items.isEmpty
        let selected: SidebarOutlineItemID? = if case .playlist(let id) = configuration.sidebarSelection { .playlist(id) } else { nil }
        let model = SidebarOutlineModel(roots: items.map {
            SidebarOutlineItem(id: .playlist($0.id), title: $0.title, isMissing: !$0.exists, accessoryAction: .remove, contextActions: [.remove])
        })
        playlistOutline.update(SidebarOutlineConfiguration(
            contentRevision: AnyHashable(items), modelBuilder: { model },
            selectedItemIDs: Set(configuration.selectedPlaylistEntryIDs.map { .playlist($0) }), primarySelectedItemID: selected,
            expansionStore: expansionStore, navigationSection: items.isEmpty ? nil : navigationSection(.playlist), navigationCoordinator: navigation,
            allowsMultipleSelection: true, allowsEmptySelection: true,
            onSelectionChange: { [weak self] ids, primary in
                guard let self, let configuration = self.configuration, !isApplyingSnapshot else { return false }
                let selected = Set(ids.compactMap { if case .playlist(let id) = $0 { id } else { nil } })
                let primaryID: UUID? = if case .playlist(let id) = primary { id } else { selected.first }
                guard let primaryID else {
                    return configuration.onSelectionRequest(.cleared)
                }
                let playlistIDs = SidebarSelectionOrdering.updatingOrder(
                    previous: configuration.selectedPlaylistEntryIDs,
                    newSet: selected.isEmpty ? [primaryID] : selected,
                    visualOrder: model.leafPlaylistIDs
                )
                return configuration.onSelectionRequest(
                    SidebarSelectionChange(primary: .playlist(primaryID), playlistEntryIDs: playlistIDs)
                )
            }, onAction: { [weak self] item, action in
                guard let self, let configuration = self.configuration, !isApplyingSnapshot, case .playlist(let id) = item, action == .remove else { return }
                configuration.onRemovePlaylistItem(id)
            }
        ))
    }

    private func updateAudioOutline() {
        guard let configuration else { return }
        let files = configuration.audioFiles
        setOutlineHidden(files.isEmpty, section: .audio)
        audioCaption.superview?.isHidden = !files.isEmpty || configuration.libraryLoadFailure != nil
        let selected = configuration.selectedAudioURL.map { SidebarOutlineItemID.audio($0.standardizedFileURL) }
        var statuses: [SidebarOutlineItemID: SidebarOutlineItemStatus] = [:]
        if let activeAudioURL {
            let status: SidebarOutlineItemStatus = switch configuration.session.backgroundAudioPlaybackState {
            case .stopped: .stoppedAudio
            case .paused: .pausedAudio
            case .playing: .playingAudio
            }
            statuses[.audio(activeAudioURL)] = status
        }
        audioOutline.update(SidebarOutlineConfiguration(
            contentRevision: AnyHashable(configuration.libraryRevision), modelBuilder: { [weak self] in
                guard let configuration = self?.configuration else { return .empty }
                return SidebarOutlineModel(roots: configuration.audioFiles.map {
                    SidebarOutlineItem(id: .audio($0.standardizedFileURL), title: configuration.displayName($0), contextActions: [.revealInFinder, .moveToTrash])
                })
            }, selectedItemIDs: selected.map { [$0] } ?? [], primarySelectedItemID: selected, itemStatuses: statuses,
            expansionStore: expansionStore, navigationSection: files.isEmpty ? nil : navigationSection(.audio),
            navigationCoordinator: navigation, allowsEmptySelection: true,
            onSelectionChange: { [weak self] _, primary in
                guard let self, let configuration = self.configuration, !isApplyingSnapshot else { return false }
                let url: URL? = if case .audio(let url) = primary { url.standardizedFileURL } else { nil }
                mutateLocalConfiguration { $0.selectedAudioURL = url }
                configuration.setSelectedAudioURL(url)
                guard !isDetached else { return false }
                refreshAudioState()
                return true
            }, onDefaultAction: { [weak self] item in
                guard let self, let configuration = self.configuration, !isApplyingSnapshot, case .audio(let url) = item else { return }
                mutateLocalConfiguration { $0.selectedAudioURL = url }
                configuration.setSelectedAudioURL(url)
                guard let current = self.configuration else { return }
                performAudio(AudioSidebarInteraction.defaultAction(targetURL: url, activeURL: activeAudioURL, isPlaying: current.session.isBackgroundAudioPlaying))
            }, onSpaceAction: { [weak self] item in
                guard let self, let configuration = self.configuration, !isApplyingSnapshot else { return }
                if case .audio(let url) = item {
                    mutateLocalConfiguration { $0.selectedAudioURL = url }
                    configuration.setSelectedAudioURL(url)
                }
                guard let current = self.configuration else { return }
                performAudio(AudioSidebarInteraction.toggleAction(selectedURL: current.selectedAudioURL, activeURL: activeAudioURL))
            }, onAction: { [weak self] item, action in
                guard let self, let configuration = self.configuration, !isApplyingSnapshot, case .audio(let url) = item,
                      configuration.audioFiles.contains(where: { $0.standardizedFileURL == url }) else { return }
                switch action {
                case .revealInFinder: NSWorkspace.shared.activateFileViewerSelecting([url])
                case .moveToTrash: configuration.onMoveFileToTrash(url)
                case .addToPlaylist, .remove: break
                }
            }
        ))
    }

    private func updateWindowOutline() {
        guard let configuration else { return }
        let windows = configuration.captureWindows
        setOutlineHidden(windows.isEmpty, section: .windows)
        let selected: SidebarOutlineItemID? = if case .window(let id) = configuration.sidebarSelection { .window(id) } else { nil }
        windowOutline.update(SidebarOutlineConfiguration(
            contentRevision: AnyHashable(windows.map { "\($0.windowID)|\($0.appName)|\($0.title)" }), modelBuilder: {
                SidebarOutlineModel(roots: windows.map { SidebarOutlineItem(id: .window($0.windowID), title: $0.title == $0.appName ? $0.appName : "\($0.appName): \($0.title)") })
            }, selectedItemIDs: selected.map { [$0] } ?? [], primarySelectedItemID: selected,
            expansionStore: expansionStore, navigationSection: windows.isEmpty ? nil : navigationSection(.windows), navigationCoordinator: navigation,
            allowsEmptySelection: true, onSelectionChange: { [weak self] _, primary in
                guard let self, let configuration = self.configuration, !isApplyingSnapshot else { return false }
                guard let primary else { return configuration.onSelectionRequest(.cleared) }
                guard case .window(let id) = primary else { return false }
                return configuration.onSelectionRequest(SidebarSelectionChange(primary: .window(id)))
            }
        ))
    }
}

private final class SidebarDocumentStackView: NSStackView {
    override var isFlipped: Bool { true }
}
