// Phone-side provisioning flow, protocol v3 (contracts/ble-protocol.md).
// One request/response channel; the transport carries a complete request
// message and returns the complete response (fragmentation, indications and
// reassembly are the transport's job).
import {claimConfirmation, deriveOwnerKey, fromHex, ledBlinks, ledCommitment, open, operationProof, OWNER_ID, seal, toHex, x25519PublicKey, x25519Shared} from './crypto';

export const UUID = {
  service: '7c3b0200-5d1e-4a6f-9b0e-3a1f2c4d5e60',
  info: '7c3b0201-5d1e-4a6f-9b0e-3a1f2c4d5e60',
  rpc: '7c3b0202-5d1e-4a6f-9b0e-3a1f2c4d5e60',
} as const;

export const PROTOCOL_VERSION = 3;

/** Implemented by react-native-ble-plx in the app and by a socket in tests. */
export interface BleTransport {
  /** Send one complete request under `messageId`; resolve with the complete response. */
  request(messageId: number, message: Uint8Array, timeoutMs: number): Promise<Uint8Array>;
  /** Re-establish the link after a drop (optional). */
  reconnect?(): Promise<void>;
}

export class ProvisioningError extends Error {
  constructor(readonly code: string) { super(code); }
}

/** Transport failures after which an identical retry is safe (device replays). */
const RETRIABLE = new Set(['response_timeout', 'ble_write_failed', 'ble_notify_failed', 'disconnected', 'in_progress']);

export type WifiConfig = {ssid: string; security: 'open'} | {ssid: string; security: 'wpa-psk'; psk: string};
export type ScanNetwork = {ssid: string; rssi: number; security: string};
/** LAN management access delivered sealed by the device. Keep `token` in
 * secure storage; connect only to servers whose chain ends in `caSha256`. */
/**
 * `otpSecret` (base64, 20 bytes) is the maintenance code secret
 * (docs/MAINTENANCE.md): absent when the device has no maintenance service.
 * Each enrollment rotates it, so only the latest phone's codes work.
 */
/**
 * `pcCaSha256`: the PC CA (the root a PC installs; the device serves its
 * chain to connections that name it). Absent from devices older than it.
 */
export type ManagementEnrollment = {token: string; tokenId: string; urls: string[]; caSha256: string; pcCaSha256?: string; otpSecret?: string};
/** Where an enrolled device answers now (management.urls), with the pins it serves. */
export type ManagementUrls = {urls: string[]; caSha256: string; pcCaSha256?: string};

/**
 * What the phone keeps from a claim to check the device's LED blink code
 * later: the challenge nonce and the device's commitment to its salt.
 */
export type LedCheck = {nonce: Uint8Array; commit: Uint8Array};

const HEX32 = /^[0-9a-f]{64}$/;

const dec = new TextDecoder();
const enc = new TextEncoder();

export function validateWifi(c: WifiConfig): void {
  const ssidBytes = enc.encode(c.ssid).length;
  if (ssidBytes < 1 || ssidBytes > 32) throw new ProvisioningError('invalid_ssid');
  if (c.security === 'wpa-psk') {
    const printable = c.psk.length >= 8 && c.psk.length <= 63 && /^[\x20-\x7e]+$/.test(c.psk);
    const raw = /^[0-9a-fA-F]{64}$/.test(c.psk);
    if (!printable && !raw) throw new ProvisioningError('invalid_psk');
  }
}

const TIMEOUTS: Record<string, number> = {'wifi.configure': 45_000, 'wifi.scan': 20_000};

export class ProvisioningSession {
  // Start at a random id so a new session does not repeat the ids of an
  // earlier one (the device's replay cache is keyed by id and bytes).
  private messageId = Math.floor(Math.random() * 255);
  private ownerKey?: Uint8Array;
  /** Set by `claim`: how often the device's LED should blink, and how to check it again. */
  claimBlinks?: {blinks: number; check: LedCheck};

  constructor(private readonly transport: BleTransport, private readonly retries = 2) {}

  /** Restore a previously derived owner key from secure storage (Keychain/Keystore). */
  useOwnerKey(key: Uint8Array) { this.ownerKey = key; }

