// A LAN token for another computer (stephctl pair, docs/MAINTENANCE.md),
// issued over Bluetooth with this phone's owner key: management.enroll
// issues a token of its own, revocable without touching this phone's. The
// same answer carries the rotated maintenance code secret, which this
// phone keeps. Needs the phone near the device.
import type {ManagementEnrollment} from '@stephania/provisioning-client';
import {adoptRotatedSecret} from '@/shared/device';
import {disconnect} from './ble/manager';
import {describeSetupError} from './errors';
import {openAsOwner} from './flow';

/** Errors come back as the sentence the screen shows. */
export async function issueComputerAccess(deviceId: string): Promise<ManagementEnrollment> {
  try {
    const {session} = await openAsOwner(deviceId, '');
    try {
      const e = await session.enrollManagement();
      await adoptRotatedSecret(deviceId, e);
      return e;
    } finally {
      await disconnect(deviceId);
    }
  } catch (e) {
    throw new Error(describeSetupError(e));
  }
}
