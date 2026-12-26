export type WorkspaceTarget = 'primary' | `slot:${number}` | string;

export type SlideMediaKindWire = 'lyrics' | 'video' | 'pdf' | 'image' | 'capturedWindow';

export type ProgramPhaseWire =
  | { state: 'stopped' }
  | { state: 'standby' }
  | { state: 'backgroundOnly' }
  | { state: 'live' }
  | { state: 'hidden' }
  | { state: 'cleared'; slidesVisible: boolean };

export interface CurrentDeckWire {
  isPrepared: boolean;
  slideCount: number;
  currentSlideIndex: number | null;
  currentSlideTitle: string | null;
  nextSlideTitle: string | null;
  currentSlideMediaKind: SlideMediaKindWire | null;
  deckFingerprint: string | null;
  matchesAcceptedProgram: boolean;
}

export type PreviewBlockReasonWire =
  | { code: 'controls_closed' }
  | { code: 'editor_preview_out_of_sync' }
  | { code: 'file_admission_blocked'; message: string }
  | { code: 'preview_unavailable' };

export type PreviewWire =
  | { state: 'loading'; selectedSlideIndex: number | null }
  | { state: 'failed'; message: string }
  | { state: 'idle' }
  | {
      state: 'ready';
      slideCount: number;
      selectedSlideIndex: number | null;
      deckFingerprint: string;
      notice: string | null;
    }
  | {
      state: 'blocked';
      reason: PreviewBlockReasonWire;
      slideCount: number;
      selectedSlideIndex: number | null;
      deckFingerprint: string;
      notice: string | null;
    };

export interface PlaylistItemWire {
  entryId: string;
  title: string;
  isAvailable: boolean;
}

export interface PlaylistWire {
  items: PlaylistItemWire[];
  cuedEntryId: string | null;
  pendingEntryId: string | null;
}

export type VideoPlaybackWire =
  | { state: 'stopped' }
  | { state: 'waiting' }
  | { state: 'seeking' }
  | { state: 'playing' }
  | { state: 'paused' }
  | { state: 'ended' }
  | { state: 'failed'; reason: string };

export type VideoWire =
  | { state: 'inactive' }
  | {
      state: 'active';
      playback: VideoPlaybackWire;
      userPaused: boolean;
      muted: boolean;
      looping: boolean;
      fill: boolean;
    };

export type BackgroundVisualWire =
  | { state: 'none' }
  | { state: 'profileOwned'; visible: boolean }
  | { state: 'sessionFallback'; visible: boolean };

export type BackgroundAudioPlaybackWire = 'stopped' | 'paused' | 'playing';

export type BackgroundAudioWire =
  | { state: 'none' }
  | {
      state: 'loaded';
      name: string;
      playback: BackgroundAudioPlaybackWire;
      looping: boolean;
      volume: number;
    };

export type OutputProfileKindWire = 'audience' | 'confidence' | 'lowerThird';

export type OutputReadinessWire =
  | 'closed'
  | 'ready'
  | 'starting'
  | 'stopping'
  | 'publishing'
  | 'sending'
  | 'displayMissing'
  | 'unavailable'
  | 'unsupported';

export type DestinationTransportWire =
  | { kind: 'native'; monitorName: string | null }
  | { kind: 'ndi'; sourceName: string }
  | { kind: 'omt'; sourceName: string };

export interface DestinationCapabilitiesWire {
  canStartNetwork: boolean;
  canOpenNative: boolean;
  canOpenConfidence: boolean;
  canClose: boolean;
}

export interface OutputDestinationWire {
  id: string;
  name: string;
  profileId: string;
  profileKind: OutputProfileKindWire | null;
  enabled: boolean;
  readiness: OutputReadinessWire;
  transport: DestinationTransportWire;
  capabilities: DestinationCapabilitiesWire;
}

export type IssueReasonWire =
  | 'presentation'
  | 'content_admission'
  | 'output_action'
  | 'background'
  | 'monitor_assignment'
  | 'disconnected'
  | 'transfer'
  | 'capture'
  | 'file_action'
  | 'appearance_edit'
  | 'background_audio_edit'
  | 'unaccepted_current'
  | 'network_failure'
  | 'network_performance';

export interface WorkspaceIssueWire {
  reason: IssueReasonWire;
  destinationId: string | null;
  message: string;
}

