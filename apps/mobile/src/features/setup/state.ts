// Provisioning state of the setup flow. Only the owner key derived during
// the claim is kept, in the platform secure store (Keychain / Keystore).
// A key is first stored as *pending* (before the claim is sent) and becomes
// the device's owner key once the device has proved it holds the same key,
// so a lost claim response never leaves the phone without it.
import * as Crypto from 'expo-crypto';
import * as SecureStore from 'expo-secure-store';
import {fromHex, toHex, type LedCheck, type ProvisioningSession} from '@stephania/provisioning-client';

/**
 * `pendingKey`: the session uses a key whose claim was never confirmed; it
 * is promoted once an operation sealed under it succeeds.
 * `blinks`: how often the device's activity LED blinks for this claim
 * (contracts/ble-protocol.md, "Device identity"); `ledCheck` lets the
 * device show it again. `identityConfirmed`: the person counted the same
 * number on the device in front of them, so a Wi-Fi password may be sent
 * and LAN access enrolled.
 */
export type ActiveSetup = {
  deviceId: string; name: string; session: ProvisioningSession; pendingKey?: Uint8Array;
  blinks?: number; ledCheck?: LedCheck; identityConfirmed?: boolean;
};
let active: ActiveSetup | undefined;

export const setActive = (a: ActiveSetup | undefined) => { active = a; };
export const activeSession = () => active;

// SecureStore keys allow [A-Za-z0-9._-]; Android device ids contain ':'.
const keyFor = (deviceId: string) => 'stephania.owner.' + toHex(new TextEncoder().encode(deviceId));
const pendingKeyFor = (deviceId: string) => 'stephania.owner-pending.' + toHex(new TextEncoder().encode(deviceId));
const ledCheckFor = (deviceId: string) => 'stephania.led-check.' + toHex(new TextEncoder().encode(deviceId));
const opts = {keychainAccessible: SecureStore.WHEN_UNLOCKED_THIS_DEVICE_ONLY};

export async function saveOwnerKey(deviceId: string, key: Uint8Array) {
  await SecureStore.setItemAsync(keyFor(deviceId), toHex(key), opts);
}

export async function loadOwnerKey(deviceId: string): Promise<Uint8Array | null> {
  const v = await SecureStore.getItemAsync(keyFor(deviceId));
  return v ? fromHex(v) : null;
}

/** A key derived for a claim that has been sent but not confirmed yet. */
export async function savePendingOwnerKey(deviceId: string, key: Uint8Array) {
  await SecureStore.setItemAsync(pendingKeyFor(deviceId), toHex(key), opts);
}

export async function loadPendingOwnerKey(deviceId: string): Promise<Uint8Array | null> {
  const v = await SecureStore.getItemAsync(pendingKeyFor(deviceId));
  return v ? fromHex(v) : null;
}

/** The device proved it holds `key`: it becomes the owner key. */
export async function promoteOwnerKey(deviceId: string, key: Uint8Array) {
  await saveOwnerKey(deviceId, key);
  await SecureStore.deleteItemAsync(pendingKeyFor(deviceId));
}

/**
 * The blink code of a claim the person has not confirmed yet. Kept until
 * they do, so an interrupted setup asks again before any Wi-Fi password.
 */
export async function saveLedCheck(deviceId: string, check: LedCheck) {
  await SecureStore.setItemAsync(ledCheckFor(deviceId), JSON.stringify({nonce: toHex(check.nonce), commit: toHex(check.commit)}), opts);
}

export async function loadLedCheck(deviceId: string): Promise<LedCheck | null> {
  const v = await SecureStore.getItemAsync(ledCheckFor(deviceId));
  if (!v) return null;
  const {nonce, commit} = JSON.parse(v) as {nonce: string; commit: string};
  return {nonce: fromHex(nonce), commit: fromHex(commit)};
}

export async function clearLedCheck(deviceId: string) {
  await SecureStore.deleteItemAsync(ledCheckFor(deviceId));
}

/** Stable per-install owner id (shown to the device; not secret). */
export async function ownerId(): Promise<string> {
  let id = await SecureStore.getItemAsync('stephania.owner_id');
  if (!id) {
    id = 'phone-' + toHex(Crypto.getRandomBytes(6));
    await SecureStore.setItemAsync('stephania.owner_id', id);
  }
  return id;
}
