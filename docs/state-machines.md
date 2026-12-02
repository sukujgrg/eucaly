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

### 1. Presentation Core (`eucaly/Output/`, `eucaly/Presentation*.swift`, `eucaly/Projection*.swift`)

| Owner | File | Key Invariants & Illegal Transitions |
| --- | --- | --- |
| `WorkspaceControlPlane` | `eucaly/Output/WorkspaceControlPlane.swift`, `eucaly/Models.swift` | UUID-addressed, `Codable`/`Sendable` control plane owned by `OutputWorkspaceWindows` and shared by menus/shortcuts (`AppMenuController`, `WorkspacePresentationCommand`), toolbar `Show/Hide Slides` (`PresentationToolbarController`), `Load to Current` (`ContentView`), and future remote adapters. Discrete `ControlPlaneSnapshot` excludes 4 Hz ticking progress (queried separately via `playbackProgress` / opt-in 1 Hz stream). Snapshotting/subscribing to a never-opened workspace **never** instantiates `PresentationSession` or opens Confidence standby; remote slide/playback commands targeting a never-opened workspace return `.rejected(.emptyCurrent)`. `Show`, `Start`, `Stop`, `Hide`, and `Clear` remain strictly distinct; `.loadPreviewToCurrent` follows Preview Option A (parked retained controls remain open for Option A while closed controls return `.controlsClosed`; `.editorPreviewOutOfSync` applies only when the active lyrics editor is the preview source). `Slide.mediaKind` is the canonical 5-way classifier. |
| `OutputProfileStore.Mode` | `eucaly/Output/OutputProfileStore.swift` | Recovery mode rejects all `edit(_:)` calls (`false`) and preserves `originalData` across failed `recover()` attempts. Unchanged valid edits return `true` as a no-op so same-value monitor/display sync never looks like a failure. |
| `OutputWorkspaceProgram.phase` (`WorkspaceProgramPhase`) | `eucaly/Output/OutputWorkspace.swift`, `eucaly/Output/OutputCoordinator.swift` | Single authority for stopped, standby, background-only, and presenting (`live`, `hidden`, `cleared`) runtime state alongside `snapshot`. Passive refreshes (`passiveLocal` / preview updates) **must never** promote `.stopped`, `.standby`, or `.backgroundOnly` into `.presenting`. `clear()` only clears an already-presenting program; `hide()` preserves cleared state while clearing `snapshot.visible`; losing all running outputs demotes to `.stopped` and revokes ownership. |
| `ConfidenceStandbyController` & `FileRemovalFence` | `eucaly/Output/OutputCoordinator.swift` | `ConfidenceStandbyController` owns native Confidence auto-standby eligibility, suppression, and coalesced scheduling; standby never steals focus, starts program media, takes ownership, or publishes NDI/OMT. `FileRemovalFence` pairs active removal reservations with weak acquisition tickets. Native windows/targets (`OpenNativeOutput`) and workspace issues (`WorkspaceIssue`) stay paired; monitor assignment and `displaysChanged()` refuse mutations in recovery mode. |
| `PresentationFlowController.previewState` | `eucaly/PresentationFlowController.swift` | Single owner for Preview content and any in-flight load token. Removing a file from an in-flight multi-file preview (`[A, B]`) cancels the old token and threads surviving URLs (`[B]`) strictly to that workspace's controls—never rewriting `pendingPreviewSource` in place or disturbing peer workspaces. |
| `PresentationSession` (`CurrentDeckState`, `BackgroundAudioSlot`, `OutputPresentationState`) | `eucaly/PresentationWindowController.swift` | `CurrentDeckState` consolidates deck document/revision/slides; `BackgroundAudioSlot` owns player/observers and pauses in `deinit`. `OutputPresentationState` (`.stopped` / `.presenting(slidesVisible:)`) ignores `areSlidesVisible` writes while stopped; `applyOutputState` updates backing state without scheduling `passiveLocal`. Synchronous `stepCurrentSlide` / `selectCurrentSlide` call `cancelPendingProjection()` and advance `outputActionClock.next()`. Video Replay calls `outputCoordinator.refreshMedia()` explicitly. Queued slide steps live in `PendingSlideNavigation`. |
| `OutputDestinationConfiguration` & `ProjectionMonitorTarget.IdentityKind` | `eucaly/Output/OutputModels.swift`, `eucaly/ProjectionDisplayManager.swift` | `networkSettings` and `monitor` setters never cross-convert monitor and network destination kinds (preserving v9 wire compatibility). `IdentityKind` parses durable UUID vs runtime/legacy/unreadable monitor identities without altering `Codable` wire format. |

