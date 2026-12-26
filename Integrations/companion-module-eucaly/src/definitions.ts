import type {
  CompanionActionDefinitions,
  CompanionFeedbackDefinitions,
  CompanionInputFieldDropdown,
  CompanionVariableDefinitions,
  CompanionVariableValues,
  DropdownChoice,
} from '@companion-module/base';
import type {
  ControlPlaneCommandRequest,
  ControlPlaneWireSnapshot,
  OutputDestinationWire,
  WorkspaceCapabilitiesWire,
  WorkspacePlaybackProgressWire,
  WorkspaceTarget,
  WorkspaceWireSnapshot,
} from '@eucaly/control-client';
import { ButtonPalette, formatDurationSeconds } from './palette.js';

export interface EucalyCommandDispatcher {
  sendCommand(command: ControlPlaneCommandRequest): Promise<void>;
  getSnapshot(): ControlPlaneWireSnapshot | null;
}

export function findWorkspace(
  snapshot: ControlPlaneWireSnapshot | null,
  target: string
): WorkspaceWireSnapshot | undefined {
  if (!snapshot) return undefined;
  if (target === 'primary') {
    return snapshot.workspaces.find((w) => w.workspaceId.toUpperCase() === '00000000-0000-4000-8000-000000000100');
  }
  if (target.startsWith('slot:')) {
    const idx = Number(target.slice(5)) - 1;
    if (Number.isInteger(idx) && idx >= 0 && idx < snapshot.workspaces.length) {
      return snapshot.workspaces[idx];
    }
    return undefined;
  }
  return snapshot.workspaces.find((w) => w.workspaceId.toLowerCase() === target.toLowerCase());
}

export function findDestination(
  snapshot: ControlPlaneWireSnapshot | null,
  destinationId: string
): OutputDestinationWire | undefined {
  if (!snapshot || !destinationId) return undefined;
  const needle = destinationId.toLowerCase();
  for (const ws of snapshot.workspaces) {
    const found = ws.outputs.find((d) => d.id.toLowerCase() === needle);
    if (found) return found;
  }
  return undefined;
}

export function workspaceChoices(snapshot: ControlPlaneWireSnapshot | null): DropdownChoice<string>[] {
  const primary = findWorkspace(snapshot, 'primary');
  const choices: DropdownChoice<string>[] = [
    { id: 'primary', label: primary ? `Primary (${primary.name})` : 'Primary' },
  ];
  for (const [idx, ws] of (snapshot?.workspaces ?? []).entries()) {
    choices.push({
      id: ws.workspaceId,
      label: `${ws.name} (Slot ${idx + 1})`,
    });
  }
  return choices;
}

export function destinationChoices(snapshot: ControlPlaneWireSnapshot | null): DropdownChoice<string>[] {
  const choices: DropdownChoice<string>[] = [];
  for (const ws of snapshot?.workspaces ?? []) {
    for (const dest of ws.outputs) {
      const transportTag = dest.transport.kind.toUpperCase();
      choices.push({
        id: dest.id,
        label: `${ws.name} — ${dest.name} (${transportTag})`,
      });
    }
  }
  if (choices.length === 0) {
    choices.push({ id: '', label: 'No outputs discovered' });
  }
  return choices;
}

export function playlistEntryChoices(snapshot: ControlPlaneWireSnapshot | null): DropdownChoice<string>[] {
  const choices: DropdownChoice<string>[] = [];
  for (const ws of snapshot?.workspaces ?? []) {
    for (const item of ws.playlist.items) {
      choices.push({
        id: item.entryId,
        label: `${ws.name} — ${item.title}`,
      });
    }
  }
  if (choices.length === 0) {
    choices.push({ id: '', label: 'No playlist entries' });
  }
  return choices;
}

function makeWorkspaceOption(snapshot: ControlPlaneWireSnapshot | null): CompanionInputFieldDropdown<'workspace', string> {
  return {
    type: 'dropdown',
    id: 'workspace',
    label: 'Workspace',
    choices: workspaceChoices(snapshot),
    default: 'primary',
    allowCustom: true,
    tooltip: 'Choose a discovered workspace, or enter primary, slot:1..32, or a workspace UUID.',
  };
}

function makeDestinationOption(
  snapshot: ControlPlaneWireSnapshot | null
): CompanionInputFieldDropdown<'destinationId', string> {
  const choices = destinationChoices(snapshot);
  return {
    type: 'dropdown',
    id: 'destinationId',
    label: 'Output Destination',
    choices,
    default: choices[0]?.id ?? '',
    allowCustom: true,
    tooltip: 'Choose a discovered output destination or enter its UUID.',
  };
}

