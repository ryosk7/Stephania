// Stephania devices advertising nearby, in the order they were found (so
// the sheet does not reshuffle while the person swipes). Scans only while `enabled`.
import {useEffect, useState} from 'react';
import {ensurePermissions, scanDevices, waitPoweredOn} from './ble/manager';
import {describeSetupError} from './errors';

export type NearbyDevice = {id: string; name: string};

export function useNearbyDevices(enabled: boolean): {devices: NearbyDevice[]; error: string} {
  const [devices, setDevices] = useState<NearbyDevice[]>([]);
  const [error, setError] = useState('');

  useEffect(() => {
    if (!enabled) return;
    let stop: (() => void) | undefined;
    let alive = true;
    setDevices([]); setError('');
    (async () => {
      if (!(await ensurePermissions())) return alive && setError('Bluetooth permission is needed to find the Stephania device.');
      try { await waitPoweredOn(); } catch (e) { return alive && setError(describeSetupError(e)); }
      // Devices this phone set up are listed too: a device whose card was
      // written anew advertises with the same identifier and must be found
      // (openDevice claims it again, or opens it as the owner).
      if (!alive) return;
      stop = scanDevices(
        d => {
          const name = d.localName ?? d.name ?? 'Stephania';
          setDevices(list => (list.some(x => x.id === d.id) ? list : [...list, {id: d.id, name}]));
        },
        e => setError(describeSetupError(e)),
      );
    })();
    return () => { alive = false; stop?.(); };
  }, [enabled]);

  return {devices, error};
}
