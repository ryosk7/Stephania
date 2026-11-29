// Asks an enrolled device over Bluetooth where it answers now
// (management.urls, sealed under this phone's owner key), for when its
// stored URLs stop working: mDNS blocked by the network, a new DHCP
// address, or another network. Needs the phone near the device.
import type {ManagementUrls} from '@stephania/provisioning-client';
import {disconnect} from './ble/manager';
import {describeSetupError} from './errors';
import {openAsOwner} from './flow';

/** Errors come back as the sentence the device screen shows. */
export async function refreshUrlsOverBluetooth(deviceId: string): Promise<ManagementUrls> {
  try {
    const {session} = await openAsOwner(deviceId, '');
    try { return await session.currentUrls(); } finally { await disconnect(deviceId); }
  } catch (e) {
    throw new Error(describeSetupError(e));
  }
}
