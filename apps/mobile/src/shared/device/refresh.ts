// How an enrolled device's current URLs are fetched when the stored ones no
// longer reach it. Implemented over Bluetooth by features/setup (refresh.ts)
// and registered at startup, so this shared layer does not depend on it.
import type {ManagementUrls} from '@stephania/provisioning-client';

type Refresher = (deviceId: string) => Promise<ManagementUrls>;
let refresher: Refresher | undefined;

export function setUrlRefresher(f: Refresher) { refresher = f; }
export function urlRefresher(): Refresher | undefined { return refresher; }