### 2. Library & Editing (`eucaly/Library*.swift`, `eucaly/Lyrics*.swift`, `eucaly/PlaylistStore.swift`, `eucaly/CacheManager.swift`)

| Owner | File | Key Invariants & Illegal Transitions |
| --- | --- | --- |
| `LyricsEditorSession.State` | `eucaly/LyricsEditorSession.swift` | Single `.inactive` / `.editing(Document)` state mutated through one funnel that snapshots preview admission before and after every change so `previewAdmissionGeneration` never skips a transition while keystrokes remain unpublished. |
| `LyricsCleanupController` `Phase` & `ReviewViewState` | `eucaly/LyricsCleanupController.swift`, `eucaly/LyricsCleanupReviewViewController.swift` | Mismatch transitions clear prior `result`/`proposal` (disabling Apply and editing). Reset / `generatePreview` clears prior `result`/`proposal` immediately while generating (unlocking options and clearing stale manual-edit hints). Empty cleanup messages auto-collapse an expanded Notes panel before disabling disclosure. |
| `LibraryOutlineModelStore` `Epoch` & `GroupingState` | `eucaly/LibraryOutlineModelStore.swift` | Always advance `presentationRequestGeneration` **before** early-returning on a matching cached revision, preventing `A -> B -> A` switches from letting an in-flight `B` build overwrite `A`. |
| `LibraryImportPanelController` `PanelState` & `RequestState` | `eucaly/LibraryImportPanelController.swift` | Separates lazy `NSOpenPanel` preparation from active request/sheet ownership; only cancels the panel when transitioning out of `.presented`. |
| `LibraryFileTrashController.Phase` | `eucaly/LibraryFileTrashController.swift` | Pairs modal alert + continuation / active reservation so cancellation or duplicate replies resume `CheckedContinuation` at most once and always release reservations. |
| `LibraryInventoryStore.RootEntry` & `LibrarySearchModel.SearchState` | `eucaly/LibraryInventoryStore.swift`, `eucaly/LibrarySearchModel.swift` | Per-root inventory snapshots and generation-checked in-flight refreshes live in one `[URL: RootEntry]` map. `LibrarySearchModel` pairs `Scope` and `SearchState` while preserving debounce/generation fencing and `SEARCH.md` semantics. |
| `PlaylistStore.RootLocation` & `CacheManager` maintenance tasks | `eucaly/PlaylistStore.swift`, `eucaly/CacheManager.swift` | `PlaylistStore` cancels pending missing-file coalescing tasks on reload/republish and `deinit`. `CacheManager` uses token-checked `defer` cleanup so finished older maintenance tasks cannot clear newer replacement handles. |
| `LibraryTextSearchIndex.DatabaseState` & connection scope cache | `eucaly/LibraryTextSearchIndex.swift` | `cachedSearchScope` lives on `LibrarySearchDatabaseConnection` itself so SQLite `TEMP` table assumptions can never outlive a closed or quarantined connection. |

### 3. macOS Interface (`eucaly/eucalyApp.swift`, `eucaly/ContentView.swift`, `eucaly/Sidebar*.swift`, Settings & Toolbar)

