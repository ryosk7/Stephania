// What the control screen says about updates (docs/UPDATE.md "Updating from
// the network"). Nothing is shown while the device is up to date; there is
// no update screen, only a card that appears when there is something to do.
import type {SystemUpdate} from '@/shared/device';

/** Look for a newer release when the last check is older than this. */
export const CHECK_EVERY_S = 6 * 3600;

export type UpdateCard =
  | {kind: 'offer'; title: string; detail: string}
  | {kind: 'progress'; title: string; detail: string; fraction: number | null}
  | {kind: 'failed'; title: string; detail: string};

const ACTIVE = new Set<SystemUpdate['state']>(['checking', 'downloading', 'installing', 'rebooting']);

export const isActive = (u: SystemUpdate | undefined) => u !== undefined && ACTIVE.has(u.state);

/** Start a check now: never checked, or the last answer is old. */
export function shouldCheck(u: SystemUpdate, nowS: number): boolean {
  if (isActive(u)) return false;
  return u.at === null || nowS - u.at > CHECK_EVERY_S;
}

const mb = (bytes: number) => `${Math.round(bytes / 1_000_000)} MB`;

/** null: nothing to show (up to date, or only checking). */
export function updateCard(u: SystemUpdate | undefined, streaming: boolean): UpdateCard | null {
  if (!u) return null;
  const to = u.latest ? `version ${u.latest}` : 'the new version';
  switch (u.state) {
    case 'available':
      return {
        kind: 'offer',
        title: `Update to ${u.latest}`,
        detail: streaming
          ? 'Stop the stream first. The update restarts the device.'
          : `Installed now ${u.current ?? 'unknown'}. The device downloads it and restarts (a few minutes); if the new version does not start, it goes back by itself.`,
      };
    case 'downloading':
      return {
        kind: 'progress', title: `Downloading ${to}`,
        detail: u.size && u.downloaded !== null ? `${mb(u.downloaded)} of ${mb(u.size)}` : 'Starting the download',
        fraction: u.size && u.downloaded !== null ? Math.min(1, u.downloaded / u.size) : null,
      };
    case 'installing':
      return {kind: 'progress', title: `Installing ${to}`, detail: 'Keep the device powered.', fraction: null};
    case 'rebooting':
      return {kind: 'progress', title: `Restarting with ${to}`, detail: 'The device is back in about a minute.', fraction: null};
    case 'failed':
      return {kind: 'failed', title: 'The update did not finish', detail: u.message ?? 'Try again.'};
    default:
      return null;
  }
}