export interface WorkspaceCapabilitiesWire {
  canShow: boolean;
  canHide: boolean;
  canClear: boolean;
  canToggleSlides: boolean;
  canStop: boolean;
  canNextSlide: boolean;
  canPreviousSlide: boolean;
  canLoadPreview: boolean;
  canToggleVideoPlayback: boolean;
  canToggleBackgroundVisual: boolean;
  canClearBackgroundVisual: boolean;
  canToggleBackgroundAudio: boolean;
  canStopBackgroundAudio: boolean;
  canClearBackgroundAudio: boolean;
  canClearAllLayers: boolean;
  canDismissIssue: boolean;
  canCuePlaylist: boolean;
}

export interface WorkspaceWireSnapshot {
  workspaceId: string;
  name: string;
  badge: string;
  monitorAudioLocally: boolean;
  programPhase: ProgramPhaseWire;
  currentDeck: CurrentDeckWire;
  preview: PreviewWire;
  playlist: PlaylistWire;
  video: VideoWire;
  backgroundVisual: BackgroundVisualWire;
  backgroundAudio: BackgroundAudioWire;
  outputs: OutputDestinationWire[];
  issues: WorkspaceIssueWire[];
  isBlankOnNetworkOutput: boolean;
  capabilities: WorkspaceCapabilitiesWire;
}

export interface GlobalCapabilitiesWire {
  canStopAllOutputs: boolean;
}

export interface ControlPlaneWireSnapshot {
  apiVersion: 1;
  serverInstanceId: string;
  revision: number;
  isInRecoveryMode: boolean;
  recoveryNotice: string | null;
  globalBackgroundAudioDestinationId: string | null;
  isAnyOutputRunning: boolean;
  capabilities: GlobalCapabilitiesWire;
  workspaces: WorkspaceWireSnapshot[];
}

export interface WorkspacePlaybackProgressWire {
  workspaceId: string;
  videoCurrentSeconds: number;
  videoDurationSeconds: number;
  backgroundAudioCurrentSeconds: number;
  backgroundAudioDurationSeconds: number;
}

export interface SlideSummaryWire {
  index: number;
  title: string;
  mediaKind: SlideMediaKindWire;
}

export interface WorkspaceSlidesWire {
  workspaceId: string;
  revision: number;
  current: SlideSummaryWire[];
  currentTruncated: boolean;
  preview: SlideSummaryWire[];
  previewTruncated: boolean;
}

export interface HealthWire {
  apiVersion: 1;
  appVersion: string;
  serverInstanceId: string;
  authRequired: boolean;
}

// 39 Canonical Commands (resolved outbound form)
export type ControlPlaneCanonicalCommand =
  | { action: 'show'; workspaceId: string }
  | { action: 'startNetworkOutput'; destinationId: string }
  | { action: 'stop'; workspaceId: string }
  | { action: 'stopAllOutputs' }
  | { action: 'hide'; workspaceId: string }
  | { action: 'clear'; workspaceId: string }
  | { action: 'toggleSlides'; workspaceId: string }
  | { action: 'nextSlide'; workspaceId: string }
  | { action: 'previousSlide'; workspaceId: string }
  | { action: 'selectSlide'; workspaceId: string; index: number }
  | { action: 'loadPreview'; workspaceId: string }
  | { action: 'previewPlaylistEntry'; workspaceId: string; entryId: string }
  | { action: 'selectPreviewSlide'; workspaceId: string; index: number }
  | { action: 'toggleVideoPlayback'; workspaceId: string }
  | { action: 'playVideo'; workspaceId: string }
  | { action: 'pauseVideo'; workspaceId: string }
  | { action: 'seekVideo'; workspaceId: string; seconds: number }
  | { action: 'setVideoMuted'; workspaceId: string; muted: boolean }
  | { action: 'setVideoLooping'; workspaceId: string; looping: boolean }
  | { action: 'setVideoFillMode'; workspaceId: string; fill: boolean }
  | { action: 'toggleBackgroundVisual'; workspaceId: string }
  | { action: 'setBackgroundVisualVisible'; workspaceId: string; visible: boolean }
  | { action: 'clearBackgroundVisual'; workspaceId: string }
  | { action: 'toggleBackgroundAudio'; workspaceId: string }
  | { action: 'playBackgroundAudio'; workspaceId: string }
  | { action: 'pauseBackgroundAudio'; workspaceId: string }
  | { action: 'stopBackgroundAudio'; workspaceId: string }
  | { action: 'setBackgroundAudioLooping'; workspaceId: string; looping: boolean }
  | { action: 'seekBackgroundAudio'; workspaceId: string; seconds: number }
  | { action: 'setBackgroundAudioVolume'; workspaceId: string; volume: number }
  | { action: 'clearBackgroundAudio'; workspaceId: string }
  | { action: 'clearAllLayers'; workspaceId: string }
  | { action: 'setMonitorAudioLocally'; workspaceId: string; enabled: boolean }
  | { action: 'setGlobalBackgroundAudioDestination'; destinationId: string | null }
  | { action: 'openNativeOutput'; destinationId: string }
  | { action: 'openConfidence'; destinationId: string }
  | { action: 'closeOutput'; destinationId: string }
  | { action: 'moveOutput'; destinationId: string; toWorkspaceId: string }
  | { action: 'dismissIssue'; workspaceId: string };