  /**
   * Send a request. On a transport failure the *identical* bytes are resent
   * under the same message id (after reconnecting if possible); the device
   * replays the original response instead of running the operation twice.
   */
  async call(body: Record<string, unknown>): Promise<Record<string, unknown>> {
    this.messageId = (this.messageId % 255) + 1;
    const id = this.messageId;
    const bytes = enc.encode(JSON.stringify(body));
    const timeout = TIMEOUTS[String(body.op)] ?? 15_000;
    for (let attempt = 0; ; attempt++) {
      try {
        const r = JSON.parse(dec.decode(await this.transport.request(id, bytes, timeout))) as Record<string, unknown>;
        if (typeof r.error === 'string') throw new ProvisioningError(r.error);
        return r;
      } catch (e) {
        const code = e instanceof ProvisioningError ? e.code : 'transport_error';
        if (!RETRIABLE.has(code) || attempt >= this.retries) throw e;
        await this.transport.reconnect?.();
      }
    }
  }

  deviceInformation() { return this.call({op: 'device.info'}); }
  networkStatus() { return this.call({op: 'network.status'}); }

  /**
   * Become the owner of an unclaimed device: the first claim wins. An X25519
   * exchange gives both sides the owner key without sending it; the app
   * keeps it in secure storage. `privateKey` is 32 fresh random bytes (the
   * caller supplies them so React Native can use its native random source).
   *
   * `beforeClaim` receives the derived owner key and the LED check before
   * the claim is sent, so the caller can store them as pending: if the
   * device stores the claim but its response is lost, the phone still
   * holds the key and can still check the blink code (`identify`).
   *
   * A device that offers no LED commitment cannot be told apart from a
   * look-alike, so it is not claimed (`unverifiable_device`).
   */
  async claim(ownerId: string, privateKey: Uint8Array, beforeClaim?: (ownerKey: Uint8Array, check: LedCheck) => Promise<void>): Promise<Uint8Array> {
    if (!OWNER_ID.test(ownerId)) throw new ProvisioningError('invalid_owner_id');
    if (privateKey.length !== 32) throw new ProvisioningError('invalid_key');
    const challenge = await this.call({op: 'pairing.challenge'});
    if (challenge.state !== 'PAIRING' || typeof challenge.nonce !== 'string' || typeof challenge.device_key !== 'string') {
      throw new ProvisioningError(challenge.state === 'CLAIMED' ? 'already_claimed' : 'not_claimable');
    }
    if (typeof challenge.led_commit !== 'string' || !HEX32.test(challenge.led_commit)) throw new ProvisioningError('unverifiable_device');
    const nonce = fromHex(challenge.nonce), deviceKey = fromHex(challenge.device_key);
    const check: LedCheck = {nonce, commit: fromHex(challenge.led_commit)};
    const phoneKey = x25519PublicKey(privateKey);
    const ownerKey = deriveOwnerKey(x25519Shared(privateKey, deviceKey), nonce, ownerId, deviceKey, phoneKey);
    await beforeClaim?.(ownerKey, check);
    const r = await this.call({op: 'pairing.claim', owner_id: ownerId, phone_key: toHex(phoneKey)});
    if (r.state !== 'CLAIMED' || r.confirm !== toHex(claimConfirmation(ownerKey, nonce))) throw new ProvisioningError('claim_failed');
    this.ownerKey = ownerKey;
    this.claimBlinks = {blinks: blinksFor(ownerKey, check, r.led_salt), check};
    return ownerKey;
  }

  /**
   * Owner-only: the device blinks its LED again with the claim's code.
   * Returns how many blinks the person should see (from `check`, which the
   * phone kept from the claim) and whether the device has an LED.
   */
  async identify(check: LedCheck): Promise<{blinks: number; led: boolean}> {
    const nonce = await this.operationNonce();
    const r = await this.call({op: 'device.identify', proof: toHex(operationProof(this.ownerKey!, nonce, 'device.identify', new Uint8Array()))});
    return {blinks: blinksFor(this.ownerKey!, check, r.led_salt), led: r.led === true};
  }

  /** Whether the device has a working cable connection (Wi-Fi setup can be skipped). */
  async wired(): Promise<boolean> {
    return (await this.networkStatus()).wired === true;
  }

  private async operationNonce(): Promise<Uint8Array> {
    if (!this.ownerKey) throw new ProvisioningError('not_owner');
    const c = await this.call({op: 'operation.challenge'});
    if (typeof c.nonce !== 'string') throw new ProvisioningError('no_challenge');
    return fromHex(c.nonce);
  }

  async scan(): Promise<ScanNetwork[]> {
    const nonce = await this.operationNonce();
    const r = await this.call({op: 'wifi.scan', proof: toHex(operationProof(this.ownerKey!, nonce, 'wifi.scan', new Uint8Array()))});
    // A device that cannot scan (no Wi-Fi adapter, NetworkManager failure)
    // answers an empty list plus scan_error: report it instead of showing
    // "No networks found".
    if (typeof r.scan_error === 'string') throw new ProvisioningError(r.scan_error);
    return (r.networks as ScanNetwork[] | undefined) ?? [];
  }