export function buildActions(
  dispatcher: EucalyCommandDispatcher,
  snapshot: ControlPlaneWireSnapshot | null = null
): CompanionActionDefinitions {
  const workspaceOption = makeWorkspaceOption(snapshot);
  const destinationOption = makeDestinationOption(snapshot);
  const entryChoices = playlistEntryChoices(snapshot);
  const ws = (opts: Record<string, unknown>): WorkspaceTarget => String(opts.workspace || 'primary');

  return {
    // Program lifecycle
    show: {
      name: 'Show Slides',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'show', workspace: ws(ev.options) }),
    },
    hide: {
      name: 'Hide Slides',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'hide', workspace: ws(ev.options) }),
    },
    clear: {
      name: 'Clear Slides',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'clear', workspace: ws(ev.options) }),
    },
    toggleSlides: {
      name: 'Toggle Slides',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'toggleSlides', workspace: ws(ev.options) }),
    },
    stop: {
      name: 'Stop Workspace Outputs',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'stop', workspace: ws(ev.options) }),
    },
    stopAllOutputs: {
      name: 'Stop All Outputs',
      options: [],
      callback: async () => dispatcher.sendCommand({ action: 'stopAllOutputs' }),
    },
    clearAllLayers: {
      name: 'Clear All Layers',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'clearAllLayers', workspace: ws(ev.options) }),
    },
    dismissIssue: {
      name: 'Dismiss Workspace Issue',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'dismissIssue', workspace: ws(ev.options) }),
    },

    // Slides & Preview
    nextSlide: {
      name: 'Next Slide',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'nextSlide', workspace: ws(ev.options) }),
    },
    previousSlide: {
      name: 'Previous Slide',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'previousSlide', workspace: ws(ev.options) }),
    },
    selectSlide: {
      name: 'Select Slide (0-based index)',
      options: [
        workspaceOption,
        { type: 'number', id: 'index', label: 'Slide Index', default: 0, min: 0, max: 500 },
      ],
      callback: async (ev) =>
        dispatcher.sendCommand({
          action: 'selectSlide',
          workspace: ws(ev.options),
          index: Number(ev.options.index ?? 0),
        }),
    },
    loadPreview: {
      name: 'Load Preview to Current',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'loadPreview', workspace: ws(ev.options) }),
    },
    stepPreviewSlide: {
      name: 'Step Preview Slide',
      options: [
        workspaceOption,
        { type: 'number', id: 'delta', label: 'Step Delta', default: 1, min: -50, max: 50 },
      ],
      callback: async (ev) =>
        dispatcher.sendCommand({
          action: 'stepPreviewSlide',
          workspace: ws(ev.options),
          delta: Number(ev.options.delta ?? 1),
        }),
    },
    stepPlaylistEntry: {
      name: 'Step Playlist Entry (Cue Preview)',
      options: [
        workspaceOption,
        { type: 'number', id: 'delta', label: 'Step Delta', default: 1, min: -50, max: 50 },
      ],
      callback: async (ev) =>
        dispatcher.sendCommand({
          action: 'stepPlaylistEntry',
          workspace: ws(ev.options),
          delta: Number(ev.options.delta ?? 1),
        }),
    },
    previewPlaylistEntry: {
      name: 'Cue Playlist Entry to Preview',
      options: [
        workspaceOption,
        {
          type: 'dropdown',
          id: 'entryId',
          label: 'Playlist Entry',
          choices: entryChoices,
          default: entryChoices[0]?.id ?? '',
          allowCustom: true,
        },
      ],
      callback: async (ev) => {
        const entryId = String(ev.options.entryId || '').trim();
        if (!entryId) return;
        await dispatcher.sendCommand({
          action: 'previewPlaylistEntry',
          workspace: ws(ev.options),
          entryId,
        });
      },
    },

    // Video
    toggleVideoPlayback: {
      name: 'Toggle Video Playback',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'toggleVideoPlayback', workspace: ws(ev.options) }),
    },
    playVideo: {
      name: 'Play Video',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'playVideo', workspace: ws(ev.options) }),
    },
    pauseVideo: {
      name: 'Pause Video',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'pauseVideo', workspace: ws(ev.options) }),
    },
    stepVideoSeek: {
      name: 'Step Video Seek (Seconds)',
      options: [
        workspaceOption,
        { type: 'number', id: 'deltaSeconds', label: 'Delta Seconds', default: 10, min: -600, max: 600 },
      ],
      callback: async (ev) =>
        dispatcher.sendCommand({
          action: 'stepVideoSeek',
          workspace: ws(ev.options),
          deltaSeconds: Number(ev.options.deltaSeconds ?? 10),
        }),
    },
    toggleVideoMute: {
      name: 'Toggle Video Mute',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'toggleVideoMute', workspace: ws(ev.options) }),
    },
    toggleVideoLoop: {
      name: 'Toggle Video Loop',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'toggleVideoLoop', workspace: ws(ev.options) }),
    },
    toggleVideoFill: {
      name: 'Toggle Video Fill Mode',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'toggleVideoFill', workspace: ws(ev.options) }),
    },

    // Background Visual & Audio
    toggleBackgroundVisual: {
      name: 'Toggle Background Visual',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'toggleBackgroundVisual', workspace: ws(ev.options) }),
    },
    clearBackgroundVisual: {
      name: 'Clear Background Visual',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'clearBackgroundVisual', workspace: ws(ev.options) }),
    },
    toggleBackgroundAudio: {
      name: 'Toggle Background Audio',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'toggleBackgroundAudio', workspace: ws(ev.options) }),
    },
    stopBackgroundAudio: {
      name: 'Stop Background Audio',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'stopBackgroundAudio', workspace: ws(ev.options) }),
    },
    clearBackgroundAudio: {
      name: 'Clear Background Audio',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'clearBackgroundAudio', workspace: ws(ev.options) }),
    },
    toggleBackgroundAudioLoop: {
      name: 'Toggle Background Audio Loop',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'toggleBackgroundAudioLoop', workspace: ws(ev.options) }),
    },
    adjustBackgroundAudioVolume: {
      name: 'Adjust Background Audio Volume',
      options: [
        workspaceOption,
        { type: 'number', id: 'delta', label: 'Volume Delta (-1.0 to 1.0)', default: 0.05, min: -1, max: 1, step: 0.05 },
      ],
      callback: async (ev) =>
        dispatcher.sendCommand({
          action: 'adjustBackgroundAudioVolume',
          workspace: ws(ev.options),
          delta: Number(ev.options.delta ?? 0.05),
        }),
    },
    stepBackgroundAudioSeek: {
      name: 'Step Background Audio Seek (Seconds)',
      options: [
        workspaceOption,
        { type: 'number', id: 'deltaSeconds', label: 'Delta Seconds', default: 10, min: -600, max: 600 },
      ],
      callback: async (ev) =>
        dispatcher.sendCommand({
          action: 'stepBackgroundAudioSeek',
          workspace: ws(ev.options),
          deltaSeconds: Number(ev.options.deltaSeconds ?? 10),
        }),
    },
    toggleMonitorAudioLocally: {
      name: 'Toggle Monitor Audio Locally',
      options: [workspaceOption],
      callback: async (ev) => dispatcher.sendCommand({ action: 'toggleMonitorAudioLocally', workspace: ws(ev.options) }),
    },

    // Output Destinations
    toggleOutputDestination: {
      name: 'Toggle Output Destination (Open / Close)',
      options: [destinationOption],
      callback: async (ev) => {
        const destinationId = String(ev.options.destinationId || '').trim();
        if (!destinationId) return;
        const dest = findDestination(dispatcher.getSnapshot(), destinationId);
        if (!dest) return;
        if (dest.capabilities.canClose) {
          await dispatcher.sendCommand({ action: 'closeOutput', destinationId });
        } else if (dest.capabilities.canStartNetwork) {
          await dispatcher.sendCommand({ action: 'startNetworkOutput', destinationId });
        } else if (dest.capabilities.canOpenConfidence) {
          await dispatcher.sendCommand({ action: 'openConfidence', destinationId });
        } else if (dest.capabilities.canOpenNative) {
          await dispatcher.sendCommand({ action: 'openNativeOutput', destinationId });
        }
      },
    },
    startNetworkOutput: {
      name: 'Start Network Output (NDI / OMT)',
      options: [destinationOption],
      callback: async (ev) => {
        const destinationId = String(ev.options.destinationId || '').trim();
        if (!destinationId) return;
        await dispatcher.sendCommand({ action: 'startNetworkOutput', destinationId });
      },
    },
    openNativeOutput: {
      name: 'Open Native Display Output',
      options: [destinationOption],
      callback: async (ev) => {
        const destinationId = String(ev.options.destinationId || '').trim();
        if (!destinationId) return;
        await dispatcher.sendCommand({ action: 'openNativeOutput', destinationId });
      },
    },
    openConfidence: {
      name: 'Open Confidence Display Output',
      options: [destinationOption],
      callback: async (ev) => {
        const destinationId = String(ev.options.destinationId || '').trim();
        if (!destinationId) return;
        await dispatcher.sendCommand({ action: 'openConfidence', destinationId });
      },
    },
    closeOutput: {
      name: 'Close Output Destination',
      options: [destinationOption],
      callback: async (ev) => {
        const destinationId = String(ev.options.destinationId || '').trim();
        if (!destinationId) return;
        await dispatcher.sendCommand({ action: 'closeOutput', destinationId });
      },
    },
  };
}

