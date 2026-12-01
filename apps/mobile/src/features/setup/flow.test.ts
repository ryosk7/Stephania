// The setup flow's owner-key handling against the real Rust device core:
// a key this phone already holds is never replaced just because a device
// reports UNCLAIMED, and a claim whose answer is lost leaves the phone with
// the key the device stored.
import {spawn, type ChildProcess} from 'node:child_process';
import {randomBytes} from 'node:crypto';
import {mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync} from 'node:fs';
import {connect, type Socket} from 'node:net';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {afterEach, describe, expect, it, vi} from 'vitest';
import {fragment, fromHex, ProvisioningError, toHex, type BleTransport} from '@stephania/provisioning-client';

const bin = process.env.STEPHANIA_PROVISION_BIN;

const store = new Map<string, string>();
vi.mock('expo-secure-store', () => ({
  WHEN_UNLOCKED_THIS_DEVICE_ONLY: 'unlocked-this-device',
  getItemAsync: async (k: string) => store.get(k) ?? null,
  setItemAsync: async (k: string, v: string) => { store.set(k, v); },
  deleteItemAsync: async (k: string) => { store.delete(k); },
}));
vi.mock('expo-crypto', () => ({getRandomBytes: (n: number) => new Uint8Array(randomBytes(n))}));
vi.mock('expo-haptics', () => ({notificationAsync: async () => {}, NotificationFeedbackType: {Success: 'success'}}));
const enrolled: string[] = [];
vi.mock('@/shared/device', () => ({saveEnrollment: async (id: string) => { enrolled.push(id); }}));

/** The device socket, playing the BLE adapter; can lose responses. */
/** `lose`: how many answers to `loseOp` requests to drop. */
const link = {sock: undefined as Socket | undefined, lose: 0, loseOp: '', requests: [] as string[]};
class SocketTransport implements BleTransport {
  private buf = Buffer.alloc(0);
  private waiting: ((b: Buffer) => void)[] = [];
  private n = 0;
  private peer = 'AA:00:00:00:00:01';
  constructor(private readonly sock: Socket) {
    sock.removeAllListeners('data');
    sock.on('data', (d: Buffer) => {
      this.buf = Buffer.concat([this.buf, d]);
      while (this.buf.length >= 4 && this.buf.length >= 4 + this.buf.readUInt32BE(0)) {
        const len = this.buf.readUInt32BE(0), f = this.buf.subarray(4, 4 + len);
        this.buf = this.buf.subarray(4 + len);
        this.waiting.shift()?.(f);
      }
    });
  }
  private call(method: string, params: object): Promise<Record<string, any>> {
    const body = Buffer.from(JSON.stringify({version: 1, request_id: 'f' + ++this.n, method, params}));
    const head = Buffer.alloc(4); head.writeUInt32BE(body.length);
    return new Promise(resolve => { this.waiting.push(f => resolve(JSON.parse(f.toString()))); this.sock.write(Buffer.concat([head, body])); });
  }
  async request(messageId: number, message: Uint8Array): Promise<Uint8Array> {
    const op = JSON.parse(new TextDecoder().decode(message)).op as string;
    link.requests.push(op);
    let last: Record<string, any> = {};
    for (const f of fragment(messageId, message, 20)) last = await this.call('gatt.request', {peer: this.peer, fragment_hex: toHex(f)});
    if (op === link.loseOp && link.lose > 0) { link.lose--; throw new ProvisioningError('response_timeout'); }
    return fromHex(last.result.response_hex);
  }
  async reconnect() {
    await this.call('gatt.disconnect', {peer: this.peer});
    this.peer = this.peer.replace(/..$/, m => String(Number(m) + 1).padStart(2, '0'));
  }
}
vi.mock('./ble/manager', () => ({
  connectTransport: async () => new SocketTransport(link.sock!),
  ensurePermissions: async () => true,
  waitPoweredOn: async () => {},
  disconnect: async () => {},
}));

const {answerBlinks, blinkAgain, finishSetup, openAsOwner, openDevice} = await import('./flow');
const state = await import('./state');