  /** The configuration (with PSK) is sealed; never log `config`. */
  async configureWifi(config: WifiConfig): Promise<string> {
    validateWifi(config);
    const nonce = await this.operationNonce();
    const sealed = seal(this.ownerKey!, nonce, 'wifi.configure', enc.encode(JSON.stringify(config)));
    const r = await this.call({op: 'wifi.configure', sealed: toHex(sealed), proof: toHex(operationProof(this.ownerKey!, nonce, 'wifi.configure', sealed))});
    if (typeof r.state !== 'string') throw new ProvisioningError('invalid_response');
    return r.state;
  }

  /** Whether the device has LAN TLS set up (unauthenticated hint only). */
  async managementAvailable(): Promise<boolean> {
    return (await this.call({op: 'management.endpoint'})).available === true;
  }

  /**
   * Owner-only: issues a LAN access token. URLs and the CA pin arrive
   * sealed under the owner key, so a BLE man-in-the-middle cannot swap them.
   */
  async enrollManagement(): Promise<ManagementEnrollment> {
    const nonce = await this.operationNonce();
    const r = await this.call({op: 'management.enroll', proof: toHex(operationProof(this.ownerKey!, nonce, 'management.enroll', new Uint8Array()))});
    if (typeof r.sealed !== 'string') throw new ProvisioningError('invalid_response');
    const plain = open(this.ownerKey!, nonce, 'management.enroll', fromHex(r.sealed));
    if (!plain) throw new ProvisioningError('bad_seal');
    const v = JSON.parse(dec.decode(plain)) as Record<string, unknown>;
    if (typeof v.token !== 'string' || !/^t3b_[0-9a-f]{64}$/.test(v.token) || typeof v.token_id !== 'string') {
      throw new ProvisioningError('invalid_response');
    }
    const enrollment: ManagementEnrollment = {token: v.token, tokenId: v.token_id, ...parseUrls(v)};
    if (v.otp_secret !== undefined) {
      if (typeof v.otp_secret !== 'string' || !/^[A-Za-z0-9+/]{26}[AEIMQUYcgkosw048]=$/.test(v.otp_secret)) throw new ProvisioningError('invalid_response');
      enrollment.otpSecret = v.otp_secret;
    }
    return enrollment;
  }

  /**
   * The device's current URLs for this (already enrolled) owner, sealed
   * like the enrollment. For when the stored URLs stop reaching it: mDNS
   * blocked, a new DHCP address, another network. Issues no token.
   */
  async currentUrls(): Promise<ManagementUrls> {
    const nonce = await this.operationNonce();
    const r = await this.call({op: 'management.urls', proof: toHex(operationProof(this.ownerKey!, nonce, 'management.urls', new Uint8Array()))});
    if (typeof r.sealed !== 'string') throw new ProvisioningError('invalid_response');
    const plain = open(this.ownerKey!, nonce, 'management.urls', fromHex(r.sealed));
    if (!plain) throw new ProvisioningError('bad_seal');
    return parseUrls(JSON.parse(dec.decode(plain)) as Record<string, unknown>);
  }
}

/** URLs and pins of a management.enroll / management.urls plaintext. */
function parseUrls(v: Record<string, unknown>): ManagementUrls {
  const urls = Array.isArray(v.urls) ? v.urls.filter((u): u is string => typeof u === 'string' && u.startsWith('https://')) : [];
  if (typeof v.ca_sha256 !== 'string' || !HEX32.test(v.ca_sha256) || urls.length === 0) throw new ProvisioningError('invalid_response');
  const out: ManagementUrls = {urls, caSha256: v.ca_sha256};
  if (v.pc_ca_sha256 !== undefined) {
    if (typeof v.pc_ca_sha256 !== 'string' || !HEX32.test(v.pc_ca_sha256)) throw new ProvisioningError('invalid_response');
    out.pcCaSha256 = v.pc_ca_sha256;
  }
  return out;
}

/** The blink count for a revealed salt; the salt must match the commitment. */
function blinksFor(ownerKey: Uint8Array, check: LedCheck, salt: unknown): number {
  if (typeof salt !== 'string' || !HEX32.test(salt)) throw new ProvisioningError('claim_failed');
  const s = fromHex(salt);
  if (toHex(ledCommitment(s)) !== toHex(check.commit)) throw new ProvisioningError('claim_failed');
  return ledBlinks(ownerKey, check.nonce, s);
}
