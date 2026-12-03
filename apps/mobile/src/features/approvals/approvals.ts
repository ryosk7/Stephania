// What the approval sheet says (docs/AUTH.md "Approvals"). A computer
// (stephctl) keeps no credential and asks for each operation; Connect shows
// the request when it opens and the owner approves it with Face ID.
import type {DeviceApproval} from '@/shared/device';

export type Scope = DeviceApproval['scope'];

/** What the computer will be able to do, as a phrase after "wants to". */
export const SCOPE_TEXT: Record<Scope, string> = {
  status: 'see the device status, metrics and activity log',
  update: 'update the device software',
  maintenance: 'open a maintenance session',
  maintenance_root: 'open a root session (full control of the device)',
};

export const needsCode = (s: Scope) => s === 'maintenance' || s === 'maintenance_root';

/**
 * What Connect copies when it allows a first contact: the device's CA pin,
 * which reaches the Mac through Universal Clipboard. stephctl compares it
 * with the certificate it saw before its token goes anywhere.
 */
export const pinLine = (caSha256: string) => `stephania-pin:${caSha256}`;

export type Request = DeviceApproval & {deviceId: string; deviceName: string};

export type Prompt =
  | {kind: 'approve'; request: Request}
  | {kind: 'conflict'; deviceId: string; deviceName: string; ids: string[]};

/**
 * What to show: a conflict first (both requests were refused, the owner
 * should know someone else tried), then the oldest waiting request.
 * `dismissed` holds conflict ids the owner has already seen.
 */
export function nextPrompt(open: Request[], dismissed: ReadonlySet<string>): Prompt | null {
  const conflicts = open.filter(r => r.state === 'conflict' && !dismissed.has(r.id));
  if (conflicts.length) {
    const first = conflicts[0]!;
    const same = conflicts.filter(r => r.deviceId === first.deviceId);
    return {kind: 'conflict', deviceId: first.deviceId, deviceName: first.deviceName, ids: same.map(r => r.id)};
  }
  const waiting = open.filter(r => r.state === 'pending').sort((a, b) => a.created_at_unix - b.created_at_unix);
  return waiting.length ? {kind: 'approve', request: waiting[0]!} : null;
}
