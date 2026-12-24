import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { getConfigFields, resolveConnectionTarget } from '../dist/config.js';
import {
  buildActions,
  buildFeedbacks,
  buildVariableDefinitions,
  destinationChoices,
  findWorkspace,
  snapshotToVariables,
  workspaceChoices,
} from '../dist/definitions.js';
import { ButtonPalette, formatDurationSeconds, workspaceBadgeColors } from '../dist/palette.js';
import { buildPresets } from '../dist/presets.js';

function makeWorkspace(overrides = {}) {
  return {
    workspaceId: '00000000-0000-4000-8000-000000000100',
    name: 'Home',
    badge: 'teal',
    monitorAudioLocally: true,
    programPhase: { state: 'live' },
    currentDeck: {
      isPrepared: true,
      slideCount: 3,
      currentSlideIndex: 0,
      currentSlideTitle: 'Verse 1',
      nextSlideTitle: 'Chorus',
      currentSlideMediaKind: 'lyrics',
      deckFingerprint: '0123456789abcdef',
      matchesAcceptedProgram: true,
    },
    preview: { state: 'loading', selectedSlideIndex: null },
    playlist: {
      items: [
        { entryId: '11111111-1111-4111-8111-111111111111', title: 'Song A', isAvailable: true },
        { entryId: '22222222-2222-4222-8222-222222222222', title: 'Song B', isAvailable: true },
      ],
      cuedEntryId: '11111111-1111-4111-8111-111111111111',
      pendingEntryId: '22222222-2222-4222-8222-222222222222',
    },
    video: {
      state: 'active',
      playback: { state: 'playing' },
      userPaused: false,
      muted: true,
      looping: false,
      fill: true,
    },
    backgroundVisual: { state: 'profileOwned', visible: true },
    backgroundAudio: {
      state: 'loaded',
      name: 'Pad.mp3',
      playback: 'playing',
      looping: true,
      volume: 0.75,
    },
    outputs: [
      {
        id: '33333333-3333-4333-8333-333333333333',
        name: 'Main NDI',
        profileId: '44444444-4444-4444-8444-444444444444',
        profileKind: 'audience',
        enabled: true,
        readiness: 'sending',
        transport: { kind: 'ndi', sourceName: 'eucaly Main' },
        capabilities: {
          canStartNetwork: false,
          canOpenNative: false,
          canOpenConfidence: false,
          canClose: true,
        },
      },
    ],
    issues: [],
    isBlankOnNetworkOutput: true,
    capabilities: {
      canShow: true,
      canHide: true,
      canClear: true,
      canToggleSlides: true,
      canStop: true,
      canNextSlide: true,
      canPreviousSlide: true,
      canLoadPreview: false,
      canToggleVideoPlayback: true,
      canToggleBackgroundVisual: true,
      canClearBackgroundVisual: true,
      canToggleBackgroundAudio: true,
      canStopBackgroundAudio: true,
      canClearBackgroundAudio: true,
      canClearAllLayers: true,
      canDismissIssue: false,
      canCuePlaylist: true,
    },
    ...overrides,
  };
}

test('manifest.json declares Companion 5.0 node22 runtime and matching bonjour_host query', () => {
  const manifestPath = path.resolve(import.meta.dirname, '../companion/manifest.json');
  const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
  assert.equal(manifest.id, 'eucaly');
  assert.equal(manifest.type, 'connection');
  assert.equal(manifest.runtime.type, 'node22');
  assert.equal(manifest.runtime.entrypoint, '../dist/index.js');
  assert.deepEqual(manifest.bonjourQueries.bonjour_host, {
    type: 'eucaly-control',
    protocol: 'tcp',
  });

  const fields = getConfigFields();
  assert.ok(fields.some((f) => f.type === 'bonjour-device' && f.id === 'bonjour_host'));
});

