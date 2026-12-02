// The string Connect builds is exactly the one the shared fixture expects,
// which tools/stephctl/src/pairing.rs parses (contracts/fixtures/pairing/v1.json).
import {readFileSync} from 'node:fs';
import {join} from 'node:path';
import {describe, expect, it} from 'vitest';
import {pairingString} from './pairing';

type Valid = {urls: string[]; string: string; ca_sha256: string; token: string; token_id: string};
const fixture = JSON.parse(readFileSync(join(__dirname, '../../../../../contracts/fixtures/pairing/v1.json'), 'utf8')) as {valid: Valid[]};

describe('pairing string', () => {
  it.each(fixture.valid.map(v => [v.string, v] as const))('builds %s', (_, v) => {
    expect(pairingString({token: v.token, tokenId: v.token_id, urls: v.urls, caSha256: v.ca_sha256})).toBe(v.string);
  });

  it('refuses an enrollment without a .local name or with a malformed URL', () => {
    const base = fixture.valid[0]!;
    const e = {token: base.token, tokenId: base.token_id, caSha256: base.ca_sha256};
    expect(() => pairingString({...e, urls: ['https://192.168.0.229:9443/']})).toThrow();
    expect(() => pairingString({...e, urls: ['https://stephania-4b09.local:9443/', 'http://x/']})).toThrow();
  });
});