const CAPABILITY_CHOICES: DropdownChoice<keyof WorkspaceCapabilitiesWire>[] = [
  { id: 'canShow', label: 'Can Show Slides' },
  { id: 'canHide', label: 'Can Hide Slides' },
  { id: 'canClear', label: 'Can Clear Slides' },
  { id: 'canToggleSlides', label: 'Can Toggle Slides' },
  { id: 'canStop', label: 'Can Stop Outputs' },
  { id: 'canNextSlide', label: 'Can Next Slide' },
  { id: 'canPreviousSlide', label: 'Can Previous Slide' },
  { id: 'canLoadPreview', label: 'Can Load Preview' },
  { id: 'canToggleVideoPlayback', label: 'Can Toggle Video Playback' },
  { id: 'canToggleBackgroundVisual', label: 'Can Toggle Background Visual' },
  { id: 'canClearBackgroundVisual', label: 'Can Clear Background Visual' },
  { id: 'canToggleBackgroundAudio', label: 'Can Toggle Background Audio' },
  { id: 'canStopBackgroundAudio', label: 'Can Stop Background Audio' },
  { id: 'canClearBackgroundAudio', label: 'Can Clear Background Audio' },
  { id: 'canClearAllLayers', label: 'Can Clear All Layers' },
  { id: 'canDismissIssue', label: 'Can Dismiss Issue' },
  { id: 'canCuePlaylist', label: 'Can Cue Playlist' },
];

