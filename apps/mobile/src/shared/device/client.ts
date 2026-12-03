// Management API client for an enrolled Stephania (docs/AUTH.md, contracts/openapi.yaml).
// Every request goes through the native pinned client: TLS must chain to a
// CA whose SHA-256 the device delivered sealed over BLE. There is no
// fallback to the system trust store or to plain HTTP. The device serves
// two chains (crate::pki): connections by address get the device CA chain
// (`caSha256`), connections that name it (`<host>.local`, sent as SNI) get
// the PC CA chain (`pcCaSha256`). Enrollments from before the PC CA have
// only `caSha256`; their name URL then fails and the addresses are used.
import {sha256Hex, type ManagementEnrollment} from '@stephania/provisioning-client';

export type NativePinned = {
  request(url: string, method: string, headersJson: string, body: string | null, caSha256: string, timeoutMs: number):
    Promise<{status: number; headers: string; body: string}>;
};

export class DeviceError extends Error {
  constructor(readonly code: string, message: string, readonly status?: number) {
    super(message);
  }
}

export type Status = {state: string; streaming_requested: boolean; last_error: string; program: {scene_id: string; revision: number} | null; engine_restarted?: boolean; /** Unix ms the running native worker started (engine.status), null while none runs. */ native_worker_started_unix_ms?: number | null};
/** Layer of a stored scene (docs/SCENE.md); v1 layers have no `type` (video). */
export type SceneLayer = {
  id: string; type?: 'video' | 'image' | 'color' | 'text' | 'template'; source?: string;
  x: number; y: number; width: number; height: number; visible: boolean; color?: string;
};
export type StoredScene = {id: string; revision: number; document: {name: string; version: number; layers?: SceneLayer[]; canvas?: {background?: string}}};
/** GET /system/update (docs/UPDATE.md "Updating from the network"). */
export type SystemUpdate = {
  state: 'idle' | 'checking' | 'up_to_date' | 'available' | 'downloading' | 'installing' | 'rebooting' | 'failed';
  current: string | null; latest: string | null; size: number | null; downloaded: number | null; message: string | null;
  /** End of the log of a new version that did not start or failed its checks (docs/UPDATE.md "When a trial fails"). */
  log: string[] | null; at: number | null;
};
/** A computer's request for one operation (docs/AUTH.md "Approvals"). */
export type DeviceApproval = {
  id: string; client: string; client_addr: string; scope: 'status' | 'update' | 'maintenance' | 'maintenance_root';
  state: 'pending' | 'approved' | 'denied' | 'conflict'; first_contact: boolean; created_at_unix: number; expires_at_unix: number;
};
export type AudioInput = {id: 'hdmi' | 'mic'; enabled: boolean; device: string; channels: number; gain_db: number; muted: boolean};

export const TIMEOUT_MS = 8000;
/** At most one Bluetooth URL refresh per this interval (it takes seconds and needs the phone nearby). */
export const REFRESH_INTERVAL_MS = 60_000;

/** Device clock minus phone clock, measured at `atMs` (phone time). */
export type DeviceClock = {offsetMs: number; atMs: number};

/**
 * Offset from a response's `Date` header (1 s resolution), against the
 * midpoint of the request. The device may have no RTC battery and no
 * internet, so its clock can be far off; maintenance codes must use it.
 */
export function clockFromHeaders(headersJson: string, sentMs: number, receivedMs: number): DeviceClock | null {
  let date: unknown;
  try { date = (JSON.parse(headersJson) as Record<string, unknown>).date; } catch { return null; }
  const serverMs = typeof date === 'string' ? Date.parse(date) : NaN;
  if (!Number.isFinite(serverMs)) return null;
  const mid = (sentMs + receivedMs) / 2;
  // Date truncates to the second: the true time is on average 0.5 s later.
  return {offsetMs: Math.round(serverMs + 500 - mid), atMs: receivedMs};
}

export class DeviceClient {
  private preferred = 0;
  /** From the last response that carried a Date header. */
  clock: DeviceClock | null = null;

  /** Last time the URLs were asked for again (refreshUrls), to try at most once a minute. */
  private refreshedAt = -Infinity;

