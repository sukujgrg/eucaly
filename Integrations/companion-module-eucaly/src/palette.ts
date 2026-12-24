import { combineRgb } from '@companion-module/base';

export interface ButtonColors {
  readonly bgcolor: number;
  readonly color: number;
}

const WHITE = combineRgb(255, 255, 255);
const BLACK = combineRgb(0, 0, 0);
const DIM_TEXT = combineRgb(115, 122, 138);

/**
 * Closed semantic color palette for all eucaly Companion presets and feedbacks.
 * Every color represents one explicit runtime state across the entire module.
 */
export const ButtonPalette = {
  /** Available, inactive control. */
  idle: { bgcolor: combineRgb(28, 30, 36), color: WHITE },
  /** Capability is false or layer/media is not active. */
  disabled: { bgcolor: combineRgb(20, 22, 26), color: DIM_TEXT },
  /** Active / Live / Playing / Visible / Open & Sending. */
  live: { bgcolor: combineRgb(0, 140, 60), color: WHITE },
  /** Ready / Cued / Selected / Enabled option (Loop, Fill, Standby). */
  cued: { bgcolor: combineRgb(0, 100, 180), color: WHITE },
  /** Background-only program phase. */
  backgroundOnly: { bgcolor: combineRgb(0, 120, 125), color: WHITE },
  /** Attention / Transitioning / Hidden / Cleared / Paused / Loading / Pending Cue. */
  attention: { bgcolor: combineRgb(205, 135, 0), color: BLACK },
  /** Error / Blocked / Issue / Blank on Network / Muted / Display Missing. */
  danger: { bgcolor: combineRgb(190, 35, 35), color: WHITE },
  /** Destructive stop action (idle state). */
  stopAction: { bgcolor: combineRgb(95, 24, 24), color: WHITE },
  /** Destructive clear action (idle state). */
  clearAction: { bgcolor: combineRgb(90, 48, 20), color: WHITE },
} as const satisfies Record<string, ButtonColors>;

export type WorkspaceBadgeName = 'teal' | 'orange' | 'purple' | 'pink';

/**
 * Exhaustive mapping of eucaly's OutputWorkspaceTabBadge colors for multi-workspace visual identity.
 */
export function workspaceBadgeColors(badge: string): ButtonColors {
  switch (badge as WorkspaceBadgeName) {
    case 'teal':
      return { bgcolor: combineRgb(16, 92, 102), color: WHITE };
    case 'orange':
      return { bgcolor: combineRgb(150, 78, 12), color: WHITE };
    case 'purple':
      return { bgcolor: combineRgb(94, 46, 138), color: WHITE };
    case 'pink':
      return { bgcolor: combineRgb(150, 34, 86), color: WHITE };
    default:
      return ButtonPalette.idle;
  }
}

export function formatDurationSeconds(totalSeconds: number): string {
  if (!Number.isFinite(totalSeconds) || totalSeconds <= 0) return '0:00';
  const clamped = Math.floor(totalSeconds);
  const hours = Math.floor(clamped / 3600);
  const minutes = Math.floor((clamped % 3600) / 60);
  const seconds = clamped % 60;
  const secStr = String(seconds).padStart(2, '0');
  if (hours > 0) {
    return `${hours}:${String(minutes).padStart(2, '0')}:${secStr}`;
  }
  return `${minutes}:${secStr}`;
}