// 39 Canonical + 10 Sugar inbound requests
export type ControlPlaneCommandRequest =
  | { action: 'show'; workspace: WorkspaceTarget }
  | { action: 'startNetworkOutput'; destinationId: string }
  | { action: 'stop'; workspace: WorkspaceTarget }
  | { action: 'stopAllOutputs' }
  | { action: 'hide'; workspace: WorkspaceTarget }
  | { action: 'clear'; workspace: WorkspaceTarget }
  | { action: 'toggleSlides'; workspace: WorkspaceTarget }
  | { action: 'nextSlide'; workspace: WorkspaceTarget }
  | { action: 'previousSlide'; workspace: WorkspaceTarget }
  | { action: 'selectSlide'; workspace: WorkspaceTarget; index: number }
  | { action: 'loadPreview'; workspace: WorkspaceTarget }
  | { action: 'previewPlaylistEntry'; workspace: WorkspaceTarget; entryId: string }
  | { action: 'selectPreviewSlide'; workspace: WorkspaceTarget; index: number }
  | { action: 'toggleVideoPlayback'; workspace: WorkspaceTarget }
  | { action: 'playVideo'; workspace: WorkspaceTarget }
  | { action: 'pauseVideo'; workspace: WorkspaceTarget }
  | { action: 'seekVideo'; workspace: WorkspaceTarget; seconds: number }
  | { action: 'setVideoMuted'; workspace: WorkspaceTarget; muted: boolean }
  | { action: 'setVideoLooping'; workspace: WorkspaceTarget; looping: boolean }
  | { action: 'setVideoFillMode'; workspace: WorkspaceTarget; fill: boolean }
  | { action: 'toggleBackgroundVisual'; workspace: WorkspaceTarget }
  | { action: 'setBackgroundVisualVisible'; workspace: WorkspaceTarget; visible: boolean }
  | { action: 'clearBackgroundVisual'; workspace: WorkspaceTarget }
  | { action: 'toggleBackgroundAudio'; workspace: WorkspaceTarget }
  | { action: 'playBackgroundAudio'; workspace: WorkspaceTarget }
  | { action: 'pauseBackgroundAudio'; workspace: WorkspaceTarget }
  | { action: 'stopBackgroundAudio'; workspace: WorkspaceTarget }
  | { action: 'setBackgroundAudioLooping'; workspace: WorkspaceTarget; looping: boolean }
  | { action: 'seekBackgroundAudio'; workspace: WorkspaceTarget; seconds: number }
  | { action: 'setBackgroundAudioVolume'; workspace: WorkspaceTarget; volume: number }
  | { action: 'clearBackgroundAudio'; workspace: WorkspaceTarget }
  | { action: 'clearAllLayers'; workspace: WorkspaceTarget }
  | { action: 'setMonitorAudioLocally'; workspace: WorkspaceTarget; enabled: boolean }
  | { action: 'setGlobalBackgroundAudioDestination'; destinationId: string | null }
  | { action: 'openNativeOutput'; destinationId: string }
  | { action: 'openConfidence'; destinationId: string }
  | { action: 'closeOutput'; destinationId: string }
  | { action: 'moveOutput'; destinationId: string; toWorkspace: WorkspaceTarget }
  | { action: 'dismissIssue'; workspace: WorkspaceTarget }
  // 10 Sugar commands
  | { action: 'adjustBackgroundAudioVolume'; workspace: WorkspaceTarget; delta: number }
  | { action: 'stepVideoSeek'; workspace: WorkspaceTarget; deltaSeconds: number }
  | { action: 'stepBackgroundAudioSeek'; workspace: WorkspaceTarget; deltaSeconds: number }
  | { action: 'stepPreviewSlide'; workspace: WorkspaceTarget; delta: number }
  | { action: 'stepPlaylistEntry'; workspace: WorkspaceTarget; delta: number }
  | { action: 'toggleVideoMute'; workspace: WorkspaceTarget }
  | { action: 'toggleVideoLoop'; workspace: WorkspaceTarget }
  | { action: 'toggleVideoFill'; workspace: WorkspaceTarget }
  | { action: 'toggleBackgroundAudioLoop'; workspace: WorkspaceTarget }
  | { action: 'toggleMonitorAudioLocally'; workspace: WorkspaceTarget };