test('resolveConnectionTarget parses bonjour_host (IPv4, bracketed and unbracketed IPv6) and falls back to manual host/port', () => {
  assert.deepEqual(resolveConnectionTarget({ bonjour_host: '192.168.1.50:49500' }), {
    host: '192.168.1.50',
    port: 49500,
  });
  assert.deepEqual(resolveConnectionTarget({ bonjour_host: '[::1]:49500' }), {
    host: '::1',
    port: 49500,
  });
  assert.deepEqual(resolveConnectionTarget({ bonjour_host: '[fe80::1]', port: 49417 }), {
    host: 'fe80::1',
    port: 49417,
  });
  assert.deepEqual(resolveConnectionTarget({ bonjour_host: 'fe80::1', port: 49417 }), {
    host: 'fe80::1',
    port: 49417,
  });
  assert.deepEqual(resolveConnectionTarget({ bonjour_host: '::1' }), {
    host: '::1',
    port: 49417,
  });
  assert.deepEqual(resolveConnectionTarget({ bonjour_host: '   ', host: '127.0.0.1', port: 49417 }), {
    host: '127.0.0.1',
    port: 49417,
  });
  assert.deepEqual(resolveConnectionTarget({ host: '127.0.0.1', port: 49417 }), {
    host: '127.0.0.1',
    port: 49417,
  });
});

test('explicit-state feedbacks, progress variables, and output toggle actions work cleanly', async () => {
  const sent = [];
  const ws = makeWorkspace();
  const snapshot = {
    apiVersion: 1,
    serverInstanceId: 'srv-1',
    revision: 7,
    isInRecoveryMode: false,
    recoveryNotice: null,
    globalBackgroundAudioDestinationId: null,
    isAnyOutputRunning: true,
    capabilities: { canStopAllOutputs: true },
    workspaces: [ws],
  };

  const progress = new Map([
    [
      ws.workspaceId,
      {
        workspaceId: ws.workspaceId,
        videoCurrentSeconds: 65,
        videoDurationSeconds: 180,
        backgroundAudioCurrentSeconds: 30,
        backgroundAudioDurationSeconds: 120,
      },
    ],
  ]);

  const dispatcher = {
    async sendCommand(cmd) {
      sent.push(cmd);
    },
    getSnapshot() {
      return snapshot;
    },
  };

  const actions = buildActions(dispatcher, snapshot);
  await actions.toggleOutputDestination.callback({
    options: { destinationId: '33333333-3333-4333-8333-333333333333' },
  });
  assert.deepEqual(sent[0], { action: 'closeOutput', destinationId: '33333333-3333-4333-8333-333333333333' });

  const feedbacks = buildFeedbacks(dispatcher, snapshot);
  assert.equal(feedbacks.video_playback_state.callback({ options: { workspace: 'primary', state: 'playing' } }), true);
  assert.equal(feedbacks.video_flag.callback({ options: { workspace: 'primary', flag: 'muted' } }), true);
  assert.equal(feedbacks.background_visual_state.callback({ options: { workspace: 'primary', state: 'visible' } }), true);
  assert.equal(feedbacks.background_audio_state.callback({ options: { workspace: 'primary', state: 'playing' } }), true);
  assert.equal(feedbacks.background_audio_looping.callback({ options: { workspace: 'primary' } }), true);
  assert.equal(feedbacks.network_output_blank.callback({ options: { workspace: 'primary' } }), true);
  assert.equal(
    feedbacks.output_readiness.callback({
      options: { destinationId: '33333333-3333-4333-8333-333333333333', group: 'active' },
    }),
    true
  );
  assert.equal(
    feedbacks.workspace_capability.callback({
      options: { workspace: 'primary', capability: 'canLoadPreview', expected: 'false' },
    }),
    true
  );

  const vars = snapshotToVariables(snapshot, progress);
  assert.equal(vars.primary_video_time, '1:05');
  assert.equal(vars.primary_video_remaining, '1:55');
  assert.equal(vars.primary_bg_audio_volume, '75%');
  assert.equal(vars.primary_bg_audio_time, '0:30');
  assert.equal(formatDurationSeconds(3661), '1:01:01');
  assert.notEqual(workspaceBadgeColors('teal').bgcolor, ButtonPalette.idle.bgcolor);
});

