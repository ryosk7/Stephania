// The approval sheet (docs/AUTH.md "Approvals"), over whatever screen is
// open. "MacBook-Pro wants to update the device software": Allow asks for
// Face ID (or the passcode) and approves that one operation; maintenance
// approvals also send the maintenance code, computed here and never shown.
import * as Clipboard from 'expo-clipboard';
import * as Haptics from 'expo-haptics';
import * as LocalAuthentication from 'expo-local-authentication';
import {useState} from 'react';
import {otpSecretBytes} from '@stephania/provisioning-client';
import {codeAt, describeDeviceError, loadEnrollment, loadOtpSecret, OtpSecretError, type DeviceClient} from '@/shared/device';
import {ApprovalPrompt} from './approval-prompt';
import {needsCode, nextPrompt, pinLine, SCOPE_TEXT, type Request} from './approvals';
import {useApprovals} from './use-approvals';

export function ApprovalSheet() {
  const {open, refresh, client} = useApprovals();
  const [dismissed, setDismissed] = useState<ReadonlySet<string>>(new Set());
  const [busy, setBusy] = useState<'allow' | 'deny' | null>(null);
  const [error, setError] = useState('');
  const prompt = nextPrompt(open, dismissed);

  const decide = async (r: Request, allow: boolean) => {
    setBusy(allow ? 'allow' : 'deny');
    setError('');
    try {
      const c = await client(r.deviceId);
      if (!c) throw new Error('This phone no longer knows the device.');
      if (!allow) await c.deny(r.id);
      else {
        const code = await confirm(r, c);
        if (code === null) return; // cancelled
        await c.approve(r.id, code);
        if (r.first_contact) {
          const e = await loadEnrollment(r.deviceId);
          if (e) await Clipboard.setStringAsync(pinLine(e.caSha256));
        }
        void Haptics.notificationAsync(Haptics.NotificationFeedbackType.Success);
      }
      await refresh();
    } catch (e) {
      setError(e instanceof OtpSecretError ? e.message : describeDeviceError(e));
    } finally {
      setBusy(null);
    }
  };

  return <ApprovalPrompt prompt={prompt} busy={busy} error={error}
    onDismiss={ids => setDismissed(new Set([...dismissed, ...ids]))} onDecide={(r, allow) => void decide(r, allow)} />;
}

const CANCELLED = new Set(['user_cancel', 'system_cancel', 'app_cancel']);

/**
 * Confirms it is the owner. Returns the maintenance code for maintenance
 * scopes, undefined for the others, null when cancelled.
 */
async function confirm(r: Request, c: DeviceClient): Promise<string | undefined | null> {
  const prompt = `Allow ${r.client} to ${SCOPE_TEXT[r.scope]}`;
  const e = needsCode(r.scope) ? await loadEnrollment(r.deviceId) : null;
  // Protected secrets make the OS itself ask for Face ID when read.
  if (e?.maintenance !== 'protected') {
    const auth = await LocalAuthentication.authenticateAsync({promptMessage: prompt, disableDeviceFallback: false});
    if (!auth.success) {
      if (CANCELLED.has(auth.error)) return null;
      throw new Error('Could not confirm it is you.');
    }
  }
  if (!needsCode(r.scope)) return undefined;
  if (!e || e.maintenance === 'none') throw new Error('This phone has no maintenance codes for the device. Set it up again over Bluetooth.');
  let secret: Uint8Array;
  try {
    secret = otpSecretBytes(await loadOtpSecret(r.deviceId, prompt));
  } catch (err) {
    if (err instanceof OtpSecretError && err.reason === 'cancelled') return null;
    throw err;
  }
  const clock = await c.syncClock().catch(() => null) ?? c.clock;
  const v = codeAt(secret, Date.now(), clock);
  return r.scope === 'maintenance_root' ? v.rootCode : v.code;
}
