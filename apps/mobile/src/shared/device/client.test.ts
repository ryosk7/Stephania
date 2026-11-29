import {describe, expect, it} from 'vitest';
import {sha256Hex} from '@stephania/provisioning-client';
import {clockFromHeaders, DeviceClient, DeviceError, formatFingerprint, isNameUrl, pemToDer, type NativePinned} from './client';

const PIN = 'ab'.repeat(32);
const enrollment = {token: 't3b_' + '0'.repeat(64), tokenId: 'x', urls: ['https://stephania.local:9443/', 'https://192.168.1.20:9443/'], caSha256: PIN};

function fake(plan: Record<string, (body: string | null) => {status: number; body: string} | Error>) {
  const calls: {url: string; method: string; headers: Record<string, string>; pin: string}[] = [];
  const native: NativePinned = {
    async request(url, method, headersJson, body, pin) {
      calls.push({url, method, headers: JSON.parse(headersJson), pin});
      const host = new URL(url).host;
      const r = plan[host]?.(body) ?? new Error('unreachable host');
      if (r instanceof Error) throw r;
      return {...r, headers: '{}'};
    },
  };
  return {native, calls};
}

describe('DeviceClient', () => {
  it('sends the enrolled token with the pin and falls back to the next address', async () => {
    const {native, calls} = fake({
      'stephania.local:9443': () => new Error('mDNS name not resolvable'),
      '192.168.1.20:9443': () => ({status: 200, body: JSON.stringify({state: 'idle', program: null})}),
    });
    const c = new DeviceClient(enrollment, native);
    expect((await c.status()).state).toBe('idle');
    expect(calls.map(x => x.url)).toEqual(['https://stephania.local:9443/api/v1/status', 'https://192.168.1.20:9443/api/v1/status']);
    expect(calls.every(x => x.pin === PIN && x.headers.Authorization === 'Bearer ' + enrollment.token)).toBe(true);
    // The address that worked is tried first next time.
    await c.status();
    expect(calls.at(-1)!.url).toBe('https://192.168.1.20:9443/api/v1/status');
    expect(c.baseUrl).toBe('https://192.168.1.20:9443/');
  });

  it('maps the error envelope and does not retry HTTP errors on other addresses', async () => {
    const {native, calls} = fake({'stephania.local:9443': () => ({status: 409, body: JSON.stringify({error: {code: 'program_inactive', message: 'no stream'}})})});
    const e = await new DeviceClient(enrollment, native).transition('lt', 3).catch(x => x);
    expect(e).toBeInstanceOf(DeviceError);
    expect([e.code, e.status]).toEqual(['program_inactive', 409]);
    expect(calls).toHaveLength(1);
  });

  it('sends JSON bodies (fade transition, audio mute)', async () => {
    const bodies: (string | null)[] = [];
    const {native} = fake({'stephania.local:9443': b => { bodies.push(b); return {status: 200, body: '{}'}; }});
    const c = new DeviceClient(enrollment, native);
    await c.transition('lt', 3, 500);
    await c.setMuted('mic', true);
    expect(bodies.map(b => JSON.parse(b!))).toEqual([
      {scene_id: 'lt', revision: 3, transition: {type: 'fade', duration_ms: 500}},
      {inputs: [{id: 'mic', muted: true}]},
    ]);
  });

  it('fails closed when every address fails and refuses non-https enrollments', async () => {
    const {native} = fake({});
    await expect(new DeviceClient(enrollment, native).status()).rejects.toMatchObject({code: 'unreachable'});
    expect(() => new DeviceClient({...enrollment, urls: ['http://stephania.local/']}, native)).toThrow(DeviceError);
    expect(() => new DeviceClient({...enrollment, caSha256: 'nope'}, native)).toThrow(DeviceError);
  });

  it('pins the PC CA for the device name and the device CA for addresses', async () => {
    const PC = 'cd'.repeat(32);
    const {native, calls} = fake({
      'stephania.local:9443': () => new Error('TLS'),
      '192.168.1.20:9443': () => ({status: 200, body: '{}'}),
    });
    await new DeviceClient({...enrollment, pcCaSha256: PC}, native).status();
    expect(calls.map(c => c.pin)).toEqual([PC, PIN]);
    // An enrollment from before the PC CA pins the device CA everywhere.
    expect(new DeviceClient(enrollment, native).pinFor('https://stephania.local:9443/')).toBe(PIN);
    expect(isNameUrl('https://stephania-ab12.local:9443/')).toBe(true);
    expect(isNameUrl('https://192.168.1.20:9443/')).toBe(false);
    expect(isNameUrl('https://[fd00::5]:9443/')).toBe(false);
    expect(() => new DeviceClient({...enrollment, pcCaSha256: 'x'}, native)).toThrow(DeviceError);
  });

  it('fetches the PC certificate over the pinned connection and checks it', async () => {
    const der = Uint8Array.from({length: 300}, (_, i) => (i * 31) & 0xff);
    const pem = `-----BEGIN CERTIFICATE-----\n${Buffer.from(der).toString('base64').replace(/.{64}/g, '$&\n')}\n-----END CERTIFICATE-----\n`;
    expect(pemToDer(pem)).toEqual(der);
    expect(pemToDer('nothing')).toBeNull();
    const {native, calls} = fake({'stephania.local:9443': () => ({status: 200, body: pem})});
    const got = await new DeviceClient({...enrollment, pcCaSha256: sha256Hex(der)}, native).pcCertificate();
    expect(got).toEqual({der, sha256: sha256Hex(der)});
    expect(calls[0]!.url).toBe('https://stephania.local:9443/ca.pem');
    await expect(new DeviceClient({...enrollment, pcCaSha256: 'ef'.repeat(32)}, native).pcCertificate()).rejects.toMatchObject({code: 'bad_certificate'});
    // Older enrollment: trusted because the connection was pinned; never the pinned CA itself.
    expect((await new DeviceClient(enrollment, native).pcCertificate()).sha256).toBe(sha256Hex(der));
    await expect(new DeviceClient({...enrollment, caSha256: sha256Hex(der)}, native).pcCertificate()).rejects.toMatchObject({code: 'bad_certificate'});
  });

  it('formats fingerprints for comparison', () => {
    expect(formatFingerprint('ab12cd34ef')).toBe('AB12 CD34 EF');
  });

  it('measures the device clock from the Date header', async () => {
    let t = 1_000_000;
    const native: NativePinned = {
      async request() {
        t += 200; // round trip 200 ms
        return {status: 200, body: '{}', headers: JSON.stringify({date: new Date(1_000_000 + 90_000).toUTCString()})};
      },
    };
    const c = new DeviceClient(enrollment, native, () => t);
    expect(c.clock).toBeNull();
    const clock = await c.syncClock();
    // Device is 90 s ahead: server 1,090,000 (+500 for truncation) vs midpoint 1,000,100.
    expect(clock).toEqual({offsetMs: 90_400, atMs: 1_000_200});
    expect(clockFromHeaders('{}', 0, 0)).toBeNull();
    expect(clockFromHeaders('{"date":"nonsense"}', 0, 0)).toBeNull();
    expect(clockFromHeaders('not json', 0, 0)).toBeNull();
  });

  it('asks the device where it is when no stored URL answers, once a minute at most', async () => {
    const {native, calls} = fake({'10.0.0.7:9443': () => ({status: 200, body: JSON.stringify({state: 'idle', program: null})})});
    let now = 0, asked = 0;
    const c = new DeviceClient(enrollment, native, () => now, async () => { asked++; return ['https://10.0.0.7:9443/']; });
    expect((await c.status()).state).toBe('idle');
    expect(asked).toBe(1);
    expect(calls.map(x => x.url)).toEqual([
      'https://stephania.local:9443/api/v1/status', 'https://192.168.1.20:9443/api/v1/status', 'https://10.0.0.7:9443/api/v1/status']);
    expect(calls.at(-1)!.pin).toBe(PIN);
    expect(c.baseUrl).toBe('https://10.0.0.7:9443/');

    // The new address stops answering too: asked again only after a minute.
    const {native: down} = fake({});
    const d = new DeviceClient(enrollment, down, () => now, async () => { asked++; return ['https://10.0.0.8:9443/']; });
    asked = 0;
    await expect(d.status()).rejects.toMatchObject({code: 'unreachable'});
    await expect(d.status()).rejects.toMatchObject({code: 'unreachable'});
    expect(asked).toBe(1);
    now += 60_000;
    await expect(d.status()).rejects.toMatchObject({code: 'unreachable'});
    expect(asked).toBe(2);
  });

  it('reports a failed Bluetooth refresh and never asks for HTTP errors', async () => {
    const {native} = fake({});
    const c = new DeviceClient(enrollment, native, () => 0, async () => { throw new Error('Turn Bluetooth on.'); });
    await expect(c.status()).rejects.toThrow(/Bluetooth did not work either \(Turn Bluetooth on\.\)/);
    let asked = 0;
    const {native: refusing} = fake({'stephania.local:9443': () => ({status: 401, body: '{}'})});
    const r = new DeviceClient(enrollment, refusing, () => 0, async () => { asked++; return []; });
    await expect(r.status()).rejects.toMatchObject({code: 'http_401'});
    expect(asked).toBe(0);
  });
});
