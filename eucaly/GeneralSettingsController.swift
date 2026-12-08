import AppKit
import Combine

/// Native General preferences use the existing keys consumed by the workspace.
@MainActor
final class GeneralSettingsController: NSViewController {
    let updates: AppUpdateViewModel
    let defaults: UserDefaults
    let themes: ChromeThemeProvider
    let libraryName = outputSettingsLabel(heading: true)
    let libraryPath = outputSettingsLabel(secondary: true)
    let libraryNotice = outputSettingsLabel(secondary: true)
    let chooseLibraryButton = NSButton(title: "Choose…", target: nil, action: nil)
    let themePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let automaticUpdates = NSButton(checkboxWithTitle: "Automatically Check for Updates", target: nil, action: nil)
    let checkUpdatesButton = NSButton(title: "Check for Updates…", target: nil, action: nil)
    let cacheLabel = outputSettingsLabel(secondary: true)
    nonisolated private enum BookmarkCache: Sendable {
        case empty
        case resolved(bookmark: String, access: SecurityScopedAccess?)

        var bookmark: String? {
            switch self {
            case .empty: return nil
            case .resolved(let bookmark, _): return bookmark
            }
        }

        var accessURL: URL? {
            switch self {
            case .empty: return nil
            case .resolved(_, let access): return access?.url
            }
        }
    }

    private let readCacheStats: @MainActor () async -> CacheManager.CacheStats
    private let clearCache: @MainActor () -> Void
    private var subscriptions = Set<AnyCancellable>()
    private var renderTask: Task<Void, Never>?
    private var cacheStatsTask: Task<Void, Never>?
    private var cacheStatsGeneration = UUID()
    private var bookmarkCache: BookmarkCache = .empty
    private var isPresented = false