test('presets use dynamic connection label, collapsible groups, outputs, and playlist cues', () => {
  const ws2Id = '22222222-2222-4222-8222-222222222222';
  const snapshot = {
    apiVersion: 1,
    serverInstanceId: 'srv-1',
    revision: 2,
    isInRecoveryMode: false,
    recoveryNotice: null,
    globalBackgroundAudioDestinationId: null,
    isAnyOutputRunning: true,
    capabilities: { canStopAllOutputs: true },
    workspaces: [
      makeWorkspace(),
      makeWorkspace({ workspaceId: ws2Id, name: 'Online', badge: 'orange', outputs: [], playlist: { items: [], cuedEntryId: null, pendingEntryId: null } }),
    ],
  };

  assert.ok(workspaceChoices(snapshot).some((c) => c.id === ws2Id));
  assert.ok(destinationChoices(snapshot).some((c) => c.id === '33333333-3333-4333-8333-333333333333'));
  assert.ok(buildVariableDefinitions(snapshot).ws2_video_time);

  const { structure, presets } = buildPresets(snapshot, 'eucalyMain');
  assert.ok(structure.some((s) => s.name === 'Workspace: Home'));
  assert.ok(structure.some((s) => s.name === 'Workspace: Online'));

  // Verify every referenced preset ID inside groups and sections exists
  for (const section of structure) {
    for (const def of section.definitions) {
      if (typeof def === 'string') {
        assert.ok(presets[def], `Missing preset '${def}'`);
      } else {
        for (const pid of def.presets) {
          assert.ok(presets[pid], `Missing grouped preset '${pid}'`);
        }
      }
    }
  }

  // Verify custom connection label is used instead of hardcoded 'eucaly'
  assert.ok(presets.ws1_next_slide.style.text.includes('$(eucalyMain:ws1_slide_index)'));
  // Verify dynamic outputs and playlist presets were generated
  assert.ok(presets.ws1_output_1);
  assert.ok(presets.ws1_playlist_1);
  assert.equal(presets.ws2_show_slides.steps[0].down[0].options.workspace, ws2Id);
});

function resolvePresetColor(preset, snapshot) {
  const dispatcher = {
    async sendCommand() {},
    getSnapshot() {
      return snapshot;
    },
  };
  const feedbacks = buildFeedbacks(dispatcher, snapshot);
  let bgcolor = preset.style.bgcolor;
  let color = preset.style.color;
  for (const fb of preset.feedbacks ?? []) {
    const def = feedbacks[fb.feedbackId];
    assert.ok(def, `Unknown feedbackId '${fb.feedbackId}' in preset '${preset.name}'`);
    if (def.callback({ options: fb.options ?? {} })) {
      if (fb.style?.bgcolor !== undefined) bgcolor = fb.style.bgcolor;
      if (fb.style?.color !== undefined) color = fb.style.color;
    }
  }
  return { bgcolor, color };
}

function makeSnapshot(workspaces = [makeWorkspace()], overrides = {}) {
  return {
    apiVersion: 1,
    serverInstanceId: 'srv-1',
    revision: 1,
    isInRecoveryMode: false,
    recoveryNotice: null,
    globalBackgroundAudioDestinationId: null,
    isAnyOutputRunning: true,
    capabilities: { canStopAllOutputs: true },
    workspaces,
    ...overrides,
  };
}

test('findWorkspace primary does not silently fall back to non-Home workspace', () => {
  const nonHome = makeWorkspace({ workspaceId: '99999999-9999-4999-8999-999999999999', name: 'Online' });
  const snap = makeSnapshot([nonHome]);
  assert.equal(findWorkspace(snap, 'primary'), undefined);
  assert.equal(findWorkspace(snap, 'slot:1')?.workspaceId, nonHome.workspaceId);
});

test('every preset resolves to ButtonPalette.disabled when disconnected (null snapshot)', () => {
  const connectedSnap = makeSnapshot([makeWorkspace()]);
  const { presets } = buildPresets(connectedSnap, 'eucaly');
  for (const [presetId, preset] of Object.entries(presets)) {
    const resolved = resolvePresetColor(preset, null);
    assert.deepEqual(
      resolved,
      ButtonPalette.disabled,
      `Preset '${presetId}' should dim when disconnected`
    );
  }
});

