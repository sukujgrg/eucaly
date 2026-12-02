# State Machine Atlas

Concise ownership map of `eucaly` and `eucalyNetworkHelper` state machines. This
document names **authoritative owners, cross-domain invariants, and illegal
transitions**. Read the Swift source for exact enum cases rather than expecting
them to be mirrored in prose.

## Core Design Rules

- **Single writer, zero dual stored copies:** When an enum owns a lifecycle or
  mode, compatibility properties (`recoveryNotice`, `isEditable`, `isStarted`,
  `isBackgroundOpen`, `previewDocument`, `previewSource`, `pendingPreviewSource`,
  etc.) are computed projections over that single stored state—never synchronized
  duplicate stored properties.
- **Runtime state stays runtime-only:** Runtime phases (such as
  `WorkspaceProgramPhase`) are not `Codable` and never alter persisted document
  schemas or wire protocols.
- **Explicit retirement:** Controllers that can outlive logical ownership under
  AppKit/AX retention use explicit lifecycle/retirement states rather than
  sentinel `nil` closures or identity comparisons.

---

## Authoritative Owners & Illegal Transitions

### 1. Presentation Core (`eucaly/Output/`, `eucaly/Presentation*.swift`)

| Owner | File | Key Invariants & Illegal Transitions |
| --- | --- | --- |
| `OutputProfileStore.Mode` | `eucaly/Output/OutputProfileStore.swift` | Recovery mode rejects all `edit(_:)` calls (`false`) and preserves `originalData` across failed `recover()` attempts. Unchanged valid edits return `true` as a no-op so same-value monitor/display sync never looks like a failure. |
| `OutputWorkspaceProgram.phase` (`WorkspaceProgramPhase`) | `eucaly/Output/OutputWorkspace.swift`, `eucaly/Output/OutputCoordinator.swift` | Single authority for stopped, standby, background-only, and presenting (`live`, `hidden`, `cleared`) runtime state alongside `snapshot`. Passive refreshes (`passiveLocal` / preview updates) **must never** promote `.stopped`, `.standby`, or `.backgroundOnly` into `.presenting`. `clear()` only clears an already-presenting program; `hide()` preserves cleared state while clearing `snapshot.visible`; losing all running outputs demotes to `.stopped` and revokes ownership. |
| `ConfidenceStandbyController` | `eucaly/Output/OutputCoordinator.swift` | Owns native Confidence auto-standby eligibility, suppression, and coalesced scheduling. Standby never steals focus, starts program media, takes ownership, or publishes NDI/OMT. |
| `OutputCoordinator` native outputs & issues | `eucaly/Output/OutputCoordinator.swift` | Native windows and monitor targets are paired (`OpenNativeOutput`); workspace issues and reasons are paired (`WorkspaceIssue`). Monitor assignment and `displaysChanged()` refuse mutations while `profiles` is in recovery mode. |
| `PresentationFlowController.previewState` | `eucaly/PresentationFlowController.swift` | Single owner for Preview content and any in-flight load token. Removing a file from an in-flight multi-file preview (`[A, B]`) cancels the old token and threads surviving URLs (`[B]`) strictly to that workspace's controls—never rewriting `pendingPreviewSource` in place or disturbing peer workspaces. |
| `PresentationSession` output mirror & slide nav | `eucaly/PresentationWindowController.swift` | `applyOutputState(running:visible:)` updates backing storage directly without scheduling `passiveLocal`; equal-value assignments to `isPresenting`/`areSlidesVisible` are no-ops. Video Replay calls `outputCoordinator.refreshMedia()` explicitly rather than relying on equal-value `didSet`. Queued slide steps live in `PendingSlideNavigation`. |

### 2. Library & Editing (`eucaly/Library*.swift`, `eucaly/Lyrics*.swift`)

| Owner | File | Key Invariants & Illegal Transitions |
| --- | --- | --- |
| `LyricsEditorSession.State` | `eucaly/LyricsEditorSession.swift` | Single `.inactive` / `.editing(Document)` state mutated through one funnel that snapshots preview admission before and after every change so `previewAdmissionGeneration` never skips a transition while keystrokes remain unpublished. |
| `LyricsCleanupController` `Phase` & `ReviewViewState` | `eucaly/LyricsCleanupController.swift`, `eucaly/LyricsCleanupReviewViewController.swift` | Mismatch transitions clear prior `result`/`proposal` (disabling Apply and editing). Reset / `generatePreview` clears prior `result`/`proposal` immediately while generating (unlocking options and clearing stale manual-edit hints). Empty cleanup messages auto-collapse an expanded Notes panel before disabling disclosure. |
| `LibraryOutlineModelStore` `Epoch` & `GroupingState` | `eucaly/LibraryOutlineModelStore.swift` | Always advance `presentationRequestGeneration` **before** early-returning on a matching cached revision, preventing `A -> B -> A` switches from letting an in-flight `B` build overwrite `A`. |
| `LibraryImportPanelController` `PanelState` & `RequestState` | `eucaly/LibraryImportPanelController.swift` | Separates lazy `NSOpenPanel` preparation from active request/sheet ownership; only cancels the panel when transitioning out of `.presented`. |
| `LibraryTextSearchIndex.DatabaseState` & connection scope cache | `eucaly/LibraryTextSearchIndex.swift` | `cachedSearchScope` lives on `LibrarySearchDatabaseConnection` itself so SQLite `TEMP` table assumptions can never outlive a closed or quarantined connection. |