| Owner | File | Key Invariants & Illegal Transitions |
| --- | --- | --- |
| Shared `SavedWindowFocus` & RAII `SecurityScopedAccess` | `eucaly/SavedWindowFocus.swift`, `eucaly/SecurityScopedAccess.swift` | `SavedWindowFocus` stores weak responder/field-editor focus shared by `OutputWorkspaceControls` and `LibrarySearchField`. `SecurityScopedAccess` guarantees at-most-once `stopAccessingSecurityScopedResource()` across `release()` and `deinit` (never stopping when `start` failed), shared by `GeneralSettingsController` and `ContentView`. |
| `AppDelegate.AppLifecycle` & menu command delegation | `eucaly/eucalyApp.swift`, `eucaly/AppMenuController.swift`, `eucaly/WorkspacePresentationCommand.swift` | `AppLifecycle` tracks `LaunchProgress` across `.launching` and `.confirmingTermination` so cancelled Quit never drops one-shot restoration, and rejects/coalesces re-entrant termination. Key-window/sheet/modal resolution stays in `WorkspacePresentationCommand` / `AppMenuController`, delegating validated workspace actions to `WorkspaceControlPlane`. |
| `OutputWorkspaceWindowController` & `OutputQuickControlsController` | `eucaly/Output/OutputWorkspaceWindowController.swift`, `eucaly/Output/OutputQuickControls.swift` | Explicit `CloseDisposition` (`.closeControls` vs `.preserveControls`) replaces host-identity inference; `OutputQuickControlsController` uses explicit `WeakMount` + `.parked` / `.mounted` / `.retired` mounting state. |
| `PresentationToolbarController.Lifecycle` | `eucaly/PresentationToolbar.swift` | Atomic `.active(Handlers)` → `.retired` transition disables validation, renders, actions, and retained Quick Controls callbacks once controls dispose. |
| `LibrarySearchPaletteController.PaletteLifecycle` | `eucaly/LibrarySearchPaletteController.swift`, `eucaly/LibrarySearchField.swift` | Unifies prepared, presented, and retired palette sessions alongside `SavedWindowFocus` and `SearchLifecycle`. |
| `ContentView` (`ImportState`, `WorkspaceSidebarSelection`, `LibraryProjectionState`) | `eucaly/ContentView.swift`, `eucaly/SidebarSelectionChange.swift` | `WorkspaceSidebarSelection` enforces single-section selection while preserving passive-removal highlights; `ImportState` + `ImportIntentSnapshot` fences stale imports; `LibraryProjectionState` manages root security-scoped access via RAII `SecurityScopedAccess`. |
| Settings Tabs & Editors | `eucaly/GeneralSettingsController.swift`, `eucaly/Output/Manage*Controller.swift`, `eucaly/Output/*Editor.swift` | `ManageOutputsController`, `ManageProfilesController`, and `ManageWorkspacesController` share unified `PresentationMode` + `MountedDetail`. `GeneralSettingsController.BookmarkCache` distinguishes `.empty` from failed resolution. Destination/profile/network editors use typed `ValidationProblem`, `SourceNameState`, cancellable background resolution, and unconditional `OutputSettingsFontChooser.cancel()` cleanup. |
| `SidebarViewController.Lifecycle` & `SidebarOutlineView` | `eucaly/SidebarViewController.swift`, `eucaly/SidebarOutlineView.swift` | Local optimistic mutations invalidate `appliedIdentity` so reverted upstream `update(_:)` always reconciles AppKit controls. `PointerClickPhase` clears via `mouseDown` `defer`, `handleRowClick`, `keyDown`, and retirement, and skips disclosure/button hits; nested depth counters guard selection sync and expansion mutations. |

### 4. Media Engine & Capture (`eucaly/Output/*Media*`, `eucaly/Output/ProgramAudio*`, `eucaly/ScreenCapture*`, Thumbnails)

