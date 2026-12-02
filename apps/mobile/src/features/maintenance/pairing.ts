// The pairing string that gives a Mac's stephctl access to a device
// (docs/MAINTENANCE.md, "stephctl pair"). It carries a LAN token issued for
// that computer alone (revocable on its own), the device's addresses and
// the device CA's SHA-256, so stephctl pins the CA without asking anyone to
// compare a fingerprint. Format and examples: contracts/fixtures/pairing/v1.json.
import type {ManagementEnrollment} from '@stephania/provisioning-client';

export const PAIRING_PREFIX = 'stephania-pair:1?';

/** `https://host:port/` or `https://[v6]:port/` → host (v6 without brackets) and port. */
function hostAndPort(url: string): {host: string; port: number} | null {
  const m = /^https:\/\/(\[[0-9a-f:]+\]|[0-9a-z.-]+):(\d{1,5})\/$/i.exec(url);
  if (!m) return null;
  return {host: m[1]!.replace(/^\[|\]$/g, '').toLowerCase(), port: Number(m[2])};
}

/** Builds the pairing string from a fresh enrollment (management.enroll). */
export function pairingString(e: Pick<ManagementEnrollment, 'token' | 'tokenId' | 'urls' | 'caSha256'>): string {
  const parsed = e.urls.map(hostAndPort);
  if (parsed.some(p => p === null)) throw new Error('The device reported an address this app cannot use.');
  const all = parsed as {host: string; port: number}[];
  const name = all.find(p => p.host.endsWith('.local'));
  if (!name) throw new Error('The device reported no .local name.');
  const ips = all.filter(p => p !== name && !p.host.endsWith('.local')).map(p => p.host);
  const parts = [`host=${name.host}`, ...ips.map(ip => `ip=${ip}`), `port=${name.port}`, `ca=${e.caSha256}`, `token=${e.token}`, `id=${e.tokenId}`];
  return PAIRING_PREFIX + parts.join('&');
}
