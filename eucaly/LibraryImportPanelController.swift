import AppKit
import UniformTypeIdentifiers

/// Create the native panel on the first Import and reuse it afterward, without
/// adding system-service initialization to workspace startup or activation.
@MainActor
final class LibraryImportPanelController {
    enum Source {
        case library
        case audio

        var contentTypes: [UTType] {
            switch self {
            case .library: Self.libraryTypes
            case .audio: Self.audioTypes
            }
        }

        func acceptsFile(_ url: URL) -> Bool {
            guard url.isFileURL else { return false }
            let kind = LibraryFileKind(url: url)
            switch self {
            case .library: return kind.isPreviewLibraryItem
            case .audio: return kind.isBackgroundAudioSource
            }
        }

        private static let libraryTypes = [
            "txt", "pdf", "jpg", "jpeg", "png", "gif", "webp", "bmp", "tiff",
            "mp4", "mov", "m4v", "avi", "mkv"
        ].compactMap { UTType(filenameExtension: $0) }

        private static let audioTypes = [
            "mp4", "mov", "m4v", "avi", "mkv",
            "mp3", "m4a", "wav", "aiff", "aif", "flac", "aac"
        ].compactMap { UTType(filenameExtension: $0) }
    }

    private struct Request {
        let id = UUID()
        weak var window: NSWindow?
        let source: Source
        let isCurrent: () -> Bool
        let completion: ([URL]) -> Void
    }

    private enum PanelState {
        case uninitialized
        case preparing
        case ready(NSOpenPanel)

        var panel: NSOpenPanel? {
            guard case .ready(let panel) = self else { return nil }
            return panel
        }
    }

    private enum RequestState {
        case idle
        case pending(Request)
        case configuring(Request)
        case presented(Request)

        var isIdle: Bool {
            if case .idle = self { return true }
            return false
        }
    }

    private let makePanel: @MainActor () -> NSOpenPanel
    private let beginSheet: @MainActor (NSOpenPanel, NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void
    private var panelState: PanelState = .uninitialized
    private var requestState: RequestState = .idle
    private lazy var fileSelectionDelegate = FileSelectionDelegate()

    init(
        makePanel: @escaping @MainActor () -> NSOpenPanel = { NSOpenPanel() },
        beginSheet: @escaping @MainActor (NSOpenPanel, NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void = {
            $0.beginSheetModal(for: $1, completionHandler: $2)
        }
    ) {
        self.makePanel = makePanel
        self.beginSheet = beginSheet
    }

    private func preparePanelIfNeeded() {
        guard case .uninitialized = panelState else { return }
        // NSOpenPanel initialization runs a nested AppKit loop. Another click
        // during initialization must not create a second panel.
        panelState = .preparing
        let prepared = makePanel()
        prepared.isReleasedWhenClosed = false
        prepared.allowsMultipleSelection = true
        prepared.prompt = "Import"
        prepared.allowedContentTypes = Source.library.contentTypes
        prepared.canChooseFiles = true
        prepared.canChooseDirectories = false
        panelState = .ready(prepared)
    }

    func present(source: Source, for window: NSWindow, isCurrent: @escaping () -> Bool = { true },
                 completion: @escaping ([URL]) -> Void) {
        guard requestState.isIdle, window.isVisible, window.attachedSheet == nil,
              isCurrent() else { return }
        requestState = .pending(Request(window: window, source: source, isCurrent: isCurrent, completion: completion))
        preparePanelIfNeeded()
        presentPendingRequest()
    }

    func cancel() {
        let wasPresented: Bool
        if case .presented = requestState {
            wasPresented = true
        } else {
            wasPresented = false
        }
        requestState = .idle
        if wasPresented { panelState.panel?.cancel(nil) }
    }

    private func presentPendingRequest() {
        guard case .ready(let panel) = panelState,
              case .pending(let request) = requestState else { return }
        guard let window = request.window, window.isVisible, window.attachedSheet == nil, request.isCurrent() else {
            requestState = .idle
            return
        }
        let requestID = request.id
        requestState = .configuring(request)
        fileSelectionDelegate.source = request.source
        panel.delegate = fileSelectionDelegate
        panel.allowedContentTypes = request.source.contentTypes
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.message = request.source == .audio
            ? "Choose audio or video files to use as background audio." : ""
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard case .configuring(let current) = requestState, current.id == requestID else { return }
        // A window can now present another workspace without closing. Native
        // panel creation/configuration may run a nested AppKit loop, so check
        // the request's live controls owner again at the presentation boundary.
        guard request.isCurrent(), window.isVisible, window.attachedSheet == nil else {
            requestState = .idle
            return
        }
        requestState = .presented(request)
        // AppKit's reply may outlive the import. Keep its workspace callback in
        // the presented request so cancel/completion releases it immediately.
        beginSheet(panel, window) { [weak self, weak panel] response in
            guard let self, let panel,
                  case .presented(let request) = self.requestState,
                  request.id == requestID else { return }
            let urls = response == .OK ? panel.urls : []
            self.requestState = .idle
            // AppKit can invoke completion before the sheet is offscreen. An
            // import error or unsaved-editor confirmation may need its own alert.
            panel.orderOut(nil)
            guard response == .OK, request.window?.isVisible == true, request.isCurrent() else { return }
            request.completion(urls)
        }
    }

    /// UTType filters include subtypes such as CSV and Markdown. The native
    /// delegate applies the same filename policy as the library and importer.
    /// It is created only when Import presents the panel.
    final class FileSelectionDelegate: NSObject, NSOpenSavePanelDelegate {
        var source: Source = .library

        func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
            guard url.isFileURL else { return false }
            // Inspect only directory/package metadata to keep folders browsable;
            // never read or parse file contents.
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            if values?.isDirectory == true {
                return values?.isPackage != true
            }
            return source.acceptsFile(url)
        }

        func panel(_ sender: Any, validate url: URL) throws {
            guard source.acceptsFile(url) else { throw UnsupportedFile(url: url) }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { throw UnsupportedFile(url: url) }
        }

        private struct UnsupportedFile: LocalizedError {
            let url: URL
            var errorDescription: String? {
                "\(url.lastPathComponent) is not supported for this import."
            }
        }
    }
}