// 21 Closed Typed Rejections
export type ControlPlaneWireRejection =
  | { code: 'unknown_command'; action: string }
  | { code: 'invalid_argument'; message: string }
  | { code: 'unknown_workspace'; workspaceTarget: string }
  | { code: 'unknown_destination'; destinationId: string }
  | { code: 'appearance_edit_rejected'; message: string }
  | { code: 'operation_failed'; message: string }
  | { code: 'idempotency_key_conflict' }
  | { code: 'recovery_mode_active' }
  | { code: 'empty_current' }
  | { code: 'not_presenting' }
  | { code: 'not_video_slide' }
  | { code: 'no_background_visual' }
  | { code: 'no_background_audio' }
  | { code: 'no_running_outputs' }
  | { code: 'destination_type_mismatch' }
  | { code: 'destination_disabled' }
  | { code: 'destination_stopping' }
  | { code: 'controls_closed' }
  | { code: 'editor_preview_out_of_sync' }
  | { code: 'editor_has_unsaved_changes' }
  | { code: 'preview_unavailable' };

export type CommandResponse =
  | {
      ok: true;
      revision: number;
      resolvedCommand: ControlPlaneCanonicalCommand;
      snapshot: ControlPlaneWireSnapshot;
    }
  | { ok: false; rejection: ControlPlaneWireRejection };

export type PreflightResponse =
  | { ok: true; resolvedCommand: ControlPlaneCanonicalCommand }
  | { ok: false; rejection: ControlPlaneWireRejection };

export type ControlWSServerErrorCode = 'unauthorized' | 'invalid_frame' | 'backpressure_exceeded';

export type ControlWSServerFrame =
  | {
      type: 'hello';
      apiVersion: 1;
      appVersion: string;
      serverInstanceId: string;
      authenticated: boolean;
    }
  | { type: 'snapshot'; snapshot: ControlPlaneWireSnapshot }
  | { type: 'progress'; progress: WorkspacePlaybackProgressWire }
  | {
      type: 'commandResult';
      requestId: string;
      ok: true;
      revision: number;
      resolvedCommand: ControlPlaneCanonicalCommand;
      snapshot: ControlPlaneWireSnapshot;
    }
  | {
      type: 'commandResult';
      requestId: string;
      ok: false;
      rejection: ControlPlaneWireRejection;
    }
  | {
      type: 'preflightResult';
      requestId: string;
      ok: true;
      resolvedCommand: ControlPlaneCanonicalCommand;
    }
  | {
      type: 'preflightResult';
      requestId: string;
      ok: false;
      rejection: ControlPlaneWireRejection;
    }
  | { type: 'error'; code: ControlWSServerErrorCode; message: string };

export type EucalyClientState =
  | { status: 'disconnected' }
  | { status: 'connecting' }
  | { status: 'authenticating' }
  | {
      status: 'ready';
      serverInstanceId: string;
      appVersion: string;
      snapshot: ControlPlaneWireSnapshot | null;
    }
  | { status: 'reconnecting'; attempt: number; lastError?: string }
  | { status: 'auth_failed'; message: string };
