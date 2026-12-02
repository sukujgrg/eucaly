//
//  eucalyApp.swift
//  eucaly
//
//  Created by Suku on 3/2/2026.
//

import AppKit
import Combine

nonisolated enum AppLaunchContext {
    static let isRunningTests = NSClassFromString("XCTestCase") != nil
    static let testHostFocusRequestArgument = "--eucaly-xctest-foreground"
    static func rejectsUninjectedTestHostFocusRequest(arguments: [String], isRunningTests: Bool) -> Bool {
        arguments.contains(testHostFocusRequestArgument) && !isRunningTests
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let updates = AppUpdateViewModel(driver: SparkleUpdateDriver())
    // Read monitor preferences after EucalyApp has migrated sandbox preferences.
    lazy var projectionDisplays = ProjectionDisplayManager(defaults: AppLaunchContext.isRunningTests ? nil : .standard)

    lazy var outputProfiles = OutputProfileStore(defaults: AppLaunchContext.isRunningTests ? nil : .standard, monitor: projectionDisplays.target,
        retirementCleanup: AppLaunchContext.isRunningTests ? nil : OutputRetirementCleanup(defaults: .standard))
    lazy var networkOutputs = NetworkOutputRouter()
    lazy var outputs = OutputCoordinator(profiles: outputProfiles, displays: projectionDisplays, retainsPreparedSessions: true, network: networkOutputs)
    lazy var workspaceWindows = OutputWorkspaceWindows(outputs: outputs, updates: updates,
        defaults: AppLaunchContext.isRunningTests ? nil : .standard,
        manageWorkspaces: { [weak self] in self?.showSettings(pane: .workspaces) })
    lazy var controlPlane = WorkspaceControlPlane(
        outputs: outputs,
        badgeProvider: { [weak self] id in
            self?.workspaceWindows.tabBadges.badge(for: id) ?? .teal
        },
        controlsPreviewState: { [weak self] id in
            guard let self, let controls = self.workspaceWindows.controllers[id] else {
                return .closed
            }
            let flow = self.outputs.existingProgram(workspace: id)?.flow
            return WorkspaceControlsPreviewState(
                isControlsOpen: controls.window != nil,
                isEditorPreviewSource: controls.commands.isEditingLyrics || flow?.previewSource == .lyrics,
                isEditorPreviewSynced: controls.commands.isEditorPreviewSynced,
                hasSecurityScopedAccess: controls.commands.hasSecurityScopedAccess
            )
        }
    )
    private struct LaunchProgress {
        var launched: Bool
        var restored: Bool
        var restorationObserver: AnyCancellable?
    }

    private enum AppLifecycle {
        case launching(LaunchProgress)
        case running
        case confirmingTermination(priorLaunch: LaunchProgress?)
        case cleaningUpForTermination(Task<Void, Never>)
        case readyToTerminate
    }

    private(set) var settings: SettingsWindowController?
    private let settingsDefaults: UserDefaults
    private let performTerminationCleanup: @MainActor (AppDelegate, NSApplication) async -> Void
    private let replyToTermination: @MainActor (NSApplication, Bool) -> Void
    private var settingsRequests = Set<AnyCancellable>()
    private var menus: AppMenuController?
    private var lifecycle: AppLifecycle = .launching(LaunchProgress(launched: false, restored: false, restorationObserver: nil))

    init(
        settingsDefaults: UserDefaults = .standard,
        performTerminationCleanup: (@MainActor (AppDelegate, NSApplication) async -> Void)? = nil,
        replyToTermination: @escaping @MainActor (NSApplication, Bool) -> Void = { application, shouldTerminate in
            application.reply(toApplicationShouldTerminate: shouldTerminate)
        }
    ) {
        self.settingsDefaults = settingsDefaults
        self.performTerminationCleanup = performTerminationCleanup ?? { app, sender in
            await app.defaultTerminationCleanup(in: sender)
        }
        self.replyToTermination = replyToTermination
        super.init()
    }

    func showSettings(pane: NativeSettingsController.Pane? = nil, profileID: UUID? = nil) {
        if settings == nil {
            settings = SettingsWindowController(outputs: outputs, workspaces: workspaceWindows, updates: updates, defaults: settingsDefaults)
        }
        settings?.show(pane: pane, profileID: profileID)
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        guard !AppLaunchContext.isRunningTests else { return }
        menus = AppMenuController(app: self)
        menus?.install(in: NSApp)
        observeWindowRestoration()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NotificationCenter.default.publisher(for: .showManageOutputsSettings)
            .sink { [weak self] _ in self?.showSettings(pane: .outputs) }
            .store(in: &settingsRequests)
        NotificationCenter.default.publisher(for: .showManageProfilesSettings)
            .sink { [weak self] note in
                let profileID = note.userInfo?[Self.manageProfilesIDKey] as? UUID
                self?.showSettings(pane: .profiles, profileID: profileID)
            }
            .store(in: &settingsRequests)
        // Hosted unit tests use an injected driver and never contact the feed.
        if !AppLaunchContext.isRunningTests {
            updates.start()
            markFinishedLaunching()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func observeWindowRestoration() {
        let observer = NotificationCenter.default.publisher(for: NSApplication.didFinishRestoringWindowsNotification)
            .sink { [weak self] _ in
                self?.markFinishedRestoring()
            }
        switch lifecycle {
        case .launching(var progress):
            progress.restorationObserver = observer
            lifecycle = .launching(progress)
        case .confirmingTermination(priorLaunch: var progress?):
            progress.restorationObserver = observer
            lifecycle = .confirmingTermination(priorLaunch: progress)
        default:
            break
        }
    }

    private func markFinishedLaunching() {
        switch lifecycle {
        case .launching(var progress):
            progress.launched = true
            lifecycle = .launching(progress)
            openInitialWorkspaceIfReady()
        case .confirmingTermination(priorLaunch: var progress?):
            progress.launched = true
            lifecycle = .confirmingTermination(priorLaunch: progress)
        default:
            break
        }
    }

    private func markFinishedRestoring() {
        switch lifecycle {
        case .launching(var progress):
            progress.restored = true
            lifecycle = .launching(progress)
            openInitialWorkspaceIfReady()
        case .confirmingTermination(priorLaunch: var progress?):
            progress.restored = true
            lifecycle = .confirmingTermination(priorLaunch: progress)
        default:
            break
        }
    }

    private func openInitialWorkspaceIfReady() {
        guard case .launching(let progress) = lifecycle, progress.launched, progress.restored else { return }
        lifecycle = .running
        workspaceWindows.openInitialWorkspace()
    }

    #if DEBUG
    func beginLaunchBarrierForTests(launched: Bool = true) {
        observeWindowRestoration()
        if launched { markFinishedLaunching() }
    }
    #endif

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !AppLaunchContext.isRunningTests else { return false }
        workspaceWindows.reopen()
        sender.activate(ignoringOtherApps: true)
        return false
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let priorLaunch: LaunchProgress?
        switch lifecycle {
        case .readyToTerminate:
            return .terminateNow
        case .confirmingTermination:
            return .terminateCancel
        case .cleaningUpForTermination:
            return .terminateLater
        case .launching(let progress):
            priorLaunch = progress
        case .running:
            priorLaunch = nil
        }

        lifecycle = .confirmingTermination(priorLaunch: priorLaunch)
        guard ApplicationTerminationCoordinator.shared.confirmApplicationTermination() else {
            if case .confirmingTermination(let updatedLaunch) = lifecycle {
                if let updatedLaunch {
                    lifecycle = .launching(updatedLaunch)
                    openInitialWorkspaceIfReady()
                } else {
                    lifecycle = .running
                }
            }
            return .terminateCancel
        }

        settings?.finishPresentation()

        let cleanupTask = Task { @MainActor in
            await performTerminationCleanup(self, sender)
            lifecycle = .readyToTerminate
            replyToTermination(sender, true)
        }
        lifecycle = .cleaningUpForTermination(cleanupTask)
        return .terminateLater
    }

    private func defaultTerminationCleanup(in sender: NSApplication) async {
        outputs.stopAllOutputs()
        await networkOutputs.shutdown()
        await ScreenCaptureManager.shared.stopAllCaptures()
        closePresentationWindows(in: sender)
        await outputProfiles.waitForPersistence()
    }

    private func closePresentationWindows(in application: NSApplication) {
        for window in application.windows where window is PresentationWindow {
            window.orderOut(nil)
            window.close()
        }
    }
}

@main
@MainActor
enum EucalyApp {
    static func main() {
        #if DEBUG
        // A test may foreground its exact existing installation. If launch
        // services cannot reuse that injected process, never restore user data
        // in a new, uninjected application instance.
        guard !AppLaunchContext.rejectsUninjectedTestHostFocusRequest(
            arguments: CommandLine.arguments, isRunningTests: AppLaunchContext.isRunningTests) else { return }
        #endif
        if !AppLaunchContext.isRunningTests {
            SandboxPreferencesMigration.migrateIfNeeded()
            WorkspaceWindowPreferences.removeLegacyFrames(from: .standard)
        }
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}

extension Notification.Name {
    static let showManageOutputsSettings = Notification.Name("showManageOutputsSettings")
    static let showManageProfilesSettings = Notification.Name("showManageProfilesSettings")
    static let newLyrics = Notification.Name("newLyrics")
    static let saveLyrics = Notification.Name("saveLyrics")
    static let showLibrarySearch = Notification.Name("showLibrarySearch")
    static let refreshLibrary = Notification.Name("refreshLibrary")
}

extension AppDelegate {
    static let manageProfilesIDKey = "profileID"

    static func postShowManageProfiles(profileID: UUID? = nil) {
        var userInfo: [AnyHashable: Any]?
        if let profileID { userInfo = [manageProfilesIDKey: profileID] }
        NotificationCenter.default.post(name: .showManageProfilesSettings, object: nil, userInfo: userInfo)
    }
}
