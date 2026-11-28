// Pure part of the maintenance code view (tested in code.test.ts).
import {rootCodeSecret, totpCode, totpSecondsLeft} from '@stephania/provisioning-client';
import type {DeviceClock} from '@/shared/device';
import type {ClockSource} from './code-card';

/** An offset older than this is measured again before it is trusted. */
export const CLOCK_FRESH_MS = 5 * 60_000;

export type CodeView =
  | {state: 'locked'; error?: string}
  | {state: 'unlocking'}
  | {state: 'shown'; code: string; rootCode: string; secondsLeft: number; source: ClockSource};

/**
 * The code, the root code and the countdown at phone time `nowMs`, on the
 * device clock if fresh. The root code (from a secret derived from the
 * enrolled one) is the only code that opens a root window
 * (`stephctl ssh --root`, docs/MAINTENANCE.md).
 */
export function codeAt(secret: Uint8Array, nowMs: number, clock: DeviceClock | null): {code: string; rootCode: string; secondsLeft: number; source: ClockSource} {
  const fresh = clock !== null && nowMs - clock.atMs < CLOCK_FRESH_MS && nowMs >= clock.atMs;
  const t = (nowMs + (fresh ? clock.offsetMs : 0)) / 1000;
  return {code: totpCode(secret, t), rootCode: totpCode(rootCodeSecret(secret), t), secondsLeft: totpSecondsLeft(t), source: fresh ? 'device' : 'phone'};
}

