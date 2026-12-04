// What the Software update screen says (docs/UPDATE.md "Updating from the
// network"). The screen is always reachable from the device screen; opening
// it asks the device to look for a newer release, so a release published a
// minute ago is found at once.
import type {SystemUpdate} from '@/shared/device';

export type UpdateAction = {kind: 'check' | 'install'; title: string};

export type UpdateView = {
  /** Installed version, or "Unknown". */
  installed: string;
  title: string;
  detail: string;
  /** Present while something runs: a fraction, or null when it cannot be measured. */
  progress?: number | null;
  /** What the button does now; null while something runs. */
  action: UpdateAction | null;
  /** What the device recorded when the new version did not start. */
  log?: string[];
};

const ACTIVE = new Set<SystemUpdate['state']>(['checking', 'downloading', 'installing', 'rebooting']);

export const isActive = (u: SystemUpdate | undefined) => u !== undefined && ACTIVE.has(u.state);

const mb = (bytes: number) => `${Math.round(bytes / 1_000_000)} MB`;
const CHECK: UpdateAction = {kind: 'check', title: 'Check again'};

export function updateView(u: SystemUpdate): UpdateView {
  const installed = u.current ?? 'Unknown';
  const to = u.latest ? `version ${u.latest}` : 'the new version';
  switch (u.state) {
    case 'idle':
      return {installed, title: 'Not checked yet', detail: 'Look for a newer version of the device software.', action: {kind: 'check', title: 'Check for updates'}};
    case 'checking':
      return {installed, title: 'Checking for updates', detail: 'Asking for the latest release.', progress: null, action: null};
    case 'up_to_date':
      return {installed, title: 'Up to date', detail: `Version ${u.latest ?? installed} is the latest release.`, action: CHECK};
    case 'available':
      return {
        installed, title: `Version ${u.latest} is available`,
        detail: 'The device downloads it and restarts (a few minutes). If the new version does not start, it goes back by itself.',
        action: {kind: 'install', title: `Update to ${u.latest}`},
      };
    case 'downloading':
      return {
        installed, title: `Downloading ${to}`,
        detail: u.size && u.downloaded !== null ? `${mb(u.downloaded)} of ${mb(u.size)}` : 'Starting the download',
        progress: u.size && u.downloaded !== null ? Math.min(1, u.downloaded / u.size) : null, action: null,
      };
    case 'installing':
      return {installed, title: `Installing ${to}`, detail: 'Keep the device powered.', progress: null, action: null};
    case 'rebooting':
      return {installed, title: `Restarting with ${to}`, detail: 'The device is back in about a minute.', progress: null, action: null};
    case 'failed':
      // A log means the new version was installed and tried (docs/UPDATE.md
      // "When a trial fails"); the device is back on the version it had.
      if (u.log) return {installed, title: 'The new version did not start', detail: u.message ?? 'No reason was given.', action: CHECK, log: u.log};
      return {installed, title: 'The update did not finish', detail: u.message ?? 'No reason was given.', action: CHECK};
  }
}
