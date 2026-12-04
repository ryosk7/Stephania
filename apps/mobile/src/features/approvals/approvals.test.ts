import {describe, expect, it} from 'vitest';
import {nextPrompt, needsCode, pinLine, SCOPE_TEXT, type Request} from './approvals';

const req = (id: string, more: Partial<Request> = {}): Request => ({
  id, client: 'MacBook-Pro', client_addr: '192.168.0.10', scope: 'update', state: 'pending', first_contact: false,
  created_at_unix: 100, expires_at_unix: 220, deviceId: 'd1', deviceName: 'Stephania', ...more,
});

describe('approval prompt', () => {
  it('shows nothing when nothing waits', () => {
    expect(nextPrompt([], new Set())).toBeNull();
    expect(nextPrompt([req('a', {state: 'approved'})], new Set())).toBeNull();
  });

  it('shows the oldest waiting request', () => {
    expect(nextPrompt([req('b', {created_at_unix: 200}), req('a')], new Set())).toEqual({kind: 'approve', request: req('a')});
  });

  it('warns about a conflict before anything else, once', () => {
    const open = [req('p'), req('c1', {state: 'conflict'}), req('c2', {state: 'conflict'}), req('c3', {state: 'conflict', deviceId: 'd2'})];
    expect(nextPrompt(open, new Set())).toEqual({kind: 'conflict', deviceId: 'd1', deviceName: 'Stephania', ids: ['c1', 'c2']});
    expect(nextPrompt(open, new Set(['c1', 'c2']))).toMatchObject({kind: 'conflict', deviceId: 'd2', ids: ['c3']});
    expect(nextPrompt(open, new Set(['c1', 'c2', 'c3']))).toMatchObject({kind: 'approve', request: {id: 'p'}});
  });

  it('names every scope and asks for the code only for maintenance', () => {
    for (const s of ['status', 'update', 'maintenance', 'maintenance_root'] as const) expect(SCOPE_TEXT[s]).not.toBe('');
    expect([needsCode('status'), needsCode('update'), needsCode('maintenance'), needsCode('maintenance_root')]).toEqual([false, false, true, true]);
  });

  it('hands a first contact the pin stephctl expects', () => {
    expect(pinLine('ab'.repeat(32))).toBe(`stephania-pin:${'ab'.repeat(32)}`);
  });
});