let dir = '', child: ChildProcess | undefined;
/** `wifi`: STEPHANIA_VIRTUAL_WIFI, a saved Wi-Fi the device rejoins by itself ("up", "rejoining:<ms>"). */
async function freshDevice(wifi = '') {
  dir = mkdtempSync(join(tmpdir(), 'stephania-flow-'));
  child = spawn(bin!, [], {env: {...process.env, STEPHANIA_PROVISION_SOCKET: join(dir, 'p.sock'), STEPHANIA_CREDENTIALS_DIR: dir,
    STEPHANIA_NETWORK_BACKEND: 'virtual', STEPHANIA_VIRTUAL_WIFI: wifi, STEPHANIA_PKI_DIR: join(dir, 'pki'), STEPHANIA_MANAGEMENT_TOKENS: join(dir, 'tokens.json'), STEPHANIA_LED: 'none'}, stdio: 'ignore'});
  link.sock = await connectWhenReady(join(dir, 'p.sock'));
  link.lose = 0; link.requests = [];
}
afterEach(() => {
  link.sock?.destroy(); child?.kill(); state.setActive(undefined); store.clear();
  if (dir) rmSync(dir, {recursive: true, force: true});
});

describe.skipIf(!bin)('setup flow owner keys (real device core)', () => {
  it('does not replace a key this phone holds unless the person says so', async () => {
    await freshDevice();
    const old = new Uint8Array(32).fill(7);
    await state.saveOwnerKey('dev-1', old);
    await expect(openDevice('dev-1', 'Stephania-0001')).rejects.toMatchObject({code: 'owner_key_exists'});
    expect(link.requests).not.toContain('pairing.claim');
    expect(await state.loadOwnerKey('dev-1')).toEqual(old);
    // Explicit: "I reset it or rewrote its card".
    expect(await openDevice('dev-1', 'Stephania-0001', {replaceOwnerKey: true})).toMatchObject({confirm: true});
    const key = await state.loadOwnerKey('dev-1');
    expect(key).not.toEqual(old);
    expect(await state.loadPendingOwnerKey('dev-1')).toBeNull();
    expect(await state.activeSession()!.session.scan()).toHaveLength(1);
  });

  it('enrolls nothing until the person counts the blinks the device stored', async () => {
    await freshDevice();
    expect(await openDevice('dev-3', 'Stephania-0003')).toEqual({online: false, confirm: true});
    const active = state.activeSession()!;
    // What the device blinks is what the phone expects.
    const stored = JSON.parse(readFileSync(join(dir, 'ownership.json'), 'utf8')) as {led_blinks: number};
    expect(active.blinks).toBe(stored.led_blinks);
    mkdirSync(join(dir, 'pki'));
    writeFileSync(join(dir, 'pki', 'endpoint.json'), JSON.stringify({host: 'stephania.local', port: 9443, ips: [], urls: [], ca_sha256: 'ab'.repeat(32), not_after_unix: 2e9}));
    await expect(finishSetup()).rejects.toMatchObject({code: 'identity_unconfirmed'});
    expect(await answerBlinks(stored.led_blinks === 2 ? 3 : 2)).toBe(false);
    expect(active.identityConfirmed).toBe(false);
    expect(await blinkAgain()).toBe(false); // this test device has no LED
    expect(await answerBlinks(stored.led_blinks)).toBe(true);
    expect(await state.loadLedCheck('dev-3')).toBeNull();
    expect(await finishSetup()).toBe('dev-3');
  });

  it('keeps the key of a claim whose answer was lost and promotes it once proved', async () => {
    await freshDevice();
    // The device stores the claim, but every answer to it is lost.
    link.loseOp = 'pairing.claim';
    link.lose = 3;
    await expect(openDevice('dev-2', 'Stephania-0002')).rejects.toMatchObject({code: 'response_timeout'});
    expect(link.requests.filter(r => r === 'pairing.claim')).toHaveLength(3);
    expect(await state.loadOwnerKey('dev-2')).toBeNull();
    const pending = await state.loadPendingOwnerKey('dev-2');
    expect(pending).not.toBeNull();
    // The device kept the claim; the next attempt opens it with that key,
    // and the device shows the claim's blink code again (device.identify).
    link.lose = 0;
    expect(await openDevice('dev-2', 'Stephania-0002')).toMatchObject({confirm: true});
    expect(state.activeSession()!.pendingKey).toEqual(pending);
    expect(link.requests).toContain('device.identify');
    const stored = JSON.parse(readFileSync(join(dir, 'ownership.json'), 'utf8')) as {led_blinks: number};
    expect(await answerBlinks(stored.led_blinks)).toBe(true);
    mkdirSync(join(dir, 'pki'));
    writeFileSync(join(dir, 'pki', 'endpoint.json'), JSON.stringify({host: 'stephania.local', port: 9443, ips: [], urls: [], ca_sha256: 'ab'.repeat(32), not_after_unix: 2e9}));
    expect(await finishSetup()).toBe('dev-2');
    expect(enrolled).toContain('dev-2');
    expect(await state.loadOwnerKey('dev-2')).toEqual(pending);
    expect(await state.loadPendingOwnerKey('dev-2')).toBeNull();
  });

  it('does not ask for Wi-Fi again when the device rejoins its saved network after a power-on', async () => {
    // Already up: Wi-Fi setup is skipped.
    await freshDevice('up');
    expect(await openDevice('dev-5', 'Stephania-0005')).toEqual({online: true, confirm: true});
    link.sock?.destroy(); child?.kill(); state.setActive(undefined);
    // Still rejoining when the phone connects: setup waits instead.
    await freshDevice('rejoining:2500');
    const told: string[] = [];
    const started = Date.now();
    expect(await openDevice('dev-6', 'Stephania-0006', {onRejoining: () => told.push('rejoining')})).toEqual({online: true, confirm: true});
    expect(told).toEqual(['rejoining']);
    expect(Date.now() - started).toBeGreaterThanOrEqual(1500);
    expect(link.requests.filter(r => r === 'network.status').length).toBeGreaterThan(1);
  });

  it('reopens an owned device over Bluetooth without the blink code, for Wi-Fi settings', async () => {
    await freshDevice();
    await expect(openAsOwner('dev-4', 'Stephania-0004')).rejects.toMatchObject({code: 'not_owner'});
    // Set up first (claim, count, enroll).
    await openDevice('dev-4', 'Stephania-0004');
    const stored = JSON.parse(readFileSync(join(dir, 'ownership.json'), 'utf8')) as {led_blinks: number};
    expect(await answerBlinks(stored.led_blinks)).toBe(true);
    mkdirSync(join(dir, 'pki'));
    writeFileSync(join(dir, 'pki', 'endpoint.json'), JSON.stringify({host: 'stephania.local', port: 9443, ips: ['10.0.0.7'], urls: [], ca_sha256: 'ab'.repeat(32), not_after_unix: 2e9}));
    expect(await finishSetup()).toBe('dev-4');
    // Later: the owner key alone opens it; it scans, joins, and reports its URLs.
    link.requests = [];
    const active = await openAsOwner('dev-4', 'Stephania-0004');
    expect(active.identityConfirmed).toBe(true);
    expect(link.requests).not.toContain('device.identify');
    expect(await active.session.scan()).toHaveLength(1);
    expect(await active.session.configureWifi({ssid: 'virtual-lab', security: 'wpa-psk', psk: 'password1'})).toBe('CONNECTED');
    expect(await active.session.currentUrls()).toEqual({urls: ['https://stephania.local:9443/', 'https://10.0.0.7:9443/'], caSha256: 'ab'.repeat(32)});
  });
});

/**
 * The socket file appears at bind(), before the service listens, so its
 * existence is not enough: retry ENOENT/ECONNREFUSED until it accepts (≤ 3 s).
 */
async function connectWhenReady(path: string): Promise<Socket> {
  for (let i = 0; ; i++) {
    try {
      return await new Promise<Socket>((resolve, reject) => { const s = connect(path, () => resolve(s)); s.on('error', reject); });
    } catch (e) {
      if (i >= 100 || !['ENOENT', 'ECONNREFUSED'].includes((e as NodeJS.ErrnoException).code ?? '')) throw e;
      await new Promise(r => setTimeout(r, 30));
    }
  }
}