  /**
   * `refreshUrls`: when no stored URL answers (mDNS blocked, a new DHCP
   * address, another network), asks the device where it is now (Bluetooth,
   * features/setup/refresh.ts) and tries those URLs once. The pins never
   * change this way.
   */
  constructor(private enrollment: ManagementEnrollment, private readonly native: NativePinned, private readonly now = () => Date.now(),
    private readonly refreshUrls?: () => Promise<string[]>) {
    if (!/^[0-9a-f]{64}$/.test(enrollment.caSha256)) throw new DeviceError('bad_enrollment', 'invalid CA fingerprint');
    if (enrollment.pcCaSha256 !== undefined && !/^[0-9a-f]{64}$/.test(enrollment.pcCaSha256)) throw new DeviceError('bad_enrollment', 'invalid PC CA fingerprint');
    if (!enrollment.urls.length || enrollment.urls.some(u => !u.startsWith('https://'))) throw new DeviceError('bad_enrollment', 'enrollment URLs must be https');
  }

  /** The CA a URL's chain must end in: the PC CA for the device name, else the device CA. */
  pinFor(url: string): string {
    return isNameUrl(url) && this.enrollment.pcCaSha256 ? this.enrollment.pcCaSha256 : this.enrollment.caSha256;
  }

  /** URL that answered last (shown to the user, e.g. for "open on PC"). */
  get baseUrl(): string {
    return this.enrollment.urls[this.preferred]!;
  }

  async call<T>(path: string, method = 'GET', body?: unknown): Promise<T> {
    const res = await this.send('/api/v1' + path, method, body, 'application/json');
    if (res.status === 204) return undefined as T;
    let data: unknown;
    try { data = res.body ? JSON.parse(res.body) : undefined; } catch { data = undefined; }
    if (res.status >= 400) {
      const err = (data as {error?: {code?: string; message?: string}} | undefined)?.error;
      throw new DeviceError(err?.code ?? 'http_' + res.status, err?.message ?? 'request failed', res.status);
    }
    return data as T;
  }

  /**
   * The PC CA certificate (DER), fetched over the pinned connection and
   * checked against the fingerprint delivered over BLE when there is one.
   * Connect shares this file with the PC, so the PC never has to trust a
   * download from the network (docs/AUTH.md).
   */
  async pcCertificate(): Promise<{der: Uint8Array; sha256: string}> {
    const res = await this.send('/ca.pem', 'GET', undefined, 'application/x-pem-file');
    if (res.status !== 200) throw new DeviceError('http_' + res.status, 'the device has no PC certificate yet', res.status);
    const der = pemToDer(res.body);
    if (!der) throw new DeviceError('bad_certificate', 'the device sent no certificate');
    const sha256 = sha256Hex(der);
    if (this.enrollment.pcCaSha256 && sha256 !== this.enrollment.pcCaSha256) throw new DeviceError('bad_certificate', 'the PC certificate does not match the one this phone enrolled');
    if (sha256 === this.enrollment.caSha256) throw new DeviceError('bad_certificate', 'the device offered its pinned CA for PCs');
    return {der, sha256};
  }

  private async send(path: string, method: string, body: unknown, accept: string) {
    try {
      return await this.sendTo(path, method, body, accept);
    } catch (e) {
      if (!(e instanceof DeviceError) || e.code !== 'unreachable' || !this.refreshUrls || this.now() - this.refreshedAt < REFRESH_INTERVAL_MS) throw e;
      this.refreshedAt = this.now();
      let urls: string[];
      try {
        urls = await this.refreshUrls();
      } catch (r) {
        throw new DeviceError('unreachable', `${e.message}. Asking the device over Bluetooth did not work either (${r instanceof Error ? r.message : String(r)}).`);
      }
      if (!urls.length || urls.some(u => !u.startsWith('https://'))) throw e;
      this.enrollment = {...this.enrollment, urls};
      this.preferred = 0;
      return this.sendTo(path, method, body, accept);
    }
  }