### 3. macOS Interface (`eucaly/eucalyApp.swift`, `eucaly/Sidebar*.swift`, Settings & Toolbar)

| Owner | File | Key Invariants & Illegal Transitions |
| --- | --- | --- |
| `AppDelegate.AppLifecycle` | `eucaly/eucalyApp.swift` | Tracks launch/restoration readiness (`LaunchProgress`) through `.launching` and `.confirmingTermination` so cancelled Quit never drops a one-shot restoration notification. Re-entrant `applicationShouldTerminate` returns `.terminateCancel` during confirmation and `.terminateLater` during cleanup—never double-confirming or spawning a second shutdown task. |
| `OutputWorkspaceWindowController` & `OutputWorkspaceControls` | `eucaly/Output/OutputWorkspaceWindowController.swift` | Explicit `CloseDisposition` (`.closeControls` vs `.preserveControls`) replaces host-identity inference; `SavedFocus` pairs weak responder/field-editor state so mismatched selections are unrepresentable. |
| `PresentationToolbarController.Lifecycle` | `eucaly/PresentationToolbar.swift` | Atomic `.active(Handlers)` → `.retired` transition disables validation, renders, actions, and retained Quick Controls callbacks once controls dispose. |
| `GeneralSettingsController.BookmarkCache` | `eucaly/GeneralSettingsController.swift` | Distinguishes `.empty` (unpresented/reset) from `.resolved(bookmark:accessURL:)`. Setting a library folder while unpresented resets to `.empty`; the restore-access warning only renders for an explicit failed resolution, never for `.empty`. |
| Destination, Profile & Network Settings Editors | `eucaly/Output/OutputDestinationEditor.swift`, `eucaly/Output/OutputProfileEditor.swift`, `eucaly/Output/Network/NetworkOutputSettingsEditor.swift` | Typed `ValidationProblem` and `SourceNameState` replace label-string matching; background bookmark resolution tasks cancel on profile change/teardown; `OutputSettingsFontChooser.cancel()` unconditionally clears its active session even if `NSFontManager.shared.target` moved elsewhere. |
| `SidebarViewController.Lifecycle` | `eucaly/SidebarViewController.swift` | All local optimistic configuration mutations flow through one helper that invalidates `appliedIdentity` so a reverted/unchanged upstream `update(_:)` always reconciles AppKit controls. |
| `SidebarOutlineController` & `ReusableSidebarNSOutlineView` | `eucaly/SidebarOutlineView.swift` | `PointerClickPhase` clears via `mouseDown(with:)` `defer`, `handleRowClick` (`activatesDefaultAction || clickCount != 2`), `keyDown`, and retirement, and never arms on disclosure/button subviews—preventing stale pointer vetoes from leaking into later activations. Nested depth counters guard selection sync and expansion mutations. |

### 4. Media Engine & Capture (`eucaly/Output/*Media*`, `eucaly/ScreenCapture*`, Thumbnails)

| Owner | File | Key Invariants & Illegal Transitions |
| --- | --- | --- |
| `OutputMediaRuntime` `ProgramState` & `BookmarkState` | `eucaly/Output/OutputMediaRuntime.swift` | Consolidates active program playback (`PlaybackPhase`: live, seeking, ended, failed) so playback failure mid-seek transitions directly to `.failed` and late seek completion cannot overwrite `.failed` with `.ended`. Idle retains no document revision; `deinit` invalidates observations. Background bookmark states (`resolving`, `deferred`, `resolved`, `unavailable`) live in one map. |
| `PlayerAssetAudioDecoder` `Status` & `Pipeline` | `eucaly/Output/PlayerProgramAudioSource.swift` | Lock-protected `Status` and queue-owned `Pipeline` stay separated by synchronization domain. `stop()` marks `.stopped` (`isPrepared == false`); `fail(_:)` dispatches async teardown to cancel the decode timer and release `AVAssetReader`/output. |
| `ScreenCaptureManager` idle teardown & frame-rate lane | `eucaly/ScreenCaptureManager.swift` | All teardown and failure paths (`stopCapture`, `stopAllCaptures`, `didStopWithError` including `fanout.removeAll()`, and `startCapture` failure) funnel through `reconcileIdleResources()`. Per-stream frame-rate updates use an explicit `State` machine. |
| `WindowCaptureSlideController.CaptureState` | `eucaly/WindowCaptureSlideView.swift` | Re-checks `Task.isCancelled` immediately after `startCapture` (tearing down if cancelled), ignores `CancellationError`, and exits its keepalive loop on failure. |
| `ThumbnailDisplayState` | `eucaly/ThumbnailDisplayState.swift`, `eucaly/ImageThumbnailView.swift`, `eucaly/PDFThumbnailView.swift`, `eucaly/VideoThumbnailView.swift` | Shared `.loading` / `.loaded(NSImage)` / `.failed` state clears stale pixels on failure, removes Video's double play-icon placeholder, bounds `.sourceChanged` retries, and **preserves `.loaded(image)` during debounced `requestSize` reloads** so resizing never flashes spinners. |
| `OutputMediaFrameBroker` & `NetworkProgramAudio` | `eucaly/Output/Network/Media/OutputMediaFrameBroker.swift`, `eucaly/Output/Network/Audio/NetworkProgramAudio.swift` | Typed `MediaSlot` (`.foreground`/`.background`), explicit `ClockState`, and `.stopped`/`.running(RunningSession)` audio session state. |

