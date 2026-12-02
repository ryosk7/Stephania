// The setup steps that talk to the device, shared by the setup sheet and the
// Wi-Fi screen. contracts/ble-protocol.md v3: the first phone to claim an
// unclaimed device owns it.
import * as Crypto from 'expo-crypto';
import * as Haptics from 'expo-haptics';
import {ProvisioningError, ProvisioningSession} from '@stephania/provisioning-client';
import {saveEnrollment} from '@/shared/device';
import {connectTransport, disconnect, ensurePermissions, waitPoweredOn} from './ble/manager';
import {activeSession, type ActiveSetup, loadOwnerKey, loadPendingOwnerKey, ownerId, promoteOwnerKey, savePendingOwnerKey, setActive} from './state';

/**
 * How long setup waits while the device reports CONNECTING: right after a
 * power-on it rejoins its saved Wi-Fi by itself (NetworkManager), which can
 * take a while when the access point is slow to answer. Asking for the
 * Wi-Fi again meanwhile would make a remembered network look forgotten.
 */
export const REJOIN_WAIT_MS = 45_000;
const REJOIN_POLL_MS = 1_000;

/** Whether the device is online, waiting while it is still rejoining. */
async function deviceOnline(session: ProvisioningSession, onRejoining?: () => void): Promise<boolean> {
  const deadline = Date.now() + REJOIN_WAIT_MS;
  for (let told = false; ; ) {
    const status = await session.networkStatus();
    if (status.wired === true || status.state === 'CONNECTED') return true;
    if (status.state !== 'CONNECTING' || Date.now() >= deadline) return false;
    if (!told) { told = true; onRejoining?.(); }
    await new Promise(r => setTimeout(r, REJOIN_POLL_MS));
  }
}

/**
 * Connect, become the owner (or open as the owner), and say whether the
 * device is already online (LAN cable or a Wi-Fi it already joined), in
 * which case Wi-Fi setup is skipped. While the device is still rejoining a
 * saved Wi-Fi this waits (`onRejoining` is called once, for the UI).
 *
 * Trust on first contact (contracts/ble-protocol.md, "Device identity"):
 * the device the person picked is the one claimed, with no code to compare.
 * A device this phone owned that reports UNCLAIMED again (its card was
 * written again or it was reset) is simply claimed again: the new key
 * replaces the old one once the device proves it holds it.
 */
export async function openDevice(deviceId: string, name: string, {onRejoining}: {onRejoining?: () => void} = {}): Promise<{online: boolean}> {
  const session = new ProvisioningSession(await connectTransport(deviceId));
  try {
    const info = await session.deviceInformation();
    if (info.ownership === 'UNCLAIMED') {
      // Stored before the claim is sent: if the device keeps the claim but
      // the response is lost, the next attempt opens it with this key.
      const key = await session.claim(await ownerId(), Crypto.getRandomBytes(32), k => savePendingOwnerKey(deviceId, k));
      await promoteOwnerKey(deviceId, key);
      setActive({deviceId, name, session});
    } else {
      // A pending key comes from a claim whose answer was lost, so it is
      // newer than any confirmed key.
      const pending = await loadPendingOwnerKey(deviceId);
      const key = pending ?? (await loadOwnerKey(deviceId));
      if (!key) throw new ProvisioningError('not_owner');
      session.useOwnerKey(key);
      setActive({deviceId, name, session, pendingKey: pending ?? undefined});
    }
    return {online: await deviceOnline(session, onRejoining)};
  } catch (e) {
    await disconnect(deviceId);
    throw e;
  }
}

/**
 * Opens a device this phone owns over Bluetooth, outside setup (Wi-Fi
 * settings, the URL refresh). The device must report CLAIMED; the owner key
 * is what proves it is the real one, since only it can open what is sealed
 * under that key. The caller disconnects.
 */
export async function openAsOwner(deviceId: string, name: string): Promise<ActiveSetup> {
  const key = await loadOwnerKey(deviceId);
  if (!key) throw new ProvisioningError('not_owner');
  if (!(await ensurePermissions())) throw new ProvisioningError('bluetooth_permission');
  await waitPoweredOn();
  const session = new ProvisioningSession(await connectTransport(deviceId));
  try {
    // Unclaimed again (card rewritten, factory reset) or something imitating it.
    if ((await session.deviceInformation()).ownership !== 'CLAIMED') throw new ProvisioningError('device_reset');
    session.useOwnerKey(key);
    return {deviceId, name, session};
  } catch (e) {
    await disconnect(deviceId);
    throw e;
  }
}

/** Issue LAN access (sealed under the owner key) and remember the device. Returns its id. */
export async function finishSetup(): Promise<string> {
  const active = activeSession();
  if (!active) throw new ProvisioningError('disconnected');
  if (!(await active.session.managementAvailable())) throw new ProvisioningError('management_unavailable');
  const enrollment = await active.session.enrollManagement();
  // The sealed answer opened under the pending key: the device holds it.
  if (active.pendingKey) await promoteOwnerKey(active.deviceId, active.pendingKey);
  await saveEnrollment(active.deviceId, enrollment, active.name);
  void Haptics.notificationAsync(Haptics.NotificationFeedbackType.Success);
  await disconnect(active.deviceId);
  setActive(undefined);
  return active.deviceId;
}
