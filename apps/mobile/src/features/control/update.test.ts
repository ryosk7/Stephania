import {describe, expect, it} from 'vitest';
import type {SystemUpdate} from '@/shared/device';
import {CHECK_EVERY_S, shouldCheck, updateCard} from './update';

const base: SystemUpdate = {state: 'idle', current: '0.2.6', latest: null, size: null, downloaded: null, message: null, at: null};
const at = (state: SystemUpdate['state'], more: Partial<SystemUpdate> = {}): SystemUpdate => ({...base, state, at: 1000, ...more});

describe('update card', () => {
  it('shows nothing while up to date or checking', () => {
    expect(updateCard(undefined, false)).toBeNull();
    expect(updateCard(base, false)).toBeNull();
    expect(updateCard(at('up_to_date', {latest: '0.2.6'}), false)).toBeNull();
    expect(updateCard(at('checking'), false)).toBeNull();
  });

  it('offers a newer release, but not while on air', () => {
    expect(updateCard(at('available', {latest: '0.2.7'}), false)).toMatchObject({kind: 'offer', title: 'Update to 0.2.7'});
    expect(updateCard(at('available', {latest: '0.2.7'}), true)?.detail).toMatch(/Stop the stream first/);
  });

  it('shows download progress in MB', () => {
    expect(updateCard(at('downloading', {latest: '0.2.7', size: 273_000_000, downloaded: 91_000_000}), false))
      .toEqual({kind: 'progress', title: 'Downloading version 0.2.7', detail: '91 MB of 273 MB', fraction: 91 / 273});
    expect(updateCard(at('downloading', {latest: '0.2.7'}), false)).toMatchObject({fraction: null, detail: 'Starting the download'});
  });

  it('says why it failed', () => {
    expect(updateCard(at('failed', {message: 'not enough free space for the update'}), false))
      .toEqual({kind: 'failed', title: 'The update did not finish', detail: 'not enough free space for the update'});
  });
});

describe('when to check', () => {
  it('checks when never checked or the answer is old, never during a run', () => {
    expect(shouldCheck(base, 5000)).toBe(true);
    expect(shouldCheck(at('up_to_date'), 1000 + CHECK_EVERY_S)).toBe(false);
    expect(shouldCheck(at('up_to_date'), 1001 + CHECK_EVERY_S)).toBe(true);
    expect(shouldCheck(at('downloading'), 1_000_000)).toBe(false);
  });
});