### 5. Network / NDI / OMT Transport (`eucaly/Output/Network/`, `eucalyNetworkHelper/`)

| Owner | File | Key Invariants & Illegal Transitions |
| --- | --- | --- |
| `NetworkOutputRouter.EntryPhase` | `eucaly/Output/Network/NetworkOutputRouter.swift` | Keeps entry lifecycle (`.starting`, `.live(connections:)`, `.retiring(failureReason:)`) synchronized with published `states[id]`, clears stale `statistics[id]` on retirement, and ignores `fail()` for absent entries. |
| `NetworkContentRoute.State` | `eucaly/Output/Network/Media/NetworkContentRoute.swift` | `invalidate()` is strictly terminal (`.invalidated`); subsequent `select(...)` calls can never re-admit an owner or make their epoch current. |
| `NetworkVideoFrameSource.State` | `eucaly/Output/Network/Media/NetworkSharedVideoFrames.swift` | `.stopped` is terminal (`markPreparationFailed` only applies in `.preparing`); preparation timeout (`preparationStartedAt`) is separate from playback stall tracking (`lastFrame`); `preparation` clears on completion. |
| `NetworkHelperService.Lifecycle` | `eucalyNetworkHelper/Core/NetworkHelperService.swift` | Separates `.awaitingAccepted`, `.preparing(peer:)`, `.ready(peer:)`, `.stopping(peer:)`, and `.awaitingShutdownAccepted(peer:)`. `.stop` is accepted cleanly during `.awaitingAccepted` and `.preparing`; `.render`/probe frames require `.ready` (never wedging `busy = true` on early render). |
| Helper GPU leases & renderers | `eucalyNetworkHelper/Rendering/GPUFrameLease.swift`, `eucalyNetworkHelper/Rendering/OffscreenMediaRenderer.swift`, `eucalyNetworkHelper/Rendering/OffscreenTextRenderer.swift` | `GPUFrameLease.Storage` eliminates force-unwrapped surfaces; explicit `OutputMode`/`AllocationMode` separates pooled exhaustion from unpooled allocation. |
| `NDIRuntime` & `OMTRuntime` | `eucalyNetworkHelper/Transports/NDI/NDIRuntime.swift`, `eucalyNetworkHelper/Transports/NDI/NDISDKBridge.c`, `eucalyNetworkHelper/Transports/OMT/OMTRuntime.swift`, `eucalyNetworkHelper/Transports/OMT/OMTSDKBridge.c` | Role/lifecycle `State` (`.loaded`, `.sender`, `.probe`, `.closed`) + C null guards prevent post-`close()` UAF and wrong-role NULL dereferences; `OMTRuntime` emits video diagnostics only after an actual video submission call. |

---

## Intentional Keep-As-Is Boundaries

Small, single-file local latches and standard AppKit/SwiftUI view guards stay
plain booleans/optionals rather than full state-machine enums to avoid ceremony:

- Local UI debounce/draft latches (`ContentView` volume debounce, `CurrentPaneContainerView` seek draft, `EditorPaneContainerView` draft token, `AppUpdateViewModel` startup latch).
- Self-contained helpers (`OutputConfidenceView` content mode, `OutputRetirementCleanup` retry, `ProjectionDisplayManager` observer coalescer, `ProjectionMonitorIdentifier` overlay, `PlainTextEditor` re-entrancy/dirty range).
- Low-level mailbox/worker primitives (`WindowCaptureSlideView` frame mailbox, `NetworkAudioInput` simple open/close, `NetworkMachMailbox.Reader`).
- Wire DTOs (`NetworkHelperPacket`, `NetworkMediaRenderRequest`) keep their existing `NetworkHelperWire.version` encoding.
