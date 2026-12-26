import AppKit
import Combine

@MainActor
final class RemoteSettingsController: NSViewController, NSTextFieldDelegate {
    let coordinator: RemoteControlCoordinator

    let enableCheckbox = NSButton(checkboxWithTitle: "Enable Remote Control Server", target: nil, action: nil)
    let statusLabel = outputSettingsLabel(secondary: true)
    let retryButton = NSButton(title: "Retry", target: nil, action: nil)
    let bindModePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let bindModeNotice = outputSettingsLabel(secondary: true)
    let portField = NSTextField(string: "")
    let portNotice = outputSettingsLabel(secondary: true)
    let requireAuthCheckbox = NSButton(checkboxWithTitle: "Require API token on This Mac", target: nil, action: nil)
    let authWarningLabel = outputSettingsLabel(secondary: true)
    let tokenField = outputSettingsLabel(secondary: true)
    let copyTokenButton = NSButton(title: "Copy Token", target: nil, action: nil)
    let rotateTokenButton = NSButton(title: "Rotate Token", target: nil, action: nil)
    let tokenFeedbackLabel = outputSettingsLabel(secondary: true)
    let clientsLabel = outputSettingsLabel(secondary: true)

    let idsDisclosureButton = NSButton(title: "Show Workspace & Output IDs", target: nil, action: nil)
    let idsLabel = outputSettingsLabel(secondary: true)
    let diagnosticsDisclosureButton = NSButton(title: "Show Diagnostics (0 events)", target: nil, action: nil)
    let diagnosticsLabel = outputSettingsLabel(secondary: true)

    private(set) var isPresented = false
    private var showingIDs = false
    private var showingDiagnostics = false
    private var subscriptions = Set<AnyCancellable>()

