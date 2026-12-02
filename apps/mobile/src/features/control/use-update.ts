// Update state of one device, polled fast while an update runs and slowly
// otherwise. A device too old to update from the network answers 404 and
// simply shows no card.
import {useCallback, useEffect, useRef, useState} from 'react';
import {describeDeviceError, type DeviceClient, type SystemUpdate} from '@/shared/device';
import {isActive, shouldCheck} from './update';

const FAST_MS = 2000;
const SLOW_MS = 60_000;
/** After starting an install, poll fast until the unit reports it is running. */
const STARTING_MS = 30_000;

export function useUpdate(client: DeviceClient) {
  const [update, setUpdate] = useState<SystemUpdate>();
  const [error, setError] = useState('');
  const [starting, setStarting] = useState(false);
  // Bumped by install() to restart polling at once, fast.
  const [round, setRound] = useState(0);
  const last = useRef<SystemUpdate | undefined>(undefined);
  const checked = useRef(false);
  const fastUntil = useRef(0);

  useEffect(() => {
    let alive = true;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const tick = async () => {
      try {
        let u = await client.updateStatus();
        if (!checked.current) {
          checked.current = true;
          if (shouldCheck(u, Date.now() / 1000)) u = await client.checkForUpdate();
        }
        if (!alive) return;
        // Right after install() the unit may not have written its state yet.
        if (u.state === 'available' && Date.now() < fastUntil.current) u = last.current ?? u;
        last.current = u;
        setUpdate(u);
      } catch {
        // Unreachable while it restarts into the new version; any other
        // failure (an older device without the API) just shows nothing.
      }
      const fast = isActive(last.current) || Date.now() < fastUntil.current;
      if (alive) timer = setTimeout(() => void tick(), fast ? FAST_MS : SLOW_MS);
    };
    void tick();
    return () => { alive = false; if (timer) clearTimeout(timer); };
  }, [client, round]);

  const install = useCallback(async () => {
    setStarting(true);
    setError('');
    try {
      // The unit starts a moment later; show the download starting meanwhile.
      const u: SystemUpdate = {...await client.installUpdate(), state: 'downloading', downloaded: null};
      last.current = u;
      setUpdate(u);
      fastUntil.current = Date.now() + STARTING_MS;
      setRound(r => r + 1);
    } catch (e) {
      setError(describeDeviceError(e));
    } finally {
      setStarting(false);
    }
  }, [client]);

  return {update, error, starting, install};
}