export function buildFeedbacks(
  dispatcher: EucalyCommandDispatcher,
  snapshot: ControlPlaneWireSnapshot | null = null
): CompanionFeedbackDefinitions {
  const workspaceOption = makeWorkspaceOption(snapshot);
  const destinationOption = makeDestinationOption(snapshot);

  return {
    connection_state: {
      type: 'boolean',
      name: 'Connection State',
      defaultStyle: ButtonPalette.disabled,
      options: [
        {
          type: 'dropdown',
          id: 'state',
          label: 'State',
          default: 'disconnected',
          choices: [
            { id: 'disconnected', label: 'Disconnected / No Snapshot' },
            { id: 'connected', label: 'Connected (Snapshot Ready)' },
          ],
        },
      ],
      callback: (fb) => {
        const connected = dispatcher.getSnapshot() !== null;
        return fb.options.state === 'connected' ? connected : !connected;
      },
    },
    recovery_mode: {
      type: 'boolean',
      name: 'Recovery Mode Active',
      defaultStyle: ButtonPalette.danger,
      options: [],
      callback: () => dispatcher.getSnapshot()?.isInRecoveryMode === true,
    },
    global_capability: {
      type: 'boolean',
      name: 'Global Capability Available',
      defaultStyle: ButtonPalette.disabled,
      options: [
        {
          type: 'dropdown',
          id: 'capability',
          label: 'Capability',
          default: 'canStopAllOutputs',
          choices: [{ id: 'canStopAllOutputs', label: 'Can Stop All Outputs' }],
        },
        {
          type: 'dropdown',
          id: 'expected',
          label: 'Match When',
          default: 'false',
          choices: [
            { id: 'false', label: 'Unavailable (false)' },
            { id: 'true', label: 'Available (true)' },
          ],
        },
      ],
      callback: (fb) => {
        const snap = dispatcher.getSnapshot();
        const actual =
          fb.options.capability === 'canStopAllOutputs' ? Boolean(snap?.capabilities.canStopAllOutputs) : false;
        return fb.options.expected === 'true' ? actual : !actual;
      },
    },
    program_phase: {
      type: 'boolean',
      name: 'Program Phase',
      defaultStyle: ButtonPalette.live,
      options: [
        workspaceOption,
        {
          type: 'dropdown',
          id: 'phase',
          label: 'Phase',
          default: 'live',
          choices: [
            { id: 'live', label: 'Live' },
            { id: 'hidden', label: 'Hidden' },
            { id: 'cleared', label: 'Cleared (Any)' },
            { id: 'cleared_visible', label: 'Cleared (Slides Visible)' },
            { id: 'cleared_hidden', label: 'Cleared (Slides Hidden)' },
            { id: 'backgroundOnly', label: 'Background Only' },
            { id: 'standby', label: 'Standby' },
            { id: 'stopped', label: 'Stopped' },
          ],
        },
      ],
      callback: (fb) => {
        const w = findWorkspace(dispatcher.getSnapshot(), String(fb.options.workspace || 'primary'));
        if (!w) return false;
        const phase = String(fb.options.phase);
        if (phase === 'cleared_visible') {
          return w.programPhase.state === 'cleared' && w.programPhase.slidesVisible === true;
        }
        if (phase === 'cleared_hidden') {
          return w.programPhase.state === 'cleared' && w.programPhase.slidesVisible === false;
        }
        return w.programPhase.state === phase;
      },
    },
    preview_state: {
      type: 'boolean',
      name: 'Preview State',
      defaultStyle: ButtonPalette.cued,
      options: [
        workspaceOption,
        {
          type: 'dropdown',
          id: 'state',
          label: 'State',
          default: 'ready',
          choices: [
            { id: 'ready', label: 'Ready' },
            { id: 'loading', label: 'Loading' },
            { id: 'blocked', label: 'Blocked' },
            { id: 'failed', label: 'Failed' },
            { id: 'idle', label: 'Idle' },
          ],
        },
      ],
      callback: (fb) => {
        const w = findWorkspace(dispatcher.getSnapshot(), String(fb.options.workspace || 'primary'));
        return w?.preview.state === String(fb.options.state);
      },
    },
    playlist_entry_state: {
      type: 'boolean',
      name: 'Playlist Entry State (Cued / Pending / Unavailable)',
      defaultStyle: ButtonPalette.cued,
      options: [
        workspaceOption,
        { type: 'textinput', id: 'entryId', label: 'Playlist Entry UUID', default: '' },
        {
          type: 'dropdown',
          id: 'mode',
          label: 'State',
          default: 'cued',
          choices: [
            { id: 'cued', label: 'Committed Cue (cuedEntryId)' },
            { id: 'pending', label: 'In-Flight Cue (pendingEntryId)' },
            { id: 'unavailable', label: 'File Unavailable' },
          ],
        },
      ],
      callback: (fb) => {
        const w = findWorkspace(dispatcher.getSnapshot(), String(fb.options.workspace || 'primary'));
        const entryId = String(fb.options.entryId || '').toLowerCase();
        if (!w || !entryId) return false;
        switch (fb.options.mode) {
          case 'pending':
            return w.playlist.pendingEntryId?.toLowerCase() === entryId;
          case 'unavailable': {
            const item = w.playlist.items.find((i) => i.entryId.toLowerCase() === entryId);
            return item ? !item.isAvailable : false;
          }
          case 'cued':
          default:
            return w.playlist.cuedEntryId?.toLowerCase() === entryId;
        }
      },
    },
    video_playback_state: {
      type: 'boolean',
      name: 'Video Playback State',
      defaultStyle: ButtonPalette.live,
      options: [
        workspaceOption,
        {
          type: 'dropdown',
          id: 'state',
          label: 'Playback State',
          default: 'playing',
          choices: [
            { id: 'inactive', label: 'Inactive (Not a Video Slide)' },
            { id: 'playing', label: 'Playing' },
            { id: 'paused', label: 'Paused' },
            { id: 'waiting', label: 'Waiting / Buffering' },
            { id: 'seeking', label: 'Seeking' },
            { id: 'ended', label: 'Ended' },
            { id: 'stopped', label: 'Stopped' },
            { id: 'failed', label: 'Failed' },
          ],
        },
      ],
      callback: (fb) => {
        const w = findWorkspace(dispatcher.getSnapshot(), String(fb.options.workspace || 'primary'));
        if (!w) return fb.options.state === 'inactive';
        if (w.video.state === 'inactive') return fb.options.state === 'inactive';
        return w.video.playback.state === String(fb.options.state);
      },
    },
    video_flag: {
      type: 'boolean',
      name: 'Video Flag (Muted / Looping / Fill)',
      defaultStyle: ButtonPalette.cued,
      options: [
        workspaceOption,
        {
          type: 'dropdown',
          id: 'flag',
          label: 'Flag',
          default: 'muted',
          choices: [
            { id: 'muted', label: 'Muted' },
            { id: 'looping', label: 'Looping' },
            { id: 'fill', label: 'Fill Mode' },
          ],
        },
      ],
      callback: (fb) => {
        const w = findWorkspace(dispatcher.getSnapshot(), String(fb.options.workspace || 'primary'));
        if (!w || w.video.state !== 'active') return false;
        switch (fb.options.flag) {
          case 'muted':
            return w.video.muted;
          case 'looping':
            return w.video.looping;
          case 'fill':
            return w.video.fill;
          default:
            return false;
        }
      },
    },
    background_visual_state: {
      type: 'boolean',
      name: 'Background Visual State',
      defaultStyle: ButtonPalette.live,
      options: [
        workspaceOption,
        {
          type: 'dropdown',
          id: 'state',
          label: 'State',
          default: 'visible',
          choices: [
            { id: 'visible', label: 'Visible' },
            { id: 'hidden', label: 'Loaded (Hidden)' },
            { id: 'none', label: 'None' },
          ],
        },
      ],
      callback: (fb) => {
        const w = findWorkspace(dispatcher.getSnapshot(), String(fb.options.workspace || 'primary'));
        if (!w || w.backgroundVisual.state === 'none') return fb.options.state === 'none';
        return fb.options.state === (w.backgroundVisual.visible ? 'visible' : 'hidden');
      },
    },
    background_audio_state: {
      type: 'boolean',
      name: 'Background Audio Playback State',
      defaultStyle: ButtonPalette.live,
      options: [
        workspaceOption,
        {
          type: 'dropdown',
          id: 'state',
          label: 'State',
          default: 'playing',
          choices: [
            { id: 'playing', label: 'Playing' },
            { id: 'paused', label: 'Paused' },
            { id: 'stopped', label: 'Loaded (Stopped)' },
            { id: 'none', label: 'None' },
          ],
        },
      ],
      callback: (fb) => {
        const w = findWorkspace(dispatcher.getSnapshot(), String(fb.options.workspace || 'primary'));
        if (!w || w.backgroundAudio.state === 'none') return fb.options.state === 'none';
        return w.backgroundAudio.playback === String(fb.options.state);
      },
    },
    background_audio_looping: {
      type: 'boolean',
      name: 'Background Audio Looping',
      defaultStyle: ButtonPalette.cued,
      options: [workspaceOption],
      callback: (fb) => {
        const w = findWorkspace(dispatcher.getSnapshot(), String(fb.options.workspace || 'primary'));
        return w?.backgroundAudio.state === 'loaded' && w.backgroundAudio.looping;
      },
    },
    monitor_audio_locally: {
      type: 'boolean',
      name: 'Monitor Audio Locally Enabled',
      defaultStyle: ButtonPalette.live,
      options: [workspaceOption],
      callback: (fb) => {
        const w = findWorkspace(dispatcher.getSnapshot(), String(fb.options.workspace || 'primary'));
        return w?.monitorAudioLocally === true;
      },
    },
    output_readiness: {
      type: 'boolean',
      name: 'Output Destination Readiness',
      defaultStyle: ButtonPalette.live,
      options: [
        destinationOption,
        {
          type: 'dropdown',
          id: 'group',
          label: 'Readiness State',
          default: 'active',
          choices: [
            { id: 'active', label: 'Active (ready / sending / publishing)' },
            { id: 'transitioning', label: 'Transitioning (starting / stopping)' },
            { id: 'error', label: 'Problem (displayMissing / unavailable / unsupported)' },
            { id: 'closed', label: 'Closed' },
            { id: 'unavailable_action', label: 'Disabled / Action Unavailable' },
          ],
        },
      ],
      callback: (fb) => {
        const dest = findDestination(dispatcher.getSnapshot(), String(fb.options.destinationId || ''));
        if (fb.options.group === 'unavailable_action') {
          if (!dest || !dest.enabled) return true;
          const c = dest.capabilities;
          return !(c.canClose || c.canStartNetwork || c.canOpenConfidence || c.canOpenNative);
        }
        if (!dest) return false;
        switch (fb.options.group) {
          case 'active':
            return dest.readiness === 'ready' || dest.readiness === 'sending' || dest.readiness === 'publishing';
          case 'transitioning':
            return dest.readiness === 'starting' || dest.readiness === 'stopping';
          case 'error':
            return (
              dest.readiness === 'displayMissing' ||
              dest.readiness === 'unavailable' ||
              dest.readiness === 'unsupported'
            );
          case 'closed':
            return dest.readiness === 'closed';
          default:
            return false;
        }
      },
    },
    workspace_capability: {
      type: 'boolean',
      name: 'Workspace Capability Available',
      defaultStyle: ButtonPalette.disabled,
      options: [
        workspaceOption,
        {
          type: 'dropdown',
          id: 'capability',
          label: 'Capability',
          default: 'canShow',
          choices: CAPABILITY_CHOICES,
        },
        {
          type: 'dropdown',
          id: 'expected',
          label: 'Match When',
          default: 'false',
          choices: [
            { id: 'false', label: 'Unavailable (false)' },
            { id: 'true', label: 'Available (true)' },
          ],
        },
      ],
      callback: (fb) => {
        const w = findWorkspace(dispatcher.getSnapshot(), String(fb.options.workspace || 'primary'));
        const cap = String(fb.options.capability) as keyof WorkspaceCapabilitiesWire;
        const actual = Boolean(w?.capabilities?.[cap]);
        return fb.options.expected === 'true' ? actual : !actual;
      },
    },
    workspace_has_issue: {
      type: 'boolean',
      name: 'Workspace Has Issue',
      defaultStyle: ButtonPalette.danger,
      options: [workspaceOption],
      callback: (fb) => {
        const w = findWorkspace(dispatcher.getSnapshot(), String(fb.options.workspace || 'primary'));
        return (w?.issues.length ?? 0) > 0;
      },
    },
    network_output_blank: {
      type: 'boolean',
      name: 'Network Output Blank Warning',
      defaultStyle: ButtonPalette.danger,
      options: [workspaceOption],
      callback: (fb) => {
        const w = findWorkspace(dispatcher.getSnapshot(), String(fb.options.workspace || 'primary'));
        return w?.isBlankOnNetworkOutput === true;
      },
    },
  };
}