    init(updates: AppUpdateViewModel, defaults: UserDefaults = .standard,
         themes: ChromeThemeProvider? = nil,
         readCacheStats: @escaping @MainActor () async -> CacheManager.CacheStats = {
             await CacheManager.shared.cacheStats()
         },
         clearCache: @escaping @MainActor () -> Void = { CacheManager.shared.clearAllCaches() }) {
        self.updates = updates; self.defaults = defaults
        let resolvedThemes = themes ?? ChromeThemeProvider.shared
        self.themes = resolvedThemes
        self.readCacheStats = readCacheStats; self.clearCache = clearCache
        super.init(nibName: nil, bundle: nil)
        updates.$state.sink { [weak self] state in self?.renderUpdates(state) }.store(in: &subscriptions)
        resolvedThemes.$themeID
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.renderThemeSelection() }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRender() }.store(in: &subscriptions)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit {
        renderTask?.cancel()
        cacheStatsTask?.cancel()
    }

    override func loadView() {
        let form = OutputSettingsForm(frame: .zero); view = NSView()
        outputSettingsPin(form, to: view, inset: 20)
        form.section("Library")
        libraryPath.isSelectable = true
        let libraryDetails = NSStackView(views: [libraryName, libraryPath])
        libraryDetails.orientation = .vertical; libraryDetails.alignment = .leading; libraryDetails.spacing = 4
        for label in [libraryName, libraryPath] { label.widthAnchor.constraint(equalTo: libraryDetails.widthAnchor).isActive = true }
        chooseLibraryButton.target = self; chooseLibraryButton.action = #selector(chooseLibrary(_:))
        form.add(outputSettingsFieldGroup("Folder", libraryDetails, actions: [chooseLibraryButton]))
        libraryNotice.textColor = .systemOrange; libraryNotice.isHidden = true
        form.add(libraryNotice)
        form.section("Appearance")
        configureThemePopup()
        form.add(outputSettingsRow("Theme", outputSettingsHorizontal([themePopup, NSView()])))
        form.add(outputSettingsLabel("Follows macOS Light and Dark appearance.", secondary: true))
        form.section("Updates")
        automaticUpdates.target = self; automaticUpdates.action = #selector(automaticUpdatesChanged(_:))
        checkUpdatesButton.target = self; checkUpdatesButton.action = #selector(checkUpdates(_:))
        form.add(outputSettingsRow("", automaticUpdates))
        form.add(outputSettingsActionRow([checkUpdatesButton]))
        form.add(outputSettingsLabel("Checks in the background. You choose when to download and install.", secondary: true))
        form.section("Cache")
        let clearCacheButton = NSButton(title: "Clear Cache", target: self, action: #selector(clearCachePressed(_:)))
        clearCacheButton.setAccessibilityLabel("Clear thumbnail cache")
        form.add(outputSettingsFieldGroup("Storage", cacheLabel, actions: [clearCacheButton]))
        form.add(outputSettingsLabel("Thumbnails are recreated as needed.", secondary: true))
        renderPreferences(); renderThemeSelection(); renderUpdates(updates.state); refreshCacheStats()
    }
    func setPresented(_ value: Bool) {
        isPresented = value
        if value {
            _ = view
            renderPreferences(); renderThemeSelection(); refreshCacheStats()
        } else {
            renderTask?.cancel(); renderTask = nil
            cacheStatsTask?.cancel(); cacheStatsTask = nil
            finishEditing(); clearBookmarkCache()
        }
    }
    func finishEditing() {
        guard isViewLoaded else { return }
        finishOutputSettingsFieldEditing(in: view)
    }
    private func scheduleRender() {
        guard isPresented, renderTask == nil else { return }
        renderTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            self.renderTask = nil; self.renderPreferences()
        }
    }
    func renderPreferences() {
        guard isViewLoaded else { return }
        let bookmark = defaults.string(forKey: "libraryRootBookmark") ?? ""
        if isPresented, bookmarkCache.bookmark != bookmark {
            if bookmark.isEmpty {
                cacheResolvedBookmark("", url: nil)
            } else {
                let result = SecurityScopedBookmarks.resolve(bookmark)
                let resolvedBookmark = result?.updatedBookmark ?? bookmark
                if let updated = result?.updatedBookmark { defaults.set(updated, forKey: "libraryRootBookmark") }
                cacheResolvedBookmark(resolvedBookmark, url: result?.url)
            }
        }
        let resolvedRoot = bookmarkCache.accessURL
        let savedPath = defaults.string(forKey: "libraryRootPath") ?? ""
        let displayed = resolvedRoot ?? (savedPath.isEmpty ? nil : URL(fileURLWithPath: savedPath))
        libraryName.stringValue = displayed?.lastPathComponent ?? "No folder selected"
        libraryPath.stringValue = displayed?.path ?? "Choose a folder for your lyrics and media."
        let hasUnresolvedBookmark: Bool
        if case .resolved(let resolvedBookmark, nil) = bookmarkCache, !resolvedBookmark.isEmpty {
            hasUnresolvedBookmark = true
        } else {
            hasUnresolvedBookmark = false
        }
        libraryNotice.stringValue = hasUnresolvedBookmark ? "Choose this folder again to restore access." : ""
        libraryNotice.isHidden = libraryNotice.stringValue.isEmpty
        chooseLibraryButton.title = displayed == nil ? "Choose…" : "Change…"
        chooseLibraryButton.setAccessibilityLabel(displayed == nil ? "Choose Library Folder" : "Change Library Folder")
    }
    private func renderUpdates(_ state: AppUpdateState) {
        guard isViewLoaded else { return }
        automaticUpdates.state = state.automaticallyChecksForUpdates ? .on : .off
        checkUpdatesButton.isEnabled = state.canCheckForUpdates
    }
    private func refreshCacheStats() {
        guard isViewLoaded else { return }
        cacheStatsTask?.cancel()
        let generation = UUID()
        cacheStatsGeneration = generation
        cacheLabel.stringValue = "Measuring cache…"
        cacheLabel.setAccessibilityValue(cacheLabel.stringValue)
        cacheStatsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let stats = await self.readCacheStats()
            guard !Task.isCancelled, self.cacheStatsGeneration == generation else { return }
            self.applyCacheStats(stats)
            self.cacheStatsTask = nil
        }
    }

    private func applyCacheStats(_ stats: CacheManager.CacheStats) {
        cacheLabel.stringValue = "\(String(format: "%.1f", stats.diskSizeMB)) MB on disk · \(stats.diskThumbnails) thumbnails\n\(stats.memoryThumbnails) thumbnails in memory"
        cacheLabel.setAccessibilityValue(cacheLabel.stringValue)
    }

    private func configureThemePopup() {
        themePopup.removeAllItems()
        for theme in ChromeTheme.catalog {
            let item = NSMenuItem(title: theme.displayName, action: nil, keyEquivalent: "")
            item.representedObject = theme.id.rawValue
            item.image = Self.themeSwatchImage(for: theme)
            themePopup.menu?.addItem(item)
        }
        themePopup.target = self
        themePopup.action = #selector(themeChanged(_:))
        themePopup.setContentHuggingPriority(.required, for: .horizontal)
        themePopup.setContentCompressionResistancePriority(.required, for: .horizontal)
        themePopup.setAccessibilityLabel("Theme")
        themePopup.setAccessibilityIdentifier("settings.general.theme")
    }

    private func renderThemeSelection() {
        guard isViewLoaded else { return }
        if let index = ChromeTheme.catalog.firstIndex(where: { $0.id == themes.themeID }) {
            themePopup.selectItem(at: index)
        }
    }

    private static func themeSwatchImage(for theme: ChromeTheme) -> NSImage {
        let size = NSSize(width: 12, height: 12)
        let color = theme.dynamicColor(.accent)
        let image = NSImage(size: size, flipped: false) { rect in
            let insetRect = rect.insetBy(dx: 1, dy: 1)
            let path = NSBezierPath(ovalIn: insetRect)
            color.setFill()
            path.fill()
            NSColor.separatorColor.setStroke()
            path.lineWidth = 0.75
            path.stroke()
            return true
        }
        image.isTemplate = false
        return image
    }

    @objc private func themeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let id = ChromeThemeID(rawValue: raw) else { return }
        themes.select(id)
    }

    @objc private func automaticUpdatesChanged(_ sender: NSButton) { updates.setAutomaticChecks(sender.state == .on) }
    @objc private func checkUpdates(_ sender: Any?) { updates.checkForUpdates() }
    @objc private func clearCachePressed(_ sender: Any?) { clearCache(); refreshCacheStats() }
    @objc private func chooseLibrary(_ sender: Any?) {
        guard let window = view.window, window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.useLibraryFolder(url)
        }
    }
    func useLibraryFolder(_ url: URL) {
        guard let bookmark = SecurityScopedBookmarks.createBookmark(for: url) else {
            libraryNotice.stringValue = "Could not save access to this folder. Choose it again."
            libraryNotice.isHidden = false; return
        }
        defaults.set(bookmark, forKey: "libraryRootBookmark")
        defaults.set(url.path, forKey: "libraryRootPath")
        if isPresented {
            cacheResolvedBookmark(bookmark, url: url)
        } else {
            clearBookmarkCache()
        }
        renderPreferences()
    }
    private func clearBookmarkCache() {
        if case .resolved(_, let access?) = bookmarkCache {
            access.release()
        }
        bookmarkCache = .empty
    }
    private func cacheResolvedBookmark(_ bookmark: String, url: URL?) {
        if case .resolved(_, let existing?) = bookmarkCache {
            if existing.url == url {
                bookmarkCache = .resolved(bookmark: bookmark, access: existing)
                return
            }
            existing.release()
        }
        bookmarkCache = .resolved(bookmark: bookmark, access: url.map { SecurityScopedAccess(url: $0) })
    }
}
