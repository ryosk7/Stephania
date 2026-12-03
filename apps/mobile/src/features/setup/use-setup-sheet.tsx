// When the setup sheet shows (DESIGN.md §6). Used by Home through the app layer.
import {useCallback, useEffect, useRef, useState, type ReactNode} from 'react';
import {UUID} from '@stephania/provisioning-client';
import {accessorySetup} from '@modules/stephania-accessory-setup';
import {SetupSheet} from './setup-sheet';
import {useNearbyDevices, type NearbyDevice} from './use-nearby';

/**
 * When the setup sheet shows. iOS 18: Apple's AccessorySetupKit sheet
 * finds the device (no Bluetooth prompt), then ours runs setup at once.
 * That sheet never offers an accessory this app already has, including a
 * device whose card was written anew (same Bluetooth identity, unclaimed),
 * so the plus button first lists those in our sheet ("Set up" claims it
 * again or opens it), with "Another device" for the system sheet.
 * Elsewhere ours scans itself: on first run (`firstRun`) it opens as soon
 * as a device answers; the plus button opens it any time.
 */
export function useSetupSheet(firstRun: boolean): {open(): void; sheet: ReactNode} {
  const [asked, setAsked] = useState(false);
  const [dismissed, setDismissed] = useState(false);
  const [picked, setPicked] = useState<NearbyDevice | null>(null);
  const [known, setKnown] = useState<NearbyDevice[]>([]);
  const system = accessorySetup.supported;
  const scanning = !system && (asked || (firstRun && !dismissed));
  const nearby = useNearbyDevices(scanning);

  const pick = useCallback(async () => {
    try {
      const a = await accessorySetup.pick(UUID.service, 'Stephania');
      if (a) setPicked(a);
    } catch { /* the system sheet shows its own errors */ }
  }, []);
  const offered = useRef(false);
  useEffect(() => {
    if (system && firstRun && !offered.current) { offered.current = true; void pick(); }
  }, [system, firstRun, pick]);

  const openSystem = useCallback(async () => {
    const mine = await accessorySetup.authorized().catch(() => []);
    if (mine.length) setKnown(mine); else void pick();
  }, [pick]);

  const close = () => { setPicked(null); setKnown([]); setAsked(false); setDismissed(true); };
  const listingKnown = system && picked === null && known.length > 0;
  const visible = system ? picked !== null || listingKnown : asked || (firstRun && !dismissed && nearby.devices.length > 0);
  const devices = system ? (picked ? [picked] : known) : nearby.devices;
  return {
    open: () => (system ? void openSystem() : setAsked(true)),
    sheet: <SetupSheet visible={visible} devices={devices} autoStart={system && picked !== null}
      scanError={system ? '' : nearby.error} onClose={close}
      onOther={listingKnown ? () => { setKnown([]); void pick(); } : undefined} />,
  };
}
