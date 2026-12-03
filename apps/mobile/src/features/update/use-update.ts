// Update state of one device for the Software update screen. Opening the
// screen asks the device to look for a newer release; the state is then
// polled, fast while something runs. Failures are shown, never dropped,
// except while the device restarts into the new version (it is expected
// to be unreachable then).
import {useCallback, useEffect, useRef, useState} from 'react';
import {describeDeviceError, type DeviceClient, type SystemUpdate} from '@/shared/device';
import {isActive} from './update';

const FAST_MS = 2000;
const SLOW_MS = 30_000;
/** After starting an install, poll fast until the unit reports it is running. */
const STARTING_MS = 30_000;

export function useUpdate(client: DeviceClient) {
  const [update, setUpdate] = useState<SystemUpdate>();
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  // Bumped by check() and install() to restart polling at once, fast.
  const [round, setRound] = useState(0);
  const last = useRef<SystemUpdate | undefined>(undefined);
  const fastUntil = useRef(0);
  // After install(), an "available" answer is the state from before the unit started.
  const holdUntil = useRef(0);
  const checked = useRef(false);

  const show = useCallback((u: SystemUpdate) => { last.current = u; setUpdate(u); setError(''); }, []);

  useEffect(() => {
    let alive = true;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const tick = async () => {
      try {
        let u = await client.updateStatus();
        // Every visit looks for a newer release, unless one is already running.
        if (!checked.current) {
          checked.current = true;
          if (!isActive(u)) {
            u = await client.checkForUpdate();
            fastUntil.current = Date.now() + STARTING_MS;
          }
        }
        // Right after install() the unit may not have written its state yet.
        if (u.state === 'available' && Date.now() < holdUntil.current) u = last.current ?? u;
        if (alive) show(u);
      } catch (e) {
        const restarting = last.current?.state === 'installing' || last.current?.state === 'rebooting';
        if (alive && !restarting) setError(describeDeviceError(e));
      }
      const fast = isActive(last.current) || Date.now() < fastUntil.current;
      if (alive) timer = setTimeout(() => void tick(), fast ? FAST_MS : SLOW_MS);
    };
    void tick();
    return () => { alive = false; if (timer) clearTimeout(timer); };
  }, [client, round, show]);

  const run = useCallback(async (start: () => Promise<SystemUpdate>, shown: (u: SystemUpdate) => SystemUpdate, hold: boolean) => {
    setBusy(true);
    try {
      show(shown(await start()));
      fastUntil.current = Date.now() + STARTING_MS;
      if (hold) holdUntil.current = fastUntil.current;
      setRound(r => r + 1);
    } catch (e) {
      setError(describeDeviceError(e));
    } finally {
      setBusy(false);
    }
  }, [show]);

  const check = useCallback(() => run(client.checkForUpdate, u => u, false), [client, run]);
  // The unit starts a moment later; show the download starting meanwhile.
  const install = useCallback(() => run(client.installUpdate, u => ({...u, state: 'downloading', downloaded: null}), true), [client, run]);

  return {update, error, busy, check, install};
}
