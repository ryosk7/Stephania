// Talking to an enrolled Stephania over the LAN (pinned TLS). Shared by every
// feature that operates a device.
export * from './client';
export * from './enrollment';
export * from './errors';
export {setUrlRefresher} from './refresh';
export {useDeviceClient, type DeviceHandle} from './use-device-client';
export {DeviceGate} from './device-gate';
export {broadcastState, elapsedSince} from './status';
export {useOnAirTime} from './use-on-air-time';
export {CLOCK_FRESH_MS, codeAt} from './maintenance-code';
