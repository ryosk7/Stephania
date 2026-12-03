// Requests from computers, for every enrolled device, while Connect is in
// the foreground (docs/AUTH.md "Approvals"). There are no push
// notifications: the owner opens Connect after running stephctl, so the
// first look happens at once when the app becomes active, then every few
// seconds while it stays open.
import PinnedFetch from '@modules/stephania-pinned-fetch';
import {useCallback, useEffect, useRef, useState} from 'react';
import {AppState} from 'react-native';
import {DeviceClient, enrolledDevices, loadEnrollment} from '@/shared/device';
import type {Request} from './approvals';

const EVERY_MS = 3000;

export function useApprovals() {
  const [open, setOpen] = useState<Request[]>([]);
  const clients = useRef(new Map<string, DeviceClient>());

  const client = useCallback(async (deviceId: string) => {
    let c = clients.current.get(deviceId);
    if (!c) {
      const e = await loadEnrollment(deviceId);
      if (!e) return null;
      // No Bluetooth fallback here: a background look must never start a
      // Bluetooth search; screens that need the device do that.
      c = new DeviceClient(e, PinnedFetch);
      clients.current.set(deviceId, c);
    }
    return c;
  }, []);

  const look = useCallback(async () => {
    const devices = await enrolledDevices().catch(() => []);
    const found = await Promise.all(devices.map(async d => {
      const c = await client(d.deviceId).catch(() => null);
      // A device that is off or on another network has nothing to ask.
      const list = c ? await c.approvals().catch(() => []) : [];
      return list.map(a => ({...a, deviceId: d.deviceId, deviceName: d.name}));
    }));
    setOpen(found.flat());
  }, [client]);

  useEffect(() => {
    let timer: ReturnType<typeof setInterval> | undefined;
    // Enrollments may have changed while away (set up again, forgotten).
    const start = () => { clients.current.clear(); void look(); timer ??= setInterval(() => void look(), EVERY_MS); };
    const stop = () => { if (timer) clearInterval(timer); timer = undefined; };
    if (AppState.currentState === 'active') start();
    const sub = AppState.addEventListener('change', s => (s === 'active' ? start() : stop()));
    return () => { stop(); sub.remove(); };
  }, [look]);

  return {open, refresh: look, client};
}
