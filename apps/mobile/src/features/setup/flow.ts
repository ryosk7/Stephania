// The setup steps that talk to the device, shared by the setup sheet and the
// Wi-Fi screen. contracts/ble-protocol.md v3: the first phone to claim an
// unclaimed device owns it.
import * as Crypto from 'expo-crypto';
import * as Haptics from 'expo-haptics';
import {ProvisioningError, ProvisioningSession} from '@stephania/provisioning-client';
import {saveEnrollment} from '@/shared/device';
import {connectTransport, disconnect, ensurePermissions, waitPoweredOn} from './ble/manager';
import {activeSession, type ActiveSetup, clearLedCheck, loadLedCheck, loadOwnerKey, loadPendingOwnerKey, ownerId, promoteOwnerKey, saveLedCheck, savePendingOwnerKey, setActive} from './state';

/** Wrong counts accepted before setup stops and asks for a fresh start. */
export const MAX_WRONG_COUNTS = 3;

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
 * A device this phone already owns that now reports UNCLAIMED is either the
 * same device after its card was rewritten or another device imitating it
 * (the report is not authenticated). Its owner key is only replaced when
 * the person says so (`replaceOwnerKey`); otherwise this throws
 * `owner_key_exists`.
 *
 * `confirm`: the person must count the device's LED blinks
 * (`answerBlinks`) before a Wi-Fi password is sent or LAN access is
 * enrolled. Bluetooth alone cannot tell the device in front of them from a
 * look-alike that relays or imitates it; only the real device's LED shows
 * the code of this phone's claim.
 */
export async function openDevice(deviceId: string, name: string, {replaceOwnerKey = false, onRejoining}: {replaceOwnerKey?: boolean; onRejoining?: () => void} = {}): Promise<{online: boolean; confirm: boolean}> {
  const session = new ProvisioningSession(await connectTransport(deviceId));
  try {
    const info = await session.deviceInformation();
    if (info.ownership === 'UNCLAIMED') {
      if (!replaceOwnerKey && (await loadOwnerKey(deviceId))) throw new ProvisioningError('owner_key_exists');
      // Stored before the claim is sent: if the device keeps the claim but
      // the response is lost, the next attempt opens it with this key.
      const key = await session.claim(await ownerId(), Crypto.getRandomBytes(32), async (k, check) => {
        await savePendingOwnerKey(deviceId, k);
        await saveLedCheck(deviceId, check);
      });
      await promoteOwnerKey(deviceId, key);
      const {blinks, check} = session.claimBlinks!;
      setActive({deviceId, name, session, blinks, ledCheck: check, identityConfirmed: false});
    } else {
      // A pending key comes from a claim whose answer was lost, so it is
      // newer than any confirmed key.
      const pending = await loadPendingOwnerKey(deviceId);
      const key = pending ?? (await loadOwnerKey(deviceId));
      if (!key) throw new ProvisioningError('not_owner');
      session.useOwnerKey(key);
      // A claim whose blink code was never confirmed: the device shows it
      // again now. Without a stored check it was confirmed before.
      const check = await loadLedCheck(deviceId);
      const blinks = check ? (await session.identify(check)).blinks : undefined;
      setActive({deviceId, name, session, pendingKey: pending ?? undefined, blinks, ledCheck: check ?? undefined, identityConfirmed: !check});
    }
    return {online: await deviceOnline(session, onRejoining), confirm: activeSession()?.identityConfirmed !== true};
  } catch (e) {
    await disconnect(deviceId);
    throw e;
  }
}

/**
 * Opens a device this phone owns over Bluetooth, outside setup (Wi-Fi
 * settings, the URL refresh). The device must report CLAIMED; the owner key
 * is what proves it is the real one, since only it can open what is sealed
 * under that key, so no blink code is asked. The caller disconnects.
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
    return {deviceId, name, session, identityConfirmed: true};
  } catch (e) {
    await disconnect(deviceId);
    throw e;
  }
}

/** The device blinks its code again. False when it reports no LED. */
export async function blinkAgain(): Promise<boolean> {
  const active = activeSession();
  if (!active?.ledCheck) throw new ProvisioningError('disconnected');
  const {blinks, led} = await active.session.identify(active.ledCheck);
  active.blinks = blinks;
  return led;
}

/**
 * The number of blinks the person counted. A match confirms the device;
 * anything else leaves it unconfirmed (the caller explains and offers to
 * count again, up to MAX_WRONG_COUNTS).
 */
export async function answerBlinks(count: number): Promise<boolean> {
  const active = activeSession();
  if (!active) throw new ProvisioningError('disconnected');
  if (active.blinks === undefined || count !== active.blinks) return false;
  active.identityConfirmed = true;
  await clearLedCheck(active.deviceId);
  return true;
}

/** Issue LAN access (sealed under the owner key) and remember the device. Returns its id. */
export async function finishSetup(): Promise<string> {
  const active = activeSession();
  if (!active) throw new ProvisioningError('disconnected');
  if (!active.identityConfirmed) throw new ProvisioningError('identity_unconfirmed');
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