  private async sendTo(path: string, method: string, body: unknown, accept: string) {
    const urls = this.enrollment.urls;
    let lastError: unknown;
    // Try the URL that worked last first, then the others (name, then addresses).
    const order = [this.preferred, ...urls.map((_, i) => i).filter(i => i !== this.preferred)];
    for (const i of order) {
      const url = urls[i]!.replace(/\/$/, '') + path;
      const headers: Record<string, string> = {Authorization: 'Bearer ' + this.enrollment.token, Accept: accept};
      if (body !== undefined) headers['Content-Type'] = 'application/json';
      let res;
      const sent = this.now();
      try {
        res = await this.native.request(url, method, JSON.stringify(headers), body === undefined ? null : JSON.stringify(body), this.pinFor(urls[i]!), TIMEOUT_MS);
      } catch (e) {
        // Network or TLS failure: another address may work; never weaken trust.
        lastError = e;
        continue;
      }
      this.preferred = i;
      this.clock = clockFromHeaders(res.headers, sent, this.now()) ?? this.clock;
      return res;
    }
    throw new DeviceError('unreachable', `Cannot reach the Stephania device (${String((lastError as Error)?.message ?? lastError)})`);
  }

  status = () => this.call<Status>('/status');
  start = () => this.call<{accepted: boolean}>('/stream/start', 'POST');
  stop = () => this.call<{accepted: boolean}>('/stream/stop', 'POST');
  scenes = () => this.call<StoredScene[]>('/scenes');
  transition = (scene_id: string, revision: number, fadeMs?: number) =>
    this.call<{scene_id: string; revision: number}>('/program/transition', 'POST',
      fadeMs ? {scene_id, revision, transition: {type: 'fade', duration_ms: fadeMs}} : {scene_id, revision});
  audio = () => this.call<{stored: AudioInput[]; engine: unknown}>('/audio');
  setMuted = (id: AudioInput['id'], muted: boolean) => this.call<{stored: AudioInput[]; applied: boolean}>('/audio', 'PUT', {inputs: [{id, muted}]});
  // Phone camera session (docs/PHONE.md): non-trickle SDP offer/answer.
  cameraOffer = (sdp: string, tracks: Record<string, 'rear' | 'front'>, replace = false) =>
    this.call<{sdp: string}>('/cameras/session/offer', 'POST', replace ? {sdp, tracks, replace: true} : {sdp, tracks});
  cameraSession = () => this.call<{state: string; access_units?: number; dropped?: number}>('/cameras/session');
  cameraClose = () => this.call<void>('/cameras/session', 'DELETE');
  updateStatus = () => this.call<SystemUpdate>('/system/update');
  checkForUpdate = () => this.call<SystemUpdate>('/system/update/check', 'POST');
  installUpdate = () => this.call<SystemUpdate>('/system/update', 'POST');
  approvals = () => this.call<DeviceApproval[]>('/approvals');
  approve = (id: string, code?: string) => this.call<DeviceApproval>(`/approvals/${id}/approve`, 'POST', code ? {code} : {});
  deny = (id: string) => this.call<DeviceApproval>(`/approvals/${id}/deny`, 'POST', {});
  /** Any cheap authenticated call, to measure the device clock. */
  syncClock = async () => { await this.call<unknown>('/capabilities'); return this.clock; };
}

/** "ab12…" → "AB12 CD34 …" for comparing fingerprints by eye. */
export function formatFingerprint(hex: string): string {
  return (hex.toUpperCase().match(/.{1,4}/g) ?? []).join(' ');
}

/** `https://<label>.local[:port]/`: the URL whose chain is the PC CA's. */
export function isNameUrl(url: string): boolean {
  return /^https:\/\/[a-z0-9-]+\.local(:\d+)?\//i.test(url);
}

/** DER of the first certificate in a PEM text, or null. */
export function pemToDer(pem: string): Uint8Array | null {
  const m = /-----BEGIN CERTIFICATE-----([A-Za-z0-9+/=\s]+)-----END CERTIFICATE-----/.exec(pem);
  if (!m) return null;
  try {
    const bin = atob(m[1]!.replace(/\s+/g, ''));
    const out = Uint8Array.from(bin, c => c.charCodeAt(0));
    return out.length ? out : null;
  } catch {
    return null;
  }
}