export type EucalyVariables = CompanionVariableValues;

function registerWorkspaceVarDefs(
  defs: CompanionVariableDefinitions<EucalyVariables>,
  prefix: string,
  label: string
): void {
  defs[`${prefix}_name`] = { name: `${label} Name` };
  defs[`${prefix}_phase`] = { name: `${label} Program Phase` };
  defs[`${prefix}_phase_label`] = { name: `${label} Program Phase Label` };
  defs[`${prefix}_current_slide_title`] = { name: `${label} Current Slide Title` };
  defs[`${prefix}_next_slide_title`] = { name: `${label} Next Slide Title` };
  defs[`${prefix}_slide_index`] = { name: `${label} Current Slide Index (1-based)` };
  defs[`${prefix}_slide_count`] = { name: `${label} Current Slide Count` };
  defs[`${prefix}_preview_state`] = { name: `${label} Preview State` };
  defs[`${prefix}_cued_entry`] = { name: `${label} Committed Playlist Entry ID` };
  defs[`${prefix}_pending_entry`] = { name: `${label} In-Flight Playlist Entry ID` };
  defs[`${prefix}_bg_audio_name`] = { name: `${label} Background Audio Track` };
  defs[`${prefix}_bg_audio_volume`] = { name: `${label} Background Audio Volume (%)` };
  defs[`${prefix}_video_time`] = { name: `${label} Video Elapsed Time` };
  defs[`${prefix}_video_duration`] = { name: `${label} Video Duration` };
  defs[`${prefix}_video_remaining`] = { name: `${label} Video Remaining Time` };
  defs[`${prefix}_bg_audio_time`] = { name: `${label} Background Audio Elapsed Time` };
  defs[`${prefix}_bg_audio_duration`] = { name: `${label} Background Audio Duration` };
  defs[`${prefix}_bg_audio_remaining`] = { name: `${label} Background Audio Remaining Time` };
  defs[`${prefix}_issue_count`] = { name: `${label} Issue Count` };
  defs[`${prefix}_issue_message`] = { name: `${label} Latest Issue Message` };
  defs[`${prefix}_network_blank`] = { name: `${label} Network Output Blank` };
}

