import type {
  CompanionPresetDefinitions,
  CompanionPresetGroupSimple,
  CompanionPresetSection,
} from '@companion-module/base';
import type {
  ControlPlaneWireSnapshot,
  OutputDestinationWire,
  PlaylistItemWire,
} from '@eucaly/control-client';
import type { EucalyInstanceTypes } from './index.js';
import { ButtonPalette, workspaceBadgeColors } from './palette.js';

interface PresetWorkspaceDescriptor {
  key: string;
  target: string;
  name: string;
  badge: string;
  varPrefix: string;
  outputs: OutputDestinationWire[];
  playlistItems: PlaylistItemWire[];
}

const MAX_PLAYLIST_PRESETS_PER_WORKSPACE = 32;

export function buildPresets(
  snapshot: ControlPlaneWireSnapshot | null = null,
  connectionLabel = 'eucaly'
): {
  structure: CompanionPresetSection<EucalyInstanceTypes>[];
  presets: CompanionPresetDefinitions<EucalyInstanceTypes>;
} {
  const lbl = connectionLabel.trim() || 'eucaly';
  const v = (name: string) => `$(${lbl}:${name})`;

  const dimWhenDisconnected = () => ({
    feedbackId: 'connection_state' as const,
    options: { state: 'disconnected' },
    style: ButtonPalette.disabled,
  });

  const targets: PresetWorkspaceDescriptor[] =
    snapshot && snapshot.workspaces.length > 0
      ? snapshot.workspaces.map((ws, idx) => ({
          key: `ws${idx + 1}`,
          target: ws.workspaceId,
          name: ws.name,
          badge: ws.badge,
          varPrefix: `ws${idx + 1}`,
          outputs: ws.outputs,
          playlistItems: ws.playlist.items.slice(0, MAX_PLAYLIST_PRESETS_PER_WORKSPACE),
        }))
      : [
          {
            key: 'primary',
            target: 'primary',
            name: 'Primary',
            badge: 'teal',
            varPrefix: 'primary',
            outputs: [],
            playlistItems: [],
          },
        ];

  const presets: CompanionPresetDefinitions<EucalyInstanceTypes> = {
    stop_all_outputs: {
      type: 'simple',
      name: 'Stop All Outputs',
      style: {
        text: 'STOP\\nALL',
        size: '14',
        ...ButtonPalette.danger,
      },
      steps: [{ down: [{ actionId: 'stopAllOutputs', options: {} }], up: [] }],
      feedbacks: [
        {
          feedbackId: 'global_capability',
          options: { capability: 'canStopAllOutputs', expected: 'false' },
          style: ButtonPalette.disabled,
        },
        dimWhenDisconnected(),
      ],
    },
    recovery_mode_status: {
      type: 'simple',
      name: 'Recovery Mode Status',
      style: {
        text: `RECOVERY\\n${v('recovery_notice')}`,
        size: 'auto',
        ...ButtonPalette.disabled,
      },
      steps: [{ down: [], up: [] }],
      feedbacks: [
        {
          feedbackId: 'recovery_mode',
          options: {},
          style: ButtonPalette.danger,
        },
        dimWhenDisconnected(),
      ],
    },
  };

  const structure: CompanionPresetSection<EucalyInstanceTypes>[] = [];
  const multipleWorkspaces = targets.length > 1;

  for (const ws of targets) {
    const id = (suffix: string) => `${ws.key}_${suffix}`;
    const labelPrefix = multipleWorkspaces ? `${ws.name}: ` : '';
    const shortTag = multipleWorkspaces ? `${ws.name}\\n` : '';
    const badgeStyle = workspaceBadgeColors(ws.badge);
    const dimWhenUnavailable = (capability: string) => ({
      feedbackId: 'workspace_capability' as const,
      options: { workspace: ws.target, capability, expected: 'false' },
      style: ButtonPalette.disabled,
    });

    // --- Program Group ---
    presets[id('workspace_badge')] = {
      type: 'simple',
      name: `${labelPrefix}Workspace Label`,
      style: {
        text: `${v(`${ws.varPrefix}_name`)}\\n${v(`${ws.varPrefix}_phase_label`)}`,
        size: 'auto',
        ...badgeStyle,
      },
      steps: [{ down: [], up: [] }],
      feedbacks: [dimWhenDisconnected()],
    };

    presets[id('current_slide_status')] = {
      type: 'simple',
      name: `${labelPrefix}Current Slide & Phase`,
      style: {
        text: `${shortTag}${v(`${ws.varPrefix}_phase_label`)}\\n${v(`${ws.varPrefix}_current_slide_title`)}`,
        size: 'auto',
        ...ButtonPalette.idle,
      },
      steps: [{ down: [], up: [] }],
      feedbacks: [
        {
          feedbackId: 'program_phase',
          options: { workspace: ws.target, phase: 'standby' },
          style: ButtonPalette.cued,
        },
        {
          feedbackId: 'program_phase',
          options: { workspace: ws.target, phase: 'backgroundOnly' },
          style: ButtonPalette.backgroundOnly,
        },
        {
          feedbackId: 'program_phase',
          options: { workspace: ws.target, phase: 'live' },
          style: ButtonPalette.live,
        },
        {
          feedbackId: 'program_phase',
          options: { workspace: ws.target, phase: 'hidden' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'program_phase',
          options: { workspace: ws.target, phase: 'cleared' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'program_phase',
          options: { workspace: ws.target, phase: 'stopped' },
          style: ButtonPalette.disabled,
        },
        dimWhenDisconnected(),
      ],
    };

    presets[id('next_slide_status')] = {
      type: 'simple',
      name: `${labelPrefix}Next Slide Title`,
      style: {
        text: `${shortTag}NEXT:\\n${v(`${ws.varPrefix}_next_slide_title`)}`,
        size: 'auto',
        ...badgeStyle,
      },
      steps: [{ down: [], up: [] }],
      feedbacks: [dimWhenUnavailable('canNextSlide'), dimWhenDisconnected()],
    };

    presets[id('show_slides')] = {
      type: 'simple',
      name: `${labelPrefix}Show Slides`,
      style: { text: `${shortTag}SHOW`, size: '14', ...ButtonPalette.idle },
      steps: [{ down: [{ actionId: 'show', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [
        {
          feedbackId: 'program_phase',
          options: { workspace: ws.target, phase: 'live' },
          style: ButtonPalette.live,
        },
        dimWhenUnavailable('canShow'),
        dimWhenDisconnected(),
      ],
    };

    presets[id('hide_slides')] = {
      type: 'simple',
      name: `${labelPrefix}Hide Slides`,
      style: { text: `${shortTag}HIDE`, size: '14', ...ButtonPalette.idle },
      steps: [{ down: [{ actionId: 'hide', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [
        {
          feedbackId: 'program_phase',
          options: { workspace: ws.target, phase: 'hidden' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'program_phase',
          options: { workspace: ws.target, phase: 'cleared_hidden' },
          style: ButtonPalette.attention,
        },
        dimWhenUnavailable('canHide'),
        dimWhenDisconnected(),
      ],
    };

    presets[id('toggle_slides')] = {
      type: 'simple',
      name: `${labelPrefix}Toggle Slides`,
      style: { text: `${shortTag}TOGGLE\\nSLIDES`, size: '14', ...ButtonPalette.idle },
      steps: [{ down: [{ actionId: 'toggleSlides', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [
        {
          feedbackId: 'program_phase',
          options: { workspace: ws.target, phase: 'standby' },
          style: ButtonPalette.cued,
        },
        {
          feedbackId: 'program_phase',
          options: { workspace: ws.target, phase: 'backgroundOnly' },
          style: ButtonPalette.backgroundOnly,
        },
        {
          feedbackId: 'program_phase',
          options: { workspace: ws.target, phase: 'live' },
          style: ButtonPalette.live,
        },
        {
          feedbackId: 'program_phase',
          options: { workspace: ws.target, phase: 'hidden' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'program_phase',
          options: { workspace: ws.target, phase: 'cleared_visible' },
          style: ButtonPalette.cued,
        },
        {
          feedbackId: 'program_phase',
          options: { workspace: ws.target, phase: 'cleared_hidden' },
          style: ButtonPalette.attention,
        },
        dimWhenUnavailable('canToggleSlides'),
        dimWhenDisconnected(),
      ],
    };

    presets[id('clear_slides')] = {
      type: 'simple',
      name: `${labelPrefix}Clear Slides`,
      style: { text: `${shortTag}CLEAR\\nSLIDES`, size: '14', ...ButtonPalette.idle },
      steps: [{ down: [{ actionId: 'clear', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [
        {
          feedbackId: 'program_phase',
          options: { workspace: ws.target, phase: 'cleared_visible' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'program_phase',
          options: { workspace: ws.target, phase: 'cleared_hidden' },
          style: ButtonPalette.cued,
        },
        dimWhenUnavailable('canClear'),
        dimWhenDisconnected(),
      ],
    };

    presets[id('stop_workspace')] = {
      type: 'simple',
      name: `${labelPrefix}Stop Workspace Outputs`,
      style: { text: `${shortTag}STOP`, size: '14', ...ButtonPalette.stopAction },
      steps: [{ down: [{ actionId: 'stop', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [
        {
          feedbackId: 'program_phase',
          options: { workspace: ws.target, phase: 'stopped' },
          style: ButtonPalette.disabled,
        },
        dimWhenUnavailable('canStop'),
        dimWhenDisconnected(),
      ],
    };

    presets[id('clear_all_layers')] = {
      type: 'simple',
      name: `${labelPrefix}Clear All Layers`,
      style: { text: `${shortTag}CLEAR\\nALL`, size: '14', ...ButtonPalette.clearAction },
      steps: [{ down: [{ actionId: 'clearAllLayers', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [dimWhenUnavailable('canClearAllLayers'), dimWhenDisconnected()],
    };

    // --- Slides & Preview Group ---
    presets[id('previous_slide')] = {
      type: 'simple',
      name: `${labelPrefix}Previous Slide`,
      style: { text: `${shortTag}PREV`, size: '14', ...ButtonPalette.idle },
      steps: [{ down: [{ actionId: 'previousSlide', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [dimWhenUnavailable('canPreviousSlide'), dimWhenDisconnected()],
    };

    presets[id('next_slide')] = {
      type: 'simple',
      name: `${labelPrefix}Next Slide`,
      style: {
        text: `${shortTag}NEXT\\n${v(`${ws.varPrefix}_slide_index`)}/${v(`${ws.varPrefix}_slide_count`)}`,
        size: '14',
        ...ButtonPalette.idle,
      },
      steps: [{ down: [{ actionId: 'nextSlide', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [dimWhenUnavailable('canNextSlide'), dimWhenDisconnected()],
    };

    presets[id('load_preview')] = {
      type: 'simple',
      name: `${labelPrefix}Load Preview to Current`,
      style: { text: `${shortTag}LOAD\\nPREVIEW`, size: '14', ...ButtonPalette.idle },
      steps: [{ down: [{ actionId: 'loadPreview', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [
        dimWhenUnavailable('canLoadPreview'),
        {
          feedbackId: 'preview_state',
          options: { workspace: ws.target, state: 'ready' },
          style: ButtonPalette.cued,
        },
        {
          feedbackId: 'preview_state',
          options: { workspace: ws.target, state: 'loading' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'preview_state',
          options: { workspace: ws.target, state: 'blocked' },
          style: ButtonPalette.danger,
        },
        {
          feedbackId: 'preview_state',
          options: { workspace: ws.target, state: 'failed' },
          style: ButtonPalette.danger,
        },
        dimWhenDisconnected(),
      ],
    };

    presets[id('preview_step_dial')] = {
      type: 'simple',
      name: `${labelPrefix}Preview Slide Dial`,
      style: { text: `${shortTag}PREVIEW\\nDIAL`, size: '14', ...ButtonPalette.idle },
      steps: [
        {
          down: [],
          up: [],
          rotate_left: [{ actionId: 'stepPreviewSlide', options: { workspace: ws.target, delta: -1 } }],
          rotate_right: [{ actionId: 'stepPreviewSlide', options: { workspace: ws.target, delta: 1 } }],
        },
      ],
      feedbacks: [
        {
          feedbackId: 'preview_state',
          options: { workspace: ws.target, state: 'ready' },
          style: ButtonPalette.cued,
        },
        {
          feedbackId: 'preview_state',
          options: { workspace: ws.target, state: 'loading' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'preview_state',
          options: { workspace: ws.target, state: 'blocked' },
          style: ButtonPalette.danger,
        },
        {
          feedbackId: 'preview_state',
          options: { workspace: ws.target, state: 'failed' },
          style: ButtonPalette.danger,
        },
        {
          feedbackId: 'preview_state',
          options: { workspace: ws.target, state: 'idle' },
          style: ButtonPalette.disabled,
        },
        dimWhenDisconnected(),
      ],
    };

    presets[id('playlist_step_dial')] = {
      type: 'simple',
      name: `${labelPrefix}Playlist Cue Dial`,
      style: { text: `${shortTag}PLAYLIST\\nDIAL`, size: '14', ...ButtonPalette.idle },
      steps: [
        {
          down: [],
          up: [],
          rotate_left: [{ actionId: 'stepPlaylistEntry', options: { workspace: ws.target, delta: -1 } }],
          rotate_right: [{ actionId: 'stepPlaylistEntry', options: { workspace: ws.target, delta: 1 } }],
        },
      ],
      feedbacks: [
        {
          feedbackId: 'preview_state',
          options: { workspace: ws.target, state: 'ready' },
          style: ButtonPalette.cued,
        },
        {
          feedbackId: 'preview_state',
          options: { workspace: ws.target, state: 'loading' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'preview_state',
          options: { workspace: ws.target, state: 'blocked' },
          style: ButtonPalette.danger,
        },
        {
          feedbackId: 'preview_state',
          options: { workspace: ws.target, state: 'failed' },
          style: ButtonPalette.danger,
        },
        dimWhenUnavailable('canCuePlaylist'),
        dimWhenDisconnected(),
      ],
    };

    // --- Video Group ---
    presets[id('toggle_video_playback')] = {
      type: 'simple',
      name: `${labelPrefix}Play / Pause Video`,
      style: {
        text: `${shortTag}VIDEO\\n${v(`${ws.varPrefix}_video_time`)} (-${v(`${ws.varPrefix}_video_remaining`)})`,
        size: 'auto',
        ...ButtonPalette.idle,
      },
      steps: [{ down: [{ actionId: 'toggleVideoPlayback', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'playing' },
          style: ButtonPalette.live,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'paused' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'waiting' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'seeking' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'ended' },
          style: ButtonPalette.cued,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'failed' },
          style: ButtonPalette.danger,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'inactive' },
          style: ButtonPalette.disabled,
        },
        dimWhenDisconnected(),
      ],
    };

    presets[id('video_seek_back')] = {
      type: 'simple',
      name: `${labelPrefix}Video Seek -10s`,
      style: { text: `${shortTag}VIDEO\\n-10s`, size: '14', ...ButtonPalette.idle },
      steps: [{ down: [{ actionId: 'stepVideoSeek', options: { workspace: ws.target, deltaSeconds: -10 } }], up: [] }],
      feedbacks: [
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'seeking' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'failed' },
          style: ButtonPalette.danger,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'inactive' },
          style: ButtonPalette.disabled,
        },
        dimWhenDisconnected(),
      ],
    };

    presets[id('video_seek_fwd')] = {
      type: 'simple',
      name: `${labelPrefix}Video Seek +10s`,
      style: { text: `${shortTag}VIDEO\\n+10s`, size: '14', ...ButtonPalette.idle },
      steps: [{ down: [{ actionId: 'stepVideoSeek', options: { workspace: ws.target, deltaSeconds: 10 } }], up: [] }],
      feedbacks: [
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'seeking' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'failed' },
          style: ButtonPalette.danger,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'inactive' },
          style: ButtonPalette.disabled,
        },
        dimWhenDisconnected(),
      ],
    };

    presets[id('video_seek_dial')] = {
      type: 'simple',
      name: `${labelPrefix}Video Seek Dial (5s steps)`,
      style: { text: `${shortTag}VIDEO\\nSEEK`, size: '14', ...ButtonPalette.idle },
      steps: [
        {
          down: [{ actionId: 'toggleVideoPlayback', options: { workspace: ws.target } }],
          up: [],
          rotate_left: [{ actionId: 'stepVideoSeek', options: { workspace: ws.target, deltaSeconds: -5 } }],
          rotate_right: [{ actionId: 'stepVideoSeek', options: { workspace: ws.target, deltaSeconds: 5 } }],
        },
      ],
      feedbacks: [
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'playing' },
          style: ButtonPalette.live,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'paused' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'waiting' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'seeking' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'ended' },
          style: ButtonPalette.cued,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'failed' },
          style: ButtonPalette.danger,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'inactive' },
          style: ButtonPalette.disabled,
        },
        dimWhenDisconnected(),
      ],
    };

    presets[id('toggle_video_mute')] = {
      type: 'simple',
      name: `${labelPrefix}Mute / Unmute Video`,
      style: { text: `${shortTag}VIDEO\\nMUTE`, size: '14', ...ButtonPalette.idle },
      steps: [{ down: [{ actionId: 'toggleVideoMute', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [
        {
          feedbackId: 'video_flag',
          options: { workspace: ws.target, flag: 'muted' },
          style: ButtonPalette.danger,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'inactive' },
          style: ButtonPalette.disabled,
        },
        dimWhenDisconnected(),
      ],
    };

    presets[id('toggle_video_loop')] = {
      type: 'simple',
      name: `${labelPrefix}Toggle Video Loop`,
      style: { text: `${shortTag}VIDEO\\nLOOP`, size: '14', ...ButtonPalette.idle },
      steps: [{ down: [{ actionId: 'toggleVideoLoop', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [
        {
          feedbackId: 'video_flag',
          options: { workspace: ws.target, flag: 'looping' },
          style: ButtonPalette.cued,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'inactive' },
          style: ButtonPalette.disabled,
        },
        dimWhenDisconnected(),
      ],
    };

    presets[id('toggle_video_fill')] = {
      type: 'simple',
      name: `${labelPrefix}Toggle Video Fill Mode`,
      style: { text: `${shortTag}VIDEO\\nFILL`, size: '14', ...ButtonPalette.idle },
      steps: [{ down: [{ actionId: 'toggleVideoFill', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [
        {
          feedbackId: 'video_flag',
          options: { workspace: ws.target, flag: 'fill' },
          style: ButtonPalette.cued,
        },
        {
          feedbackId: 'video_playback_state',
          options: { workspace: ws.target, state: 'inactive' },
          style: ButtonPalette.disabled,
        },
        dimWhenDisconnected(),
      ],
    };

    // --- Backgrounds & Audio Group ---
    presets[id('toggle_bg_visual')] = {
      type: 'simple',
      name: `${labelPrefix}Toggle Background Visual`,
      style: { text: `${shortTag}BG\\nVISUAL`, size: '14', ...ButtonPalette.idle },
      steps: [{ down: [{ actionId: 'toggleBackgroundVisual', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [
        {
          feedbackId: 'background_visual_state',
          options: { workspace: ws.target, state: 'visible' },
          style: ButtonPalette.live,
        },
        {
          feedbackId: 'background_visual_state',
          options: { workspace: ws.target, state: 'hidden' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'background_visual_state',
          options: { workspace: ws.target, state: 'none' },
          style: ButtonPalette.disabled,
        },
        dimWhenUnavailable('canToggleBackgroundVisual'),
        dimWhenDisconnected(),
      ],
    };

    presets[id('clear_bg_visual')] = {
      type: 'simple',
      name: `${labelPrefix}Clear Background Visual`,
      style: { text: `${shortTag}CLEAR\\nBG VIS`, size: '14', ...ButtonPalette.clearAction },
      steps: [{ down: [{ actionId: 'clearBackgroundVisual', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [dimWhenUnavailable('canClearBackgroundVisual'), dimWhenDisconnected()],
    };

    presets[id('toggle_bg_audio')] = {
      type: 'simple',
      name: `${labelPrefix}Play / Pause Background Audio`,
      style: {
        text: `${shortTag}BG AUDIO\\n${v(`${ws.varPrefix}_bg_audio_time`)}`,
        size: '14',
        ...ButtonPalette.idle,
      },
      steps: [{ down: [{ actionId: 'toggleBackgroundAudio', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [
        {
          feedbackId: 'background_audio_state',
          options: { workspace: ws.target, state: 'playing' },
          style: ButtonPalette.live,
        },
        {
          feedbackId: 'background_audio_state',
          options: { workspace: ws.target, state: 'paused' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'background_audio_state',
          options: { workspace: ws.target, state: 'none' },
          style: ButtonPalette.disabled,
        },
        dimWhenDisconnected(),
      ],
    };

    presets[id('stop_bg_audio')] = {
      type: 'simple',
      name: `${labelPrefix}Stop Background Audio`,
      style: { text: `${shortTag}STOP\\nBG AUD`, size: '14', ...ButtonPalette.stopAction },
      steps: [{ down: [{ actionId: 'stopBackgroundAudio', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [dimWhenUnavailable('canStopBackgroundAudio'), dimWhenDisconnected()],
    };

    presets[id('clear_bg_audio')] = {
      type: 'simple',
      name: `${labelPrefix}Clear Background Audio`,
      style: { text: `${shortTag}CLEAR\\nBG AUD`, size: '14', ...ButtonPalette.clearAction },
      steps: [{ down: [{ actionId: 'clearBackgroundAudio', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [dimWhenUnavailable('canClearBackgroundAudio'), dimWhenDisconnected()],
    };

    presets[id('toggle_bg_audio_loop')] = {
      type: 'simple',
      name: `${labelPrefix}Toggle Background Audio Loop`,
      style: { text: `${shortTag}BG AUD\\nLOOP`, size: '14', ...ButtonPalette.idle },
      steps: [{ down: [{ actionId: 'toggleBackgroundAudioLoop', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [
        {
          feedbackId: 'background_audio_looping',
          options: { workspace: ws.target },
          style: ButtonPalette.cued,
        },
        {
          feedbackId: 'background_audio_state',
          options: { workspace: ws.target, state: 'none' },
          style: ButtonPalette.disabled,
        },
        {
          feedbackId: 'recovery_mode',
          options: {},
          style: ButtonPalette.disabled,
        },
        dimWhenDisconnected(),
      ],
    };

    presets[id('bg_audio_vol_dial')] = {
      type: 'simple',
      name: `${labelPrefix}Background Audio Volume Dial`,
      style: {
        text: `${shortTag}BG VOL\\n${v(`${ws.varPrefix}_bg_audio_volume`)}`,
        size: '14',
        ...ButtonPalette.idle,
      },
      steps: [
        {
          down: [{ actionId: 'toggleBackgroundAudio', options: { workspace: ws.target } }],
          up: [],
          rotate_left: [{ actionId: 'adjustBackgroundAudioVolume', options: { workspace: ws.target, delta: -0.05 } }],
          rotate_right: [{ actionId: 'adjustBackgroundAudioVolume', options: { workspace: ws.target, delta: 0.05 } }],
        },
      ],
      feedbacks: [
        {
          feedbackId: 'background_audio_state',
          options: { workspace: ws.target, state: 'playing' },
          style: ButtonPalette.live,
        },
        {
          feedbackId: 'background_audio_state',
          options: { workspace: ws.target, state: 'paused' },
          style: ButtonPalette.attention,
        },
        {
          feedbackId: 'background_audio_state',
          options: { workspace: ws.target, state: 'none' },
          style: ButtonPalette.disabled,
        },
        {
          feedbackId: 'recovery_mode',
          options: {},
          style: ButtonPalette.disabled,
        },
        dimWhenDisconnected(),
      ],
    };

    presets[id('toggle_monitor_audio')] = {
      type: 'simple',
      name: `${labelPrefix}Monitor Audio Locally`,
      style: { text: `${shortTag}LOCAL\\nAUDIO`, size: '14', ...ButtonPalette.idle },
      steps: [{ down: [{ actionId: 'toggleMonitorAudioLocally', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [
        {
          feedbackId: 'monitor_audio_locally',
          options: { workspace: ws.target },
          style: ButtonPalette.live,
        },
        {
          feedbackId: 'recovery_mode',
          options: {},
          style: ButtonPalette.disabled,
        },
        dimWhenDisconnected(),
      ],
    };

    // --- Diagnostics Group ---
    presets[id('dismiss_issue')] = {
      type: 'simple',
      name: `${labelPrefix}Dismiss Workspace Issue`,
      style: {
        text: `${shortTag}ISSUES: ${v(`${ws.varPrefix}_issue_count`)}\\n${v(`${ws.varPrefix}_issue_message`)}`,
        size: 'auto',
        ...ButtonPalette.idle,
      },
      steps: [{ down: [{ actionId: 'dismissIssue', options: { workspace: ws.target } }], up: [] }],
      feedbacks: [
        dimWhenUnavailable('canDismissIssue'),
        {
          feedbackId: 'workspace_has_issue',
          options: { workspace: ws.target },
          style: ButtonPalette.danger,
        },
        dimWhenDisconnected(),
      ],
    };

    presets[id('network_output_blank')] = {
      type: 'simple',
      name: `${labelPrefix}Network Output Blank Warning`,
      style: {
        text: `${shortTag}NET\\nBLANK`,
        size: '14',
        ...ButtonPalette.disabled,
      },
      steps: [{ down: [], up: [] }],
      feedbacks: [
        {
          feedbackId: 'network_output_blank',
          options: { workspace: ws.target },
          style: ButtonPalette.danger,
        },
        dimWhenDisconnected(),
      ],
    };

    const groups: CompanionPresetGroupSimple<EucalyInstanceTypes>[] = [
      {
        id: id('group_program'),
        type: 'simple',
        name: 'Program',
        presets: [
          id('workspace_badge'),
          id('current_slide_status'),
          id('next_slide_status'),
          id('show_slides'),
          id('hide_slides'),
          id('toggle_slides'),
          id('clear_slides'),
          id('stop_workspace'),
          id('clear_all_layers'),
        ],
      },
      {
        id: id('group_slides'),
        type: 'simple',
        name: 'Slides & Preview',
        presets: [
          id('previous_slide'),
          id('next_slide'),
          id('load_preview'),
          id('preview_step_dial'),
          id('playlist_step_dial'),
        ],
      },
      {
        id: id('group_video'),
        type: 'simple',
        name: 'Video',
        presets: [
          id('toggle_video_playback'),
          id('video_seek_back'),
          id('video_seek_fwd'),
          id('video_seek_dial'),
          id('toggle_video_mute'),
          id('toggle_video_loop'),
          id('toggle_video_fill'),
        ],
      },
      {
        id: id('group_backgrounds'),
        type: 'simple',
        name: 'Backgrounds & Audio',
        presets: [
          id('toggle_bg_visual'),
          id('clear_bg_visual'),
          id('toggle_bg_audio'),
          id('stop_bg_audio'),
          id('clear_bg_audio'),
          id('toggle_bg_audio_loop'),
          id('bg_audio_vol_dial'),
          id('toggle_monitor_audio'),
        ],
      },
    ];

    // --- Dynamic Outputs Group ---
    if (ws.outputs.length > 0) {
      const outputPresetIds: string[] = [];
      for (const [oIdx, dest] of ws.outputs.entries()) {
        const oid = id(`output_${oIdx + 1}`);
        const transportTag = dest.transport.kind.toUpperCase();
        presets[oid] = {
          type: 'simple',
          name: `${labelPrefix}Output ${dest.name} (${transportTag})`,
          style: {
            text: `${dest.name}\\n${transportTag}`,
            size: 'auto',
            ...ButtonPalette.idle,
          },
          steps: [{ down: [{ actionId: 'toggleOutputDestination', options: { destinationId: dest.id } }], up: [] }],
          feedbacks: [
            {
              feedbackId: 'output_readiness',
              options: { destinationId: dest.id, group: 'unavailable_action' },
              style: ButtonPalette.disabled,
            },
            {
              feedbackId: 'output_readiness',
              options: { destinationId: dest.id, group: 'active' },
              style: ButtonPalette.live,
            },
            {
              feedbackId: 'output_readiness',
              options: { destinationId: dest.id, group: 'transitioning' },
              style: ButtonPalette.attention,
            },
            {
              feedbackId: 'output_readiness',
              options: { destinationId: dest.id, group: 'error' },
              style: ButtonPalette.danger,
            },
            dimWhenDisconnected(),
          ],
        };
        outputPresetIds.push(oid);
      }
      groups.push({
        id: id('group_outputs'),
        type: 'simple',
        name: 'Outputs',
        presets: outputPresetIds,
      });
    }

    // --- Dynamic Playlist Group ---
    if (ws.playlistItems.length > 0) {
      const playlistPresetIds: string[] = [];
      for (const [pIdx, item] of ws.playlistItems.entries()) {
        const pid = id(`playlist_${pIdx + 1}`);
        presets[pid] = {
          type: 'simple',
          name: `${labelPrefix}Cue ${item.title}`,
          style: {
            text: item.title,
            size: 'auto',
            ...ButtonPalette.idle,
          },
          steps: [
            {
              down: [
                {
                  actionId: 'previewPlaylistEntry',
                  options: { workspace: ws.target, entryId: item.entryId },
                },
              ],
              up: [],
            },
          ],
          feedbacks: [
            {
              feedbackId: 'playlist_entry_state',
              options: { workspace: ws.target, entryId: item.entryId, mode: 'cued' },
              style: ButtonPalette.cued,
            },
            {
              feedbackId: 'playlist_entry_state',
              options: { workspace: ws.target, entryId: item.entryId, mode: 'pending' },
              style: ButtonPalette.attention,
            },
            dimWhenUnavailable('canCuePlaylist'),
            {
              feedbackId: 'playlist_entry_state',
              options: { workspace: ws.target, entryId: item.entryId, mode: 'unavailable' },
              style: ButtonPalette.danger,
            },
            dimWhenDisconnected(),
          ],
        };
        playlistPresetIds.push(pid);
      }
      groups.push({
        id: id('group_playlist'),
        type: 'simple',
        name: 'Playlist',
        presets: playlistPresetIds,
      });
    }

    groups.push({
      id: id('group_diagnostics'),
      type: 'simple',
      name: 'Diagnostics',
      presets: [id('dismiss_issue'), id('network_output_blank')],
    });

    structure.push({
      id: `section_${ws.key}`,
      name: multipleWorkspaces ? `Workspace: ${ws.name}` : ws.name,
      definitions: groups,
    });
  }

  structure.push({
    id: 'section_global',
    name: 'Global',
    definitions: ['stop_all_outputs', 'recovery_mode_status'],
  });

  return { structure, presets };
}
