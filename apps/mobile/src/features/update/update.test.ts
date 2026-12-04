import {describe, expect, it} from 'vitest';
import type {SystemUpdate} from '@/shared/device';
import {isActive, updateView} from './update';

const base: SystemUpdate = {state: 'idle', current: '0.2.7', latest: null, size: null, downloaded: null, message: null, log: null, at: null};
const at = (state: SystemUpdate['state'], more: Partial<SystemUpdate> = {}): SystemUpdate => ({...base, state, at: 1000, ...more});
const states: SystemUpdate['state'][] = ['idle', 'checking', 'up_to_date', 'available', 'downloading', 'installing', 'rebooting', 'failed'];

describe('software update screen', () => {
  it('always shows the installed version', () => {
    for (const s of states) expect(updateView(at(s)).installed).toBe('0.2.7');
    expect(updateView({...base, current: null}).installed).toBe('Unknown');
  });

  it('offers a button exactly when nothing runs', () => {
    for (const s of states) expect(updateView(at(s, {latest: '0.2.9'})).action === null).toBe(isActive(at(s)));
  });

  it('can always check again when idle, up to date or failed', () => {
    expect(updateView(base).action).toEqual({kind: 'check', title: 'Check for updates'});
    expect(updateView(at('up_to_date', {latest: '0.2.7'}))).toMatchObject({title: 'Up to date', action: {kind: 'check'}});
    expect(updateView(at('failed', {message: 'not enough free space'}))).toMatchObject({detail: 'not enough free space', action: {kind: 'check'}});
  });

  it('says when the new version was tried and did not start, with its log', () => {
    const v = updateView(at('failed', {latest: '0.2.12', message: 'Version 0.2.12: the new version did not finish starting', log: ['Kernel panic']}));
    expect(v).toMatchObject({title: 'The new version did not start', detail: 'Version 0.2.12: the new version did not finish starting', log: ['Kernel panic'], action: {kind: 'check'}});
    expect(updateView(at('failed', {message: 'the download failed'})).log).toBeUndefined();
  });

  it('installs a newer release', () => {
    expect(updateView(at('available', {latest: '0.2.9'})))
      .toMatchObject({title: 'Version 0.2.9 is available', action: {kind: 'install', title: 'Update to 0.2.9'}});
  });

  it('shows download progress in MB', () => {
    expect(updateView(at('downloading', {latest: '0.2.9', size: 273_000_000, downloaded: 91_000_000})))
      .toMatchObject({title: 'Downloading version 0.2.9', detail: '91 MB of 273 MB', progress: 91 / 273});
    expect(updateView(at('downloading', {latest: '0.2.9'}))).toMatchObject({detail: 'Starting the download', progress: null});
  });
});