export function buildVariableDefinitions(
  snapshot: ControlPlaneWireSnapshot | null = null
): CompanionVariableDefinitions<EucalyVariables> {
  const defs: CompanionVariableDefinitions<EucalyVariables> = {
    server_revision: { name: 'Server Snapshot Revision' },
    is_any_output_running: { name: 'Any Output Running' },
    is_in_recovery_mode: { name: 'Recovery Mode Active' },
    recovery_notice: { name: 'Recovery Mode Notice' },
    workspace_count: { name: 'Workspace Count' },
  };
  registerWorkspaceVarDefs(defs, 'primary', 'Primary');

  for (const [idx, ws] of (snapshot?.workspaces ?? []).entries()) {
    const slot = idx + 1;
    registerWorkspaceVarDefs(defs, `ws${slot}`, `${ws.name} (Slot ${slot})`);
  }

  return defs;
}

function formatProgramPhaseLabel(ws: WorkspaceWireSnapshot | undefined): string {
  if (!ws) return 'OFFLINE';
  switch (ws.programPhase.state) {
    case 'live':
      return 'LIVE';
    case 'hidden':
      return 'HIDDEN';
    case 'cleared':
      return ws.programPhase.slidesVisible ? 'CLEARED' : 'CLEARED (HIDDEN)';
    case 'standby':
      return 'STANDBY';
    case 'backgroundOnly':
      return 'BG ONLY';
    case 'stopped':
      return 'STOPPED';
  }
}