| Owner | File | Key Invariants & Illegal Transitions |
| --- | --- | --- |
| Shared `OneShotCompletion<Value>` & `PDFThumbnailCoordinator` | `eucaly/OneShotCompletion.swift`, `eucaly/ProjectionImageLoader.swift`, `eucaly/PDFThumbnailCoordinator.swift` | Thread-safe single-delivery completion primitive shared by image and PDF render operations. `PDFThumbnailCoordinator` ref-counts coalesced waiters under `withTaskCancellationHandler`, cancelling the underlying operation only when the last waiter cancels. |
| `OutputMediaRuntime` `ProgramState` & `BookmarkState` | `eucaly/Output/OutputMediaRuntime.swift` | Consolidates active program playback (`PlaybackPhase`: live, seeking, ended, failed) so playback failure mid-seek transitions directly to `.failed` and late seek completion cannot overwrite `.failed` with `.ended`. Idle retains no document revision; `deinit` invalidates observations. Background bookmark states (`resolving`, `deferred`, `resolved`, `unavailable`) live in one map. |
| `ProgramAudioBus` (`Lifecycle`, `Delivery`, `SourceState`) | `eucaly/Output/ProgramAudioBus.swift` | Explicit `Lifecycle` (`.idle`, `.running`, `.stopped`) and `Delivery` (`.mixed`, `.stems`) reject post-`stop()` mutations and cancel timers in `deinit`. All 6 per-source maps live in `[UUID: SourceState]` for atomic teardown. |
| `PlayerAssetAudioDecoder` & `SharedPlayerProgramAudio` | `eucaly/Output/PlayerProgramAudioSource.swift` | `PlayerAssetAudioDecoder` separates lock-protected `Status` from queue-owned `Pipeline` (`stop()` clears `isPrepared`; `fail(_:)` cancels the 50 Hz timer and tears down reader/output). `SharedPlayerProgramAudio` uses `Phase`, and `PlayerProgramAudioSource` uses an explicit `Lease` that releases unstopped handles in `deinit`. |
| `ScreenCaptureManager` idle teardown & frame-rate lane | `eucaly/ScreenCaptureManager.swift` | All teardown and failure paths (`stopCapture` via `defer`, `stopAllCaptures`, `didStopWithError` including `fanout.removeAll()`, and `startCapture` failure) funnel through `reconcileIdleResources()`. Cancelled availability monitor sleeps exit before pruning. Per-stream frame-rate updates use an explicit `State` machine. |
| `WindowCaptureSlideController.CaptureState` & `ImageSlideView` | `eucaly/WindowCaptureSlideView.swift`, `eucaly/ImageSlideView.swift` | `WindowCaptureSlideController` checks `Task.isCancelled` immediately after `startCapture`, ignores `CancellationError`, exits on failure without spinning keepalive, and awaits uncancelled teardown before returning. `ProjectionImagePresentation` uses a 3-case `State` enum. |
| `ThumbnailDisplayState` | `eucaly/ThumbnailDisplayState.swift`, `eucaly/ImageThumbnailView.swift`, `eucaly/PDFThumbnailView.swift`, `eucaly/VideoThumbnailView.swift` | Shared `.loading` / `.loaded(NSImage)` / `.failed` state clears stale pixels on failure, removes Video's double play-icon placeholder, bounds `.sourceChanged` retries, and **preserves `.loaded(image)` during debounced `requestSize` reloads** so resizing never flashes spinners. |
| `OutputMediaFrameBroker` & `NetworkProgramAudio` | `eucaly/Output/Network/Media/OutputMediaFrameBroker.swift`, `eucaly/Output/Network/Audio/NetworkProgramAudio.swift` | Typed `MediaSlot` (`.foreground`/`.background`), explicit `ClockState`, and `.stopped`/`.running(RunningSession)` audio session state. |

### 5. Network / NDI / OMT Transport (`eucaly/Output/Network/`, `eucalyNetworkHelper/`)

| Owner | File | Key Invariants & Illegal Transitions |
| --- | --- | --- |
| `NetworkHelperSupervisor` (`LifecyclePhase`, `FenceState`) & `withInheritedMachPort` | `eucaly/Output/Network/IPC/NetworkHelperSupervisor.swift`, `eucaly/Output/Network/IPC/NetworkMachMailbox.swift`, `eucaly/Output/Network/IPC/NetworkMachBridge.c` | Preserves `.unrouted` → `.route(contentEpoch: 0)` and pre-`start()` `admittedContentEpoch`, and resets `readyState`/`audioOverflow` on retirement. `withInheritedMachPort(_:_:)` guarantees balanced `eucaly_mach_inherit_begin`/`end` via `defer` without async suspension across the C mutex. |
| `NetworkSubmissionWorker` (`VideoPacingClock`, `VideoTickScheduler`, `LockedState.Phase`, `DebugFault`) | `eucalyNetworkHelper/Core/NetworkSubmissionWorker.swift` | Separates lock-protected lifecycle/fence state from SDK-video-queue pacing while preserving the zero-hop inline audio hot path, bounded SDK buffer leases, and non-blocking Stop/fence isolation. |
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
