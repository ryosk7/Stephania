/** User-facing message for provisioning error codes (contracts/ble-protocol.md). */
export function describeSetupError(e: unknown): string {
  const code = (e as {code?: string})?.code ?? (e instanceof Error ? e.message : String(e));
  const messages: Record<string, string> = {
    already_claimed: 'Another phone set up this Stephania device first. To start over, write the microSD card again.',
    management_unavailable: 'The Stephania device is still preparing its certificate. Try again in a few minutes.',
    locked_out: 'Locked after repeated failures. Wait a few minutes and try again.',
    challenge_expired: 'The registration window expired. Try again.',
    not_claimable: 'Another phone set up this Stephania device first. To start over, write the microSD card again.',
    bad_key: 'The Stephania device refused this phone\'s key. Try again.',
    claim_failed: 'The Stephania device answered with a different key. Try again.',
    disconnected: 'The connection to the Stephania device was lost. Move closer and try again.',
    bad_seal: 'Could not verify the encrypted data. Restart the app.',
    not_owner: 'Another phone owns this Stephania device. To start over, write the microSD card again.',
    bad_proof: 'The Stephania device did not accept this phone\'s key. If another phone set it up, write the microSD card again to start over.',
    owner_key_exists: 'This phone already owns a device with this Bluetooth identity, but it now says it is not set up. That is expected only if you factory-reset it or wrote its microSD card again; otherwise another device may be imitating it.',
    scan_failed: 'The Stephania device could not scan for Wi-Fi. Connect it with a LAN cable to continue.',
    join_failed: 'Could not join the Wi-Fi network. Check the network name and password.',
    weaker_security: 'A network with this name also requires a password, so this open one may be an impostor. Choose the secured network.',
    response_timeout: 'No response from the Stephania device. Move closer and try again.',
    bluetooth_off: 'Turn Bluetooth on.',
    bluetooth_permission: 'Bluetooth permission is needed to find the Stephania device.',
    device_reset: 'The Stephania device was reset or its microSD card written again. Set it up again.',
    storage_failed: 'The Stephania device could not save. Check its SD card.',
    unverifiable_device: 'This device cannot show a blink code, so this phone cannot tell it from a look-alike. Update its software (write the latest image to the microSD card) and try again.',
    identity_unconfirmed: 'Count the blinks of the green light on the device first.',
    no_blink_code: 'This device has no blink code for this phone. Write the microSD card again and set it up again.',
  };
  return messages[code] ?? `Error: ${code}`;
}
