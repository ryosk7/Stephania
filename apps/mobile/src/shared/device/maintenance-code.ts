// Maintenance codes (docs/MAINTENANCE.md): RFC 6238 codes from the secret
// this phone got at enrollment, computed on the device's clock when it
// could be measured over the LAN. Connect sends one with its approval of a
// maintenance request (docs/AUTH.md "Approvals"); nobody reads or types it.
import {rootCodeSecret, totpCode} from '@stephania/provisioning-client';
import type {DeviceClock} from './client';

/** An offset older than this is measured again before it is trusted. */
export const CLOCK_FRESH_MS = 5 * 60_000;

/**
 * The code and the root code at phone time `nowMs`, on the device clock if
 * fresh. The root code (from a secret derived from the enrolled one) is the
 * only code that opens a root window.
 */
export function codeAt(secret: Uint8Array, nowMs: number, clock: DeviceClock | null): {code: string; rootCode: string; source: 'device' | 'phone'} {
  const fresh = clock !== null && nowMs - clock.atMs < CLOCK_FRESH_MS && nowMs >= clock.atMs;
  const t = (nowMs + (fresh ? clock.offsetMs : 0)) / 1000;
  return {code: totpCode(secret, t), rootCode: totpCode(rootCodeSecret(secret), t), source: fresh ? 'device' : 'phone'};
}