test('program presets reflect standby, backgroundOnly, cleared (visible vs hidden), live, hidden, and stopped', () => {
  const baseSnap = makeSnapshot([makeWorkspace()]);
  const { presets } = buildPresets(baseSnap, 'eucaly');

  const phaseSnap = (programPhase, capOverrides = {}) =>
    makeSnapshot([
      makeWorkspace({
        programPhase,
        capabilities: { ...makeWorkspace().capabilities, ...capOverrides },
      }),
    ]);

  // Live
  assert.deepEqual(resolvePresetColor(presets.ws1_show_slides, phaseSnap({ state: 'live' })), ButtonPalette.live);
  assert.deepEqual(resolvePresetColor(presets.ws1_toggle_slides, phaseSnap({ state: 'live' })), ButtonPalette.live);
  assert.deepEqual(resolvePresetColor(presets.ws1_current_slide_status, phaseSnap({ state: 'live' })), ButtonPalette.live);

  // Hidden
  assert.deepEqual(resolvePresetColor(presets.ws1_hide_slides, phaseSnap({ state: 'hidden' })), ButtonPalette.attention);
  assert.deepEqual(resolvePresetColor(presets.ws1_toggle_slides, phaseSnap({ state: 'hidden' })), ButtonPalette.attention);

  // Cleared with slidesVisible: true vs false
  const clearedVis = phaseSnap({ state: 'cleared', slidesVisible: true });
  assert.deepEqual(resolvePresetColor(presets.ws1_clear_slides, clearedVis), ButtonPalette.attention);
  assert.deepEqual(resolvePresetColor(presets.ws1_hide_slides, clearedVis), ButtonPalette.idle);
  assert.deepEqual(resolvePresetColor(presets.ws1_toggle_slides, clearedVis), ButtonPalette.cued);

  const clearedHid = phaseSnap({ state: 'cleared', slidesVisible: false });
  assert.deepEqual(resolvePresetColor(presets.ws1_clear_slides, clearedHid), ButtonPalette.cued);
  assert.deepEqual(resolvePresetColor(presets.ws1_hide_slides, clearedHid), ButtonPalette.attention);
  assert.deepEqual(resolvePresetColor(presets.ws1_toggle_slides, clearedHid), ButtonPalette.attention);

  // Standby & Background Only
  assert.deepEqual(resolvePresetColor(presets.ws1_current_slide_status, phaseSnap({ state: 'standby' })), ButtonPalette.cued);
  assert.deepEqual(resolvePresetColor(presets.ws1_toggle_slides, phaseSnap({ state: 'standby' })), ButtonPalette.cued);
  assert.deepEqual(
    resolvePresetColor(presets.ws1_current_slide_status, phaseSnap({ state: 'backgroundOnly' })),
    ButtonPalette.backgroundOnly
  );
  assert.deepEqual(
    resolvePresetColor(presets.ws1_toggle_slides, phaseSnap({ state: 'backgroundOnly' })),
    ButtonPalette.backgroundOnly
  );

  // STOP dims when workspace is stopped even if server canStop is true
  assert.deepEqual(resolvePresetColor(presets.ws1_stop_workspace, phaseSnap({ state: 'stopped' })), ButtonPalette.disabled);
  assert.deepEqual(resolvePresetColor(presets.ws1_stop_workspace, phaseSnap({ state: 'live' })), ButtonPalette.stopAction);

  // STOP ALL dims when canStopAllOutputs is false
  assert.deepEqual(
    resolvePresetColor(presets.stop_all_outputs, makeSnapshot([makeWorkspace()], { capabilities: { canStopAllOutputs: false } })),
    ButtonPalette.disabled
  );
  assert.deepEqual(resolvePresetColor(presets.stop_all_outputs, baseSnap), ButtonPalette.danger);
});

