// Asks an enrolled device over Bluetooth where it answers now
// (management.urls, sealed under this phone's owner key), for when its
// stored URLs stop working: mDNS blocked by the network, a new DHCP
// address, or another network. Needs the phone near the device.
import {ProvisioningError, ProvisioningSession, type ManagementUrls} from '@stephania/provisioning-client';
import {connectTransport, disconnect, ensurePermissions, waitPoweredOn} from './ble/manager';
import {describeSetupError} from './errors';
import {loadOwnerKey} from './state';

/** Same, with errors as the sentence the device screen shows. */
export async function refreshUrlsOverBluetooth(deviceId: string): Promise<ManagementUrls> {
  try { return await ask(deviceId); } catch (e) { throw new Error(describeSetupError(e)); }
}

async function ask(deviceId: string): Promise<ManagementUrls> {
  const key = await loadOwnerKey(deviceId);
  if (!key) throw new ProvisioningError('not_owner');
  if (!(await ensurePermissions())) throw new ProvisioningError('bluetooth_permission');
  await waitPoweredOn();
  const session = new ProvisioningSession(await connectTransport(deviceId));
  try {
    // A device that is unclaimed again (card rewritten, factory reset) or
    // something imitating it: this phone's key opens nothing there.
    if ((await session.deviceInformation()).ownership !== 'CLAIMED') throw new ProvisioningError('device_reset');
    session.useOwnerKey(key);
    return await session.currentUrls();
  } finally {
    await disconnect(deviceId);
  }
}