    init(coordinator: RemoteControlCoordinator) {
        self.coordinator = coordinator
        super.init(nibName: nil, bundle: nil)

        coordinator.$preferences
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.render() }
            .store(in: &subscriptions)
        coordinator.$phase
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.render() }
            .store(in: &subscriptions)
        coordinator.$connectedClients
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.renderClients() }
            .store(in: &subscriptions)
        coordinator.$recentEvents
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.renderDiagnostics() }
            .store(in: &subscriptions)
        coordinator.controlPlane.outputs.profiles.$document
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.renderIDs() }
            .store(in: &subscriptions)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let form = OutputSettingsForm(frame: .zero)
        view = NSView()
        outputSettingsPin(form, to: view, inset: 20)

        form.section("Server")
        enableCheckbox.target = self
        enableCheckbox.action = #selector(enableChanged(_:))
        enableCheckbox.setAccessibilityIdentifier("settings.remote.enable")
        form.add(outputSettingsRow("", enableCheckbox))

        retryButton.target = self
        retryButton.action = #selector(retryPressed(_:))
        retryButton.isHidden = true
        form.add(outputSettingsRow("Status", outputSettingsHorizontal([statusLabel, retryButton, NSView()])))

        configureBindModePopup()
        form.add(outputSettingsRow("Access", outputSettingsHorizontal([bindModePopup, NSView()])))
        bindModeNotice.isHidden = true
        form.add(bindModeNotice)

        portField.delegate = self
        portField.target = self
        portField.action = #selector(portFieldCommitted(_:))
        portField.placeholderString = "\(RemoteControlPreferences.defaultPort)"
        portField.widthAnchor.constraint(equalToConstant: 90).isActive = true
        portField.setAccessibilityLabel("Remote Control Port")
        portField.setAccessibilityIdentifier("settings.remote.port")
        form.add(outputSettingsRow("Port", outputSettingsHorizontal([portField, NSView()])))
        portNotice.textColor = .systemOrange
        portNotice.isHidden = true
        form.add(portNotice)

        form.section("Authentication")
        requireAuthCheckbox.target = self
        requireAuthCheckbox.action = #selector(requireAuthChanged(_:))
        requireAuthCheckbox.setAccessibilityIdentifier("settings.remote.requireAuth")
        form.add(outputSettingsRow("", requireAuthCheckbox))
        authWarningLabel.textColor = .systemOrange
        authWarningLabel.isHidden = true
        form.add(authWarningLabel)

        copyTokenButton.target = self
        copyTokenButton.action = #selector(copyTokenPressed(_:))
        rotateTokenButton.target = self
        rotateTokenButton.action = #selector(rotateTokenPressed(_:))
        form.add(outputSettingsFieldGroup("API Token", tokenField, actions: [copyTokenButton, rotateTokenButton]))
        tokenFeedbackLabel.isHidden = true
        form.add(tokenFeedbackLabel)

        form.section("Clients")
        form.add(outputSettingsRow("Connected", clientsLabel))

        form.section("Identifiers & Diagnostics")
        idsDisclosureButton.bezelStyle = .rounded
        idsDisclosureButton.target = self
        idsDisclosureButton.action = #selector(toggleIDs(_:))
        idsLabel.isSelectable = true
        idsLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        idsLabel.isHidden = true
        form.add(outputSettingsActionRow([idsDisclosureButton]))
        form.add(idsLabel)

        diagnosticsDisclosureButton.bezelStyle = .rounded
        diagnosticsDisclosureButton.target = self
        diagnosticsDisclosureButton.action = #selector(toggleDiagnostics(_:))
        diagnosticsLabel.isSelectable = true
        diagnosticsLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        diagnosticsLabel.isHidden = true
        form.add(outputSettingsActionRow([diagnosticsDisclosureButton]))
        form.add(diagnosticsLabel)

        render()
        renderClients()
        renderIDs()
        renderDiagnostics()
    }

    func setPresented(_ value: Bool) {
        isPresented = value
        if value {
            _ = view
            render()
            renderClients()
            renderIDs()
            renderDiagnostics()
        } else {
            finishEditing()
        }
    }

    func finishEditing() {
        guard isViewLoaded else { return }
        finishOutputSettingsFieldEditing(in: view)
        commitPortFieldIfChanged()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        commitPortFieldIfChanged()
    }

    // MARK: - Rendering

    private func render() {
        guard isViewLoaded else { return }
        let prefs = coordinator.preferences
        enableCheckbox.state = prefs.enabled ? .on : .off

        if let idx = RemoteControlBindMode.allCases.firstIndex(of: prefs.bindMode) {
            bindModePopup.selectItem(at: idx)
        }
        if prefs.bindMode == .localNetwork {
            bindModeNotice.stringValue = "Local Network mode advertises _eucaly-control._tcp via Bonjour and uses plaintext HTTP/WebSocket with Bearer token authentication for trusted AV production LANs."
            bindModeNotice.isHidden = false
        } else {
            bindModeNotice.stringValue = "Only apps running on this Mac can connect (127.0.0.1 and ::1)."
            bindModeNotice.isHidden = false
        }

        if portField.currentEditor() == nil {
            portField.stringValue = "\(prefs.port)"
        }

        if prefs.bindMode == .localNetwork {
            requireAuthCheckbox.state = .on
            requireAuthCheckbox.isEnabled = false
            authWarningLabel.stringValue = "API token authentication is always required in Local Network mode."
            authWarningLabel.textColor = .secondaryLabelColor
            authWarningLabel.isHidden = false
        } else {
            requireAuthCheckbox.state = prefs.requireAuthOnLocalhost ? .on : .off
            requireAuthCheckbox.isEnabled = true
            if !prefs.requireAuthOnLocalhost {
                authWarningLabel.stringValue = "Warning: Any local process on this Mac can control outputs without a token."
                authWarningLabel.textColor = .systemOrange
                authWarningLabel.isHidden = false
            } else {
                authWarningLabel.stringValue = ""
                authWarningLabel.isHidden = true
            }
        }

        switch coordinator.phase {
        case .disabled:
            statusLabel.stringValue = "Off"
            statusLabel.textColor = .secondaryLabelColor
            retryButton.isHidden = true
        case .starting:
            statusLabel.stringValue = "Starting…"
            statusLabel.textColor = .secondaryLabelColor
            retryButton.isHidden = true
        case .waiting(let reason):
            statusLabel.stringValue = "Waiting (\(reason))"
            statusLabel.textColor = .systemOrange
            retryButton.isHidden = false
        case .listening(let port, let mode):
            let hostText = mode == .localhostOnly ? "127.0.0.1:\(port)" : "All interfaces, port \(port)"
            statusLabel.stringValue = "Listening (\(hostText))"
            statusLabel.textColor = .systemGreen
            retryButton.isHidden = true
        case .stopping:
            statusLabel.stringValue = "Stopping…"
            statusLabel.textColor = .secondaryLabelColor
            retryButton.isHidden = true
        case .failed(let failure):
            statusLabel.stringValue = failure.userMessage
            statusLabel.textColor = .systemOrange
            retryButton.isHidden = false
        }

        renderTokenStatus()
    }

    private func renderTokenStatus() {
        guard isViewLoaded else { return }
        switch coordinator.currentToken(allowInteraction: false) {
        case .success(let token?):
            let suffix = String(token.suffix(4))
            tokenField.stringValue = "••••••••••••••••••••\(suffix)"
        case .success(nil):
            tokenField.stringValue = "Not generated yet (created automatically when enabled)"
        case .failure(let failure):
            tokenField.stringValue = failure.userMessage
        }
    }

    private func renderClients() {
        guard isViewLoaded else { return }
        let clients = coordinator.connectedClients
        if clients.isEmpty {
            clientsLabel.stringValue = "No active connections"
        } else {
            let lines = clients.map { client in
                let kind = client.isWebSocket ? "WebSocket" : "HTTP"
                let auth = client.authenticated ? "authenticated" : "unauthenticated"
                return "\(client.remoteAddress) · \(kind) (\(auth))"
            }
            clientsLabel.stringValue = "\(clients.count) connected\n" + lines.joined(separator: "\n")
        }
    }

    private func renderIDs() {
        guard isViewLoaded else { return }
        let doc = coordinator.controlPlane.outputs.profiles.document
        var lines: [String] = []
        for (idx, ws) in doc.workspaces.enumerated() {
            lines.append("Workspace slot:\(idx + 1) \(ws.name): \(ws.id.uuidString)")
            let dests = doc.destinations.filter { $0.workspaceID == ws.id }
            for dest in dests {
                lines.append("  Output \(dest.name): \(dest.id.uuidString)")
            }
        }
        idsLabel.stringValue = lines.joined(separator: "\n")
    }

    private func renderDiagnostics() {
        guard isViewLoaded else { return }
        let events = coordinator.recentEvents
        diagnosticsDisclosureButton.title = (showingDiagnostics ? "Hide" : "Show") + " Diagnostics (\(events.count) events)"
        if events.isEmpty {
            diagnosticsLabel.stringValue = "No recent remote control events."
        } else {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            diagnosticsLabel.stringValue = events.reversed().map { event in
                "[\(formatter.string(from: event.timestamp))] \(event.isError ? "ERR " : "")\(event.summary)"
            }.joined(separator: "\n")
        }
    }

    private func configureBindModePopup() {
        bindModePopup.removeAllItems()
        for mode in RemoteControlBindMode.allCases {
            let item = NSMenuItem(title: mode.displayName, action: nil, keyEquivalent: "")
            item.representedObject = mode.rawValue
            bindModePopup.menu?.addItem(item)
        }
        bindModePopup.target = self
        bindModePopup.action = #selector(bindModeChanged(_:))
        bindModePopup.setAccessibilityLabel("Remote Control Access Mode")
        bindModePopup.setAccessibilityIdentifier("settings.remote.bindMode")
    }

    private func preferencesWithCommittedPortField() -> RemoteControlPreferences {
        var next = coordinator.preferences
        let trimmed = portField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Int(trimmed), (1...65535).contains(parsed) else {
            portNotice.stringValue = "Enter a TCP port between 1 and 65535."
            portNotice.isHidden = false
            portField.stringValue = "\(next.port)"
            return next
        }
        portNotice.stringValue = ""
        portNotice.isHidden = true
        next.port = UInt16(parsed)
        return next
    }

    private func commitPortFieldIfChanged() {
        let next = preferencesWithCommittedPortField()
        if next.port != coordinator.preferences.port {
            coordinator.applyPreferences(next, allowKeychainInteraction: true)
        }
    }

    // MARK: - Actions

    @objc private func portFieldCommitted(_ sender: Any?) {
        commitPortFieldIfChanged()
    }

    @objc private func enableChanged(_ sender: NSButton) {
        var next = preferencesWithCommittedPortField()
        next.enabled = sender.state == .on
        coordinator.applyPreferences(next, allowKeychainInteraction: true)
    }

    @objc private func retryPressed(_ sender: Any?) {
        let next = preferencesWithCommittedPortField()
        if next.port != coordinator.preferences.port {
            coordinator.applyPreferences(next, allowKeychainInteraction: true)
        } else {
            coordinator.retryStart()
        }
    }

    @objc private func bindModeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let mode = RemoteControlBindMode(rawValue: raw) else { return }
        var next = preferencesWithCommittedPortField()
        next.bindMode = mode
        coordinator.applyPreferences(next, allowKeychainInteraction: true)
    }

    @objc private func requireAuthChanged(_ sender: NSButton) {
        var next = preferencesWithCommittedPortField()
        next.requireAuthOnLocalhost = sender.state == .on
        coordinator.applyPreferences(next, allowKeychainInteraction: true)
    }

    @objc private func copyTokenPressed(_ sender: Any?) {
        switch coordinator.ensureToken(allowInteraction: true) {
        case .success(let token):
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(token, forType: .string)
            tokenFeedbackLabel.stringValue = "API token copied to clipboard."
            tokenFeedbackLabel.textColor = .secondaryLabelColor
            tokenFeedbackLabel.isHidden = false
            renderTokenStatus()
        case .failure(let failure):
            tokenFeedbackLabel.stringValue = failure.userMessage
            tokenFeedbackLabel.textColor = .systemOrange
            tokenFeedbackLabel.isHidden = false
        }
    }

    @objc private func rotateTokenPressed(_ sender: Any?) {
        switch coordinator.rotateToken() {
        case .success:
            tokenFeedbackLabel.stringValue = "API token rotated. Active WebSocket clients were disconnected."
            tokenFeedbackLabel.textColor = .secondaryLabelColor
            tokenFeedbackLabel.isHidden = false
            renderTokenStatus()
        case .failure(let failure):
            tokenFeedbackLabel.stringValue = failure.userMessage
            tokenFeedbackLabel.textColor = .systemOrange
            tokenFeedbackLabel.isHidden = false
        }
    }

    @objc private func toggleIDs(_ sender: Any?) {
        showingIDs.toggle()
        idsDisclosureButton.title = showingIDs ? "Hide Workspace & Output IDs" : "Show Workspace & Output IDs"
        idsLabel.isHidden = !showingIDs
        if showingIDs { renderIDs() }
    }

    @objc private func toggleDiagnostics(_ sender: Any?) {
        showingDiagnostics.toggle()
        diagnosticsLabel.isHidden = !showingDiagnostics
        renderDiagnostics()
    }
}
