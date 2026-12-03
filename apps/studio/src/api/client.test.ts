import {describe, expect, it} from 'vitest';
import {ApiError, createClient} from './client';

const respond = (status: number, body?: unknown) => async () =>
  new Response(body === undefined ? null : JSON.stringify(body), {status, headers: {'Content-Type': 'application/json'}});

describe('api client', () => {
  it('sends bearer token and JSON body', async () => {
    let seen: {url: string; init?: RequestInit} | undefined;
    const c = createClient(() => ({token: 'tok'}), async (url, init) => { seen = {url, init}; return respond(200, {id: 'lt', revision: 2, document: {}})(); });
    await c.saveScene('lt', 1, {version: 1, name: 'LT', layers: []});
    expect(seen?.url).toBe('/api/v1/scenes/lt');
    expect(seen?.init?.method).toBe('PUT');
    expect((seen?.init?.headers as Record<string, string>).Authorization).toBe('Bearer tok');
    expect(JSON.parse(String(seen?.init?.body))).toEqual({revision: 1, document: {version: 1, name: 'LT', layers: []}});
  });
  it('cookie sessions send CSRF on writes only, never an Authorization header', async () => {
    const seen: RequestInit[] = [];
    const c = createClient(() => ({csrf: 'c5rf'}), async (_url, init) => { seen.push(init!); return respond(200, [])(); });
    await c.scenes();
    await c.createScene('Talk');
    const h = seen.map(i => i.headers as Record<string, string>);
    expect(h[0]).not.toHaveProperty('X-CSRF-Token');
    expect(h[1]!['X-CSRF-Token']).toBe('c5rf');
    expect(h.every(x => !('Authorization' in x))).toBe(true);
    expect(seen.every(i => i.credentials === 'same-origin')).toBe(true);
  });
  it('raises the error envelope', async () => {
    const c = createClient(() => ({token: 't'}), respond(501, {error: {code: 'not_implemented', message: 'Program unchanged', request_id: 'abc'}}));
    const e = await c.transition('lt', 1).catch(x => x);
    expect(e).toBeInstanceOf(ApiError);
    expect([e.status, e.code, e.requestId]).toEqual([501, 'not_implemented', 'abc']);
  });
  it('handles non-JSON errors and 204', async () => {
    const e = await createClient(() => ({token: 't'}), async () => new Response('<h1>x</h1>', {status: 502})).status().catch(x => x);
    expect(e.code).toBe('http_502');
    await expect(createClient(() => ({token: 't'}), respond(204)).deleteScene('lt', 1)).resolves.toBeUndefined();
  });
  it('lists and revokes enrolled tokens', async () => {
    const seen: {url: string; method?: string}[] = [];
    const c = createClient(() => ({token: 't'}), async (url, init) => { seen.push({url, method: init?.method}); return (url.endsWith('true') ? respond(200, {revoked: 2}) : respond(204))(); });
    await c.revokeLanToken('0a1b2c3d');
    await expect(c.revokeAllLanTokens(true)).resolves.toEqual({revoked: 2});
    expect(seen).toEqual([
      {url: '/api/v1/credentials/lan-tokens/0a1b2c3d', method: 'DELETE'},
      {url: '/api/v1/credentials/lan-tokens?keep_current=true', method: 'DELETE'},
    ]);
  });
  it('builds telemetry and activity queries, leaving out unset values', async () => {
    const urls: string[] = [];
    const c = createClient(() => ({token: 't'}), async u => { urls.push(u); return respond(200, {entries: []})(); });
    await c.telemetrySeries(['cpu.percent', 'net.wlan0.rx_bps'], '6h');
    await c.activity();
    await c.activity({limit: 50, before: 120, kind: 'stream.'});
    await c.activity({limit: 50, kind: undefined});
    expect(urls).toEqual([
      '/api/v1/telemetry/series?metrics=cpu.percent%2Cnet.wlan0.rx_bps&range=6h',
      '/api/v1/activity',
      '/api/v1/activity?limit=50&before=120&kind=stream.',
      '/api/v1/activity?limit=50',
    ]);
  });
  it('escapes ids', async () => {
    let url = '';
    await createClient(() => ({token: 't'}), async u => { url = u; return respond(200, [])(); }).revisions('a/b');
    expect(url).toBe('/api/v1/scenes/a%2Fb/revisions');
  });
});