test('encoder dials do not run loadPreview on press and order unavailable/failed feedbacks correctly', () => {
  const baseSnap = makeSnapshot([makeWorkspace()]);
  const { presets } = buildPresets(baseSnap, 'eucaly');

  assert.deepEqual(presets.ws1_preview_step_dial.steps[0].down, []);
  assert.deepEqual(presets.ws1_playlist_step_dial.steps[0].down, []);

  // Playlist dial dims when canCuePlaylist is false even if preview is ready
  const readyBlockedSnap = makeSnapshot([
    makeWorkspace({
      preview: { state: 'ready', slideCount: 3, selectedSlideIndex: 0, deckFingerprint: 'abc', notice: null },
      capabilities: { ...makeWorkspace().capabilities, canCuePlaylist: false },
    }),
  ]);
  assert.deepEqual(resolvePresetColor(presets.ws1_playlist_step_dial, readyBlockedSnap), ButtonPalette.disabled);

  // Preview dial shows danger on failed and disabled on idle
  const failedSnap = makeSnapshot([makeWorkspace({ preview: { state: 'failed', message: 'Corrupt' } })]);
  assert.deepEqual(resolvePresetColor(presets.ws1_preview_step_dial, failedSnap), ButtonPalette.danger);
  const idleSnap = makeSnapshot([makeWorkspace({ preview: { state: 'idle' } })]);
  assert.deepEqual(resolvePresetColor(presets.ws1_preview_step_dial, idleSnap), ButtonPalette.disabled);
});

