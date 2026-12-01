# Stephania BLE provisioning protocol — version 3

Implementations:
- **Device core:** `src/provisioning.rs`, `src/provisioning_gatt.rs`, `src/bin/stephania-provision.rs`
- **BlueZ adapter:** `services/ble`
- **Phone:** `packages/provisioning-client`, `apps/mobile`
- **Independent test client:** `tests/ble/client.py`

Status: proof-of-concept contract. It still needs independent security review and physical testing. Do not call this production enrollment yet.

Version 3 replaced the v2 setup secret (a QR code made on a web page and copied onto the card) with a first-come claim. Version 2 had replaced the earlier multi-characteristic design (v1, never released) to remove common BlueZ and Linux BLE failure modes by design; see [BlueZ robustness](#bluez-robustness).

**Revisions of v3** (additive; the service UUID and `protocol:3` are unchanged, and devices and phones of a release are updated together):
- **v3.1, claim blink code:** `pairing.challenge` adds `led_commit`, `pairing.claim` adds `led_salt`, new op `device.identify`; the phone refuses to claim a device whose challenge has no `led_commit` (`unverifiable_device`) and sends no Wi-Fi password and enrolls nothing until the person confirmed the count. See [Device identity](#device-identity).
- **v3.1, PC CA:** the `management.enroll` plaintext adds `pc_ca_sha256` (docs/AUTH.md).
- **v3.2, current URLs:** new op `management.urls` for an enrolled owner whose stored URLs no longer reach the device (docs/AUTH.md).

## Principles
- **Ownership is first come:** an unclaimed device belongs to the first phone that claims it. There is nothing to copy, print or scan. Whoever can write the microSD card controls the device anyway, and rewriting the card (or a factory reset with physical confirmation: an empty `factory-reset` file on the card's SELECTOR partition, consumed at boot, docs/AUTH.md) makes it claimable again.
- **Key agreement, not a shared secret:** every `pairing.challenge` creates a fresh X25519 key on the device. The phone sends its own X25519 public key with the claim, and both sides derive the owner key from the shared secret. The owner key is never sent. A passive listener during the claim learns nothing; an active attacker in radio range at that moment could take the device first, and the owner then sees the device as taken in the app and rewrites the card. The exchange does not authenticate the device to the phone; see [Device identity](#device-identity).
- **No pairing or bonding:** the protocol never requires BLE pairing or bonding. Authentication (HMAC with the owner key) and confidentiality (ChaCha20-Poly1305 sealing of Wi-Fi credentials) are at the application layer. BLE link encryption is off by default (`STEPHANIA_BLE_REQUIRE_ENCRYPTION=1` enables it).
- **Ownership sticks:** a claimed device cannot be re-claimed over BLE; factory reset requires physical confirmation and is not reachable over BLE or the provisioning socket. A corrupt ownership file becomes `RECOVERY_REQUIRED`, never `UNCLAIMED`.
- **Two independent state machines:** ownership (`UNCLAIMED / PAIRING / CLAIMED / RECOVERY_REQUIRED`) and network (`DISCONNECTED / SCANNING / CONNECTING / CONNECTED / FAILED`). A Wi-Fi failure never changes ownership.
- **Network state is NetworkManager's:** the device reads it on every request instead of remembering its last join. A saved Wi-Fi rejoins by itself after a reboot, a service restart or an access-point outage, and is reported as it is: `CONNECTING` while NetworkManager is activating the Wi-Fi or still starting up after boot, `CONNECTED` while it is up, otherwise `DISCONNECTED`, or `FAILED` when the last `wifi.configure` failed and the Wi-Fi has not come up since (that clears `last_error`). `SCANNING` is reserved and not reported. Saved profiles never stop retrying (`autoconnect-retries=0`), so a venue access point switched on after the device is still joined.
- **Wired first:** `network.status` reports `wired`. With an Ethernet cable connected the app skips Wi-Fi setup.

## GATT layout (fixed for v3)
Service `7c3b0200-5d1e-4a6f-9b0e-3a1f2c4d5e60`. Its UUID changes with every protocol major version, so a phone never applies a cached layout from another version.

| UUID | Name | Properties | Content |
|---|---|---|---|
| `7c3b0201-…` | Info | read | Static `{"v":3,"p":"steph"}` (19 bytes; `p` is a short product tag, Stephania). It fits a minimum-MTU read, so no long read is ever needed. |
| `7c3b0202-…` | Rpc | write (with response), indicate | Request fragments in; response fragments out. |

The advertisement carries the 128-bit service UUID and the name `Stephania-XXXX` (scan response if needed). It uses legacy advertising only.

## Framing
A fragment is `[message_id u8, index u8, count u8, chunk…]` and is at most the ATT payload (MTU − 3, minimum 20).
- **Limits:**
  - **Message size:** at most 4096 bytes, in at most 255 fragments. That is enough for 4 KiB even at the minimum MTU.
  - **Concurrency:** at most 4 messages in flight per peer.
  - **Reassembly:** times out after 10 s.
- **Receiver rules:**
  - Fragments may arrive out of order.
  - Identical duplicates are ignored.
  - Conflicting duplicates, inconsistent counts and oversize messages discard that message.
  - A device that receives a framing violation answers `{"error":"malformed"}` (or the matching code) instead of staying silent.

**Exchange:**
1. The client subscribes to indications on Rpc **before** writing.
2. The client writes every fragment of a request with write-with-response.
3. The device indicates the response, fragmented under the **request's message id**. Each indication is confirmed by the client's ATT stack before the next one is sent.

The client ignores indications for message ids it is not waiting for.

## Requests and responses
A request is a UTF-8 JSON object with `op`; unknown keys are rejected. A failed request answers `{"error":"<code>"}`. The `error` key is reserved for failures; status values use `last_error` / `scan_error`.

| op | Fields | Response | Replayed |
|---|---|---|---|
| `device.info` | — | `model, firmware, protocol:3, ownership, network` | no |
| `pairing.challenge` | — | `{state:"PAIRING", nonce, device_key, led_commit}` while unclaimed (a fresh X25519 key and LED salt each time; the latest challenge wins, 120 s), else `{state}` | no |
| `pairing.claim` | `owner_id, phone_key` | `{state:"CLAIMED", confirm, led_salt}` (persisted before the response, then the LED blinks the code; `bad_key` for a key with no usable shared secret, `not_claimable` once owned) | yes |
| `device.identify` | `proof` (payload `""`) | `{led, led_salt}`: the LED blinks the claim's code again; `led` is false when the device has no LED; `no_blink_code` for a claim made before blink codes | yes |
| `operation.challenge` | — | `{nonce}` (single use, 120 s; see below) | no |
| `wifi.scan` | `proof` (payload `""`) | `{networks:[{ssid,rssi,security}]}`: up to 40, strongest per SSID and security (an open and a secured network with the same name are both listed), `scan_error` on failure | yes |
| `wifi.configure` | `sealed, proof` (payload = `sealed`) | `{state:"CONNECTED"\|"FAILED"}`; `weaker_security` for `open` when the last scan saw the SSID with security | yes |
| `network.status` | — | `{state, wired, last_error?}`; `wired` is true while Ethernet is connected. Setup waits (up to 45 s) while `state` is `CONNECTING` instead of asking for the Wi-Fi again | no |
| `management.endpoint` | — | `{available}`: whether LAN TLS is set up (unauthenticated hint; carries no URL or pin) | no |
| `management.enroll` | `proof` (payload `""`) | `{sealed}`; plaintext `{token, token_id, urls, ca_sha256, pc_ca_sha256?, otp_secret?}`; `management_unavailable` until the device PKI has published an endpoint; may take up to 8 s while a new address is being certified (docs/AUTH.md) | yes |
| `management.urls` | `proof` (payload `""`) | `{sealed}`; plaintext `{urls, ca_sha256, pc_ca_sha256?}`, sealed like `management.enroll` (operation `"management.urls"`); issues no token and rotates no secret; the phone keeps its pins and only replaces its URLs; `management_unavailable` without a published endpoint; may wait like `management.enroll` | yes |

**Replay:** for operations marked "yes", the device caches the response for 60 s (8 entries), keyed by SHA-256 of `message_id ‖ request bytes`. An identical retry, even from a new BLE address after reconnecting, returns the original response without re-running the operation. Clients **must** retry with the same message id and identical bytes after a transport failure. A new id is a new request.
- Only requests whose bytes already bind a fresh value are cached: `pairing.claim` carries the phone's fresh X25519 key, and every owner operation carries a proof over a single-use nonce. A cached response is therefore never served to an unrelated request, even when a later session (or another central) reuses the same message id, and unauthenticated requests cannot evict cached entries.
- Challenges are never cached. A retried `pairing.challenge` gets a fresh challenge that supersedes the lost one; a retried `operation.challenge` gets another nonce. A challenge response is never served twice, so a phone never derives a key from, or seals under, a stale or consumed nonce.
- Clients start message ids at a random value per session.

**Operation nonces:** several stay outstanding, at most 2 per BLE address and 8 in total (the oldest is dropped first). A proof is checked against all of them, whichever address asked, so a retry after reconnecting from a new address still works; the matching nonce is consumed. A challenge requested by another central does not invalidate the owner's.

## Cryptography
`MAC(key, f1, f2, …) = HMAC-SHA256(key, u32be(len f1) ‖ f1 ‖ …)`

| Value | Definition |
|---|---|
| shared | `X25519(device private, phone_key) = X25519(phone private, device_key)`; all-zero results are refused (`bad_key`) |
| owner key | `MAC(shared, "stephania-owner-key-v2", nonce, owner_id, device_key, phone_key)`: derived on both sides, never sent |
| confirm | `MAC(owner_key, "stephania-claim-confirm-v1", nonce)`: the phone checks it to know both sides hold the same key |
| led_commit | `MAC(led_salt, "stephania-led-commit-v1")`; `led_salt` is 32 fresh random bytes per challenge, revealed only after the claim is stored |
| blink code | `2 + u32be(MAC(owner_key, "stephania-led-confirm-v1", nonce, led_salt)[0..4]) mod 5`: the activity LED blinks 2 to 6 times |
| operation proof | `MAC(owner_key, "stephania-operation-v1", op_nonce, operation, payload)` |
| sealed | `ChaCha20-Poly1305(key = MAC(owner_key, "stephania-seal-v1"), nonce = op_nonce[0..12], aad = operation).encrypt(plaintext)` |

`management.enroll` seals its *response* the same way (operation `"management.enroll"`, the request carries no sealed payload, so the nonce is still used once). The phone keeps `token` in secure storage and accepts a LAN server only if its certificate chain ends in the CA whose DER SHA-256 is `pc_ca_sha256` (for the device name, which the device answers with the PC CA chain) or `ca_sha256` (for addresses). `pc_ca_sha256` is absent until the device PKI has made the PC CA; the phone then pins `ca_sha256` everywhere. The device keeps only SHA-256(token); a factory reset clears every token.

`otp_secret` (base64 of 20 bytes) is the maintenance code secret (docs/MAINTENANCE.md): the phone keeps it with the token and shows RFC 6238 codes (SHA-1, 6 digits, 30 s) from it. Every enrollment rotates it in `stephania-maint`, so codes from an earlier enrollment stop working and an open maintenance window is closed; an identical retry replays the same secret. It is absent when the image has no maintenance service or the service did not answer; LAN access is enrolled either way.

The Wi-Fi plaintext is `{"ssid", "security":"open"|"wpa-psk", "psk"?}`, with SSID 1–32 bytes and PSK 8–63 printable characters or 64 hex. `security` in scan results is `open`, `wpa-psk` (a passphrase network: WPA2-Personal or WPA3-Personal), `enterprise` or `unsupported` (WEP, OWE). For `wpa-psk` the device uses key management `sae` when no access point with the SSID offers PSK (WPA3-only), otherwise `wpa-psk`. An open network is stored in its own profile, so joining it never replaces the secured profile of the same name; a secured join removes the open one. The operation nonce is single-use, so every seal uses a unique nonce. `owner_id` is 1–64 characters of `[A-Za-z0-9._-]`. If storing the new owner fails, the claim is rolled back and the device stays unclaimed.

**Lockout:** only a proof that matches no issued nonce counts as a failure, because only that is a guess at the owner key (a missing or expired nonce answers `no_challenge` / `challenge_expired` and counts nothing; a bad claim key answers `bad_key` and ends that pairing but counts nothing). Failures are counted per BLE address: after 5, that address gets `locked_out` for 30 s, doubling with each further failure up to 300 s; a correct proof resets it. Nothing is global, so a stranger failing proofs never locks the owner out. Addresses are attacker-chosen, so this is only a nuisance limit: the security of owner operations rests on the 256-bit owner key, not on the lockout.

Vectors are computed independently in Python (`fixtures/ble/generate.py`, `--check` to compare): `fixtures/ble/claim-vectors.json` and `fixtures/ble/seal-vectors.json`, verified by Rust and TypeScript.

## BlueZ robustness
| Common failure | Design response |
|---|---|
| Pairing/bonding failures: AuthenticationTimeout, stale bonds after phone reset, iOS "Peer removed pairing information", Just Works repair bugs | No pairing or bonding is ever required. Credentials are sealed and requests authenticated at the application layer. `JustWorksRepairing=always` in case a phone pairs anyway. |
| Long-read (Read Blob) quirks, offset handling, read side effects | No dynamic reads. Info is static and fits one minimum-MTU read; everything else goes through write + indicate. |
| Lost, coalesced or duplicated notifications | Indications, confirmed per fragment. The message id plus count, and identical-duplicate tolerance, make reassembly robust. |
| Disconnect after a mutation but before the response | Replay cache. The client reconnects and resends identically, and the operation runs once. |
| Phones caching an old GATT database (Service Changed not honoured) | Minimal fixed layout. A new service UUID per major version. Static identity address (`Privacy=off`). |
| MTU misreporting or mismatch (bleak/BlueZ report 23, negotiated 517) | Sender fragments to the MTU it observes. Receivers accept any fragment size up to their own ATT payload. Everything works at 23. |
| Several centrals connecting or interleaving writes | Per-peer reassembly. `stephania-ble` serves one active central; others get `InProgress` until it disconnects or expires. The device core reports (`gatt.request` → `authenticated`) whether the central completed a claim or an owner-authenticated operation on this link. An authenticated central expires after 30 s without a completed request. An unauthenticated one expires after 10 s without a completed request and after 45 s in total, so a stranger in range cannot hold the device against the owner; fragments that never complete a request do not keep it. A request still inside the device core (a Wi-Fi join) is not cut off. Partial transfers are dropped on disconnect. |
| bluetoothd restart, adapter reset or removal, advertising silently dropped, or "registered but not advertising" after a power transition | `stephania-ble` exits on daemon or adapter loss, and systemd (`Restart=always`, `BindsTo=bluetooth.service`) re-registers it. It powers the adapter back on if it is off. It re-registers the advertisement when the controller reports Powered, when BlueZ drops it, and every 30 s while no central is connected. Verified in CI by restarting bluetoothd mid-test (found by that test). |
| On-board CYW43455 limits: BT 5.0 mandatory features only; reported drops and packet loss | No optional BT5 feature is used: legacy advertising, 1M PHY, no DLE requirement. `STEPHANIA_BLE_ADAPTER=auto` prefers an external USB controller (e.g. an nRF52840 dongle running a Zephyr HCI controller) with no code change. |
| BlueZ version differences and experimental APIs | Only stable `GattManager1` / `LEAdvertisingManager1`. The OS image pins BlueZ. CI runs Ubuntu 24.04's BlueZ (5.72). |
| Running BLE code as root | `stephania-ble` runs as an unprivileged user with a scoped D-Bus policy. It holds no secrets; the device core is a separate process. |

If BlueZ itself proves unsuitable on hardware, the adapter process can be replaced without touching the device core or the app. The options are a different host stack over HCI, or a BLE MCU over UART. Only `services/ble` changes.

## Device identity
The claim alone authenticates the phone to the device, not the device to the phone. A peripheral that advertises the service UUID and answers `device.info` with `UNCLAIMED` is the other end of the X25519 exchange, so it computes a valid `confirm`. If the person picks it instead of their device, it would receive the owner key's seal: it could open the Wi-Fi password sent by `wifi.configure` and answer `management.enroll` with its own URLs and CA pin.

**Claim blink code.** After a claim is stored, the device blinks its green activity LED (the Raspberry Pi's `ACT`, `led0` on older kernels; `STEPHANIA_LED` selects another LED class device or `none`) as many times as the blink code says, after a short dark pause, and then hands the LED back to its kernel trigger. Connect computes the same count and asks "How many times did the green light on your Stephania blink?" before it sends any Wi-Fi password and before `management.enroll`. A wrong answer is explained and can be retried after `device.identify` blinks the code again; after three wrong answers setup stops. The phone stores the challenge nonce and `led_commit` with its pending owner key, so a claim whose response was lost is still checked (`device.identify` returns `led_salt`, which the phone checks against the commitment).

Why it holds:
- An impostor cannot blink the LED of the device in front of the person. A device with no LED, or one that is not the impostor's claim, shows nothing or another count.
- An impostor that relays (claims the real device itself and lets it blink) must make the real device's count equal the phone's. The phone's count depends on the phone's fresh key, sent after the impostor committed its challenge values; the real device's count depends on a salt the impostor sees only after its claim on the real device is stored, and a stored claim cannot be undone over BLE. So the impostor cannot choose either count and gets one guess at 1 in 5 per real device it takes over; that device then reports `CLAIMED` to its owner, who notices and rewrites the card.
- The device keeps the code with the claim (`ownership.json`), so it survives a restart until the person confirms it.

The image's udev rule (`systemd/stephania-led.rules`) lets the `stephania-provision` group write only the LED's `trigger` and `brightness`; `stephania-provision.service` keeps the rest of `/sys` read-only. Without an LED the device logs that the code is not shown and `device.identify` reports `led:false`; such a device cannot be confirmed and must be set up with a cable.

The app also keeps its earlier safeguards:
- **Wired first:** with an Ethernet cable connected the app skips Wi-Fi setup, so no Wi-Fi password is ever sent over Bluetooth. The blink code is still confirmed before enrollment.
- **Look-alikes:** the setup sheet warns when more than one device advertises the same name.
- **Known devices:** a device this phone already holds an owner key for that now reports `UNCLAIMED` (a factory reset, a rewritten card, or a device imitating it with a cloned address) is not claimed until the person explicitly confirms they reset the device or rewrote its card; until then the existing key is kept.
- **Lost claim response:** the phone stores the derived key and the LED check as pending before sending `pairing.claim`, uses them if the device turns out to be claimed, and promotes the key once a sealed response opens under it.

Residual risk: 5 possible counts give a relaying impostor a 1 in 5 chance per device it takes over, and a person who ignores a mismatch or confirms without looking defeats the check. A longer code (more blinks or two rounds) would lower the first.

## Verification (CI)
- **Core rules:** Rust unit tests cover replay (challenges never replayed, cache not evictable by unauthenticated requests), interleaved peers, per-address lockout, sealing, worst-case sizes and persistence ordering. `stephania-ble` unit tests cover the single-central gate.
- **Device core over its socket:** `tests/provision_socket.rs` runs the real binary, including reconnect replay.
- **TypeScript client and app transport:** both are tested against the real binary. The tests lose and duplicate responses on purpose and require recovery.
- **`ble-e2e`, real BlueZ:** runs on two virtual LE controllers (`btvirt`).
  - **Flow:** the Python client has a bad key refused, claims (checking the LED commitment and the blink code, which the device blinks on a fake LED class device), has the code shown again, replays, scans, fails and then succeeds a join, and has an unauthenticated operation rejected.
  - **Self-heal:** bluetoothd is then restarted, and the supervised adapter must self-heal and serve the same owned device.
  - **Variants:** runs at the negotiated MTU and with 20-byte fragments.

Not verified: real radios, phones, range and interference, the on-board CYW43455, and the ACT LED on real hardware (docs/QUALIFICATION.md Q-LAN).

## Open items
- **Security:** independent security review; owner credential rotation and revocation; multiple owners; a longer blink code (see [Device identity](#device-identity)).
- **Networking:** NetworkManager D-Bus adapter with PSK persistence; captive-portal detection.
- **Phone and hardware:** phone-side behaviour on real iOS/Android; physical range tests.