function populateWorkspaceVars(
  vars: EucalyVariables,
  prefix: string,
  ws: WorkspaceWireSnapshot | undefined,
  progress: WorkspacePlaybackProgressWire | undefined
): void {
  vars[`${prefix}_name`] = ws?.name ?? '';
  vars[`${prefix}_phase`] = ws?.programPhase.state ?? 'stopped';
  vars[`${prefix}_phase_label`] = formatProgramPhaseLabel(ws);
  vars[`${prefix}_current_slide_title`] = ws?.currentDeck.currentSlideTitle ?? '';
  vars[`${prefix}_next_slide_title`] = ws?.currentDeck.nextSlideTitle ?? '';
  vars[`${prefix}_slide_index`] =
    ws?.currentDeck.currentSlideIndex !== null && ws?.currentDeck.currentSlideIndex !== undefined
      ? ws.currentDeck.currentSlideIndex + 1
      : 0;
  vars[`${prefix}_slide_count`] = ws?.currentDeck.slideCount ?? 0;
  vars[`${prefix}_preview_state`] = ws?.preview.state ?? 'idle';
  vars[`${prefix}_cued_entry`] = ws?.playlist.cuedEntryId ?? '';
  vars[`${prefix}_pending_entry`] = ws?.playlist.pendingEntryId ?? '';
  vars[`${prefix}_bg_audio_name`] = ws?.backgroundAudio.state === 'loaded' ? ws.backgroundAudio.name : '';
  vars[`${prefix}_bg_audio_volume`] =
    ws?.backgroundAudio.state === 'loaded' ? `${Math.round(ws.backgroundAudio.volume * 100)}%` : '—';
  vars[`${prefix}_issue_count`] = ws?.issues.length ?? 0;
  vars[`${prefix}_issue_message`] = ws?.issues[0]?.message ?? '';
  vars[`${prefix}_network_blank`] = ws?.isBlankOnNetworkOutput ?? false;

  const vidCur = progress?.videoCurrentSeconds ?? 0;
  const vidDur = progress?.videoDurationSeconds ?? 0;
  vars[`${prefix}_video_time`] = formatDurationSeconds(vidCur);
  vars[`${prefix}_video_duration`] = formatDurationSeconds(vidDur);
  vars[`${prefix}_video_remaining`] = formatDurationSeconds(Math.max(0, vidDur - vidCur));

  const audCur = progress?.backgroundAudioCurrentSeconds ?? 0;
  const audDur = progress?.backgroundAudioDurationSeconds ?? 0;
  vars[`${prefix}_bg_audio_time`] = formatDurationSeconds(audCur);
  vars[`${prefix}_bg_audio_duration`] = formatDurationSeconds(audDur);
  vars[`${prefix}_bg_audio_remaining`] = formatDurationSeconds(Math.max(0, audDur - audCur));
}

export function snapshotToVariables(
  snapshot: ControlPlaneWireSnapshot | null,
  progressByWorkspace: ReadonlyMap<string, WorkspacePlaybackProgressWire> = new Map()
): EucalyVariables {
  const primary = findWorkspace(snapshot, 'primary');
  const vars: EucalyVariables = {
    server_revision: snapshot?.revision ?? 0,
    is_any_output_running: snapshot?.isAnyOutputRunning ?? false,
    is_in_recovery_mode: snapshot?.isInRecoveryMode ?? false,
    recovery_notice: snapshot?.recoveryNotice ?? '',
    workspace_count: snapshot?.workspaces.length ?? 0,
  };
  populateWorkspaceVars(
    vars,
    'primary',
    primary,
    primary ? progressByWorkspace.get(primary.workspaceId) : undefined
  );

  for (const [idx, ws] of (snapshot?.workspaces ?? []).entries()) {
    populateWorkspaceVars(vars, `ws${idx + 1}`, ws, progressByWorkspace.get(ws.workspaceId));
  }

  return vars;
}