test('playlist item precedence, video/bg audio states, outputs, recovery, network blank, and badge identity', () => {
  const ws = makeWorkspace({
    issues: [{ reason: 'network_failure', destinationId: null, message: 'NDI failed' }],
    isBlankOnNetworkOutput: true,
  });
  const snap = makeSnapshot([ws]);
  const { presets } = buildPresets(snap, 'eucaly');

  // Badge color used on Workspace Label and Next Slide title tile
  assert.deepEqual(resolvePresetColor(presets.ws1_workspace_badge, snap), workspaceBadgeColors('teal'));
  assert.deepEqual(resolvePresetColor(presets.ws1_next_slide_status, snap), workspaceBadgeColors('teal'));

  // Playlist item: pending overrides cued; unavailable overrides all; canCuePlaylist=false dims available item
  const sameItemPendingSnap = makeSnapshot([
    makeWorkspace({
      playlist: {
        items: [{ entryId: '11111111-1111-4111-8111-111111111111', title: 'Song A', isAvailable: true }],
        cuedEntryId: '11111111-1111-4111-8111-111111111111',
        pendingEntryId: '11111111-1111-4111-8111-111111111111',
      },
    }),
  ]);
  assert.deepEqual(resolvePresetColor(presets.ws1_playlist_1, sameItemPendingSnap), ButtonPalette.attention);

  const unavailableSnap = makeSnapshot([
    makeWorkspace({
      playlist: {
        items: [{ entryId: '11111111-1111-4111-8111-111111111111', title: 'Song A', isAvailable: false }],
        cuedEntryId: '11111111-1111-4111-8111-111111111111',
        pendingEntryId: null,
      },
    }),
  ]);
  assert.deepEqual(resolvePresetColor(presets.ws1_playlist_1, unavailableSnap), ButtonPalette.danger);

  // Video seek dial covers paused & failed; BG audio volume dial covers paused
  const videoPausedSnap = makeSnapshot([
    makeWorkspace({
      video: { state: 'active', playback: { state: 'paused' }, userPaused: true, muted: false, looping: false, fill: false },
      backgroundAudio: { state: 'loaded', name: 'Pad.mp3', playback: 'paused', looping: false, volume: 0.5 },
    }),
  ]);
  assert.deepEqual(resolvePresetColor(presets.ws1_video_seek_dial, videoPausedSnap), ButtonPalette.attention);
  assert.deepEqual(resolvePresetColor(presets.ws1_bg_audio_vol_dial, videoPausedSnap), ButtonPalette.attention);

  const videoFailedSnap = makeSnapshot([
    makeWorkspace({
      video: { state: 'active', playback: { state: 'failed', reason: 'decode' }, userPaused: false, muted: false, looping: false, fill: false },
    }),
  ]);
  assert.deepEqual(resolvePresetColor(presets.ws1_video_seek_dial, videoFailedSnap), ButtonPalette.danger);
  assert.deepEqual(resolvePresetColor(presets.ws1_video_seek_fwd, videoFailedSnap), ButtonPalette.danger);

  // Active video stopped & loaded BG audio stopped resolve to idle (distinct from disabled inactive/none)
  const mediaStoppedSnap = makeSnapshot([
    makeWorkspace({
      video: { state: 'active', playback: { state: 'stopped' }, userPaused: false, muted: false, looping: false, fill: false },
      backgroundAudio: { state: 'loaded', name: 'Pad.mp3', playback: 'stopped', looping: false, volume: 0.5 },
    }),
  ]);
  assert.deepEqual(resolvePresetColor(presets.ws1_toggle_video_playback, mediaStoppedSnap), ButtonPalette.idle);
  assert.deepEqual(resolvePresetColor(presets.ws1_video_seek_dial, mediaStoppedSnap), ButtonPalette.idle);
  assert.deepEqual(resolvePresetColor(presets.ws1_toggle_bg_audio, mediaStoppedSnap), ButtonPalette.idle);
  assert.deepEqual(resolvePresetColor(presets.ws1_bg_audio_vol_dial, mediaStoppedSnap), ButtonPalette.idle);

  // Outputs: disabled output dims; stopping output stays amber; displayMissing stays danger
  const disabledOutSnap = makeSnapshot([
    makeWorkspace({
      outputs: [
        {
          ...ws.outputs[0],
          enabled: false,
          readiness: 'closed',
          capabilities: { canStartNetwork: false, canOpenNative: false, canOpenConfidence: false, canClose: false },
        },
      ],
    }),
  ]);
  assert.deepEqual(resolvePresetColor(presets.ws1_output_1, disabledOutSnap), ButtonPalette.disabled);

  const stoppingOutSnap = makeSnapshot([
    makeWorkspace({
      outputs: [
        {
          ...ws.outputs[0],
          enabled: true,
          readiness: 'stopping',
          capabilities: { canStartNetwork: false, canOpenNative: false, canOpenConfidence: false, canClose: false },
        },
      ],
    }),
  ]);
  assert.deepEqual(resolvePresetColor(presets.ws1_output_1, stoppingOutSnap), ButtonPalette.attention);

  const missingDisplaySnap = makeSnapshot([
    makeWorkspace({
      outputs: [
        {
          ...ws.outputs[0],
          enabled: true,
          readiness: 'displayMissing',
          capabilities: { canStartNetwork: false, canOpenNative: false, canOpenConfidence: false, canClose: false },
        },
      ],
    }),
  ]);
  assert.deepEqual(resolvePresetColor(presets.ws1_output_1, missingDisplaySnap), ButtonPalette.danger);

  // Diagnostics: network blank, issue text, recovery mode, and recovery/capability dimming on BG controls
  assert.deepEqual(resolvePresetColor(presets.ws1_network_output_blank, snap), ButtonPalette.danger);
  const vars = snapshotToVariables(snap);
  assert.equal(vars.ws1_issue_message, 'NDI failed');

  const bgVisualBlockedSnap = makeSnapshot([
    makeWorkspace({
      backgroundVisual: { state: 'profileOwned', visible: true },
      capabilities: { ...makeWorkspace().capabilities, canToggleBackgroundVisual: false },
    }),
  ]);
  assert.deepEqual(resolvePresetColor(presets.ws1_toggle_bg_visual, bgVisualBlockedSnap), ButtonPalette.disabled);

  const recoverySnap = makeSnapshot([ws], { isInRecoveryMode: true, recoveryNotice: 'Profiles read-only' });
  assert.deepEqual(resolvePresetColor(presets.recovery_mode_status, recoverySnap), ButtonPalette.danger);
  assert.deepEqual(resolvePresetColor(presets.ws1_toggle_monitor_audio, recoverySnap), ButtonPalette.disabled);
  assert.deepEqual(resolvePresetColor(presets.ws1_bg_audio_vol_dial, recoverySnap), ButtonPalette.disabled);
  assert.deepEqual(resolvePresetColor(presets.ws1_toggle_bg_audio_loop, recoverySnap), ButtonPalette.disabled);
  assert.equal(snapshotToVariables(recoverySnap).recovery_notice, 'Profiles read-only');
});
