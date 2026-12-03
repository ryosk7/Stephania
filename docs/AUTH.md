# Studio accounts, sessions and roles

The control plane (services/control) accepts three kinds of credentials.

| Credential | Who | How it is presented | Scope |
|---|---|---|---|
| Bootstrap token (`STEPHANIA_CONTROL_TOKEN`) | Device owner, local maintenance | `Authorization: Bearer`, loopback listener only | admin |
| Enrolled token (`t3b_…`, BLE `management.enroll`) | Owner's phone / LAN clients | `Authorization: Bearer`, TLS only | admin |
| Studio account session | People using the Studio | `stephania_session` cookie + `X-CSRF-Token` | its role |
| Camera credential (`t3c_…`) | The phone camera | `Authorization: Bearer` | camera session only |

## Loopback and LAN

Whether a request is local is decided from the connection, never from
headers: it is local only when it arrived on the plain-HTTP listener (bound
to 127.0.0.1) from a loopback TCP peer. Everything else, including any
request on the TLS listener (port 9443) whatever its `Host`, is LAN and
must be TLS to a certified device name or address. Local requests must
name `localhost` or `127.0.0.1` in `Host` (DNS-rebinding defence). There is
no reverse proxy, so `Forwarded` and `X-Forwarded-*` (host, proto, for) are
ignored everywhere: they change neither the host, the scheme nor the client
address.

## Accounts

- Created by an admin (`POST /api/v1/users`), or with the owner token for
  the first account. Username `^[a-z0-9][a-z0-9_.-]{0,31}$`, except the
  names the maintenance audit uses for other identities (`owner`, `root`,
  `maint`, …; docs/MAINTENANCE.md), password 10–256 characters.
- Passwords are stored as scrypt (N=2^14, r=8, p=1, 16-byte random salt),
  encoded as `scrypt$N$r$p$salt$hash` so the cost can be raised later.
- At least one enabled admin account always remains (`409 last_admin`).
- Changing a user's role, disabling them or resetting their password ends
  all of their sessions and open event streams immediately. Changing your
  own password (`PUT /api/v1/auth/password`) ends your other sessions.

## Roles

| | admin | operator |
|---|---|---|
| Read status, scenes, audio, events | ✓ | ✓ |
| Start/stop stream, Program transition, audio gain/mute/inputs | ✓ | ✓ |
| Create/edit/delete/import scenes | ✓ | – |
| Users, camera credentials, enrolled tokens | ✓ | – |
| Stream destination (`GET /api/v1/output`): URL and the key's last 4 characters | ✓ | only `configured` |
| Set, replace or clear the stream destination (`PUT`/`DELETE /api/v1/output`) | ✓ | – |

Operators are for running an event without being able to change its
layouts. The rule is enforced in the API (`403 forbidden_role`); the Studio
hides what an operator cannot do. Role checks are made against the route
the request is dispatched to (e.g. `/api/v1/users`), not the raw path, so
percent-encoded spellings such as `/api/v1/%75sers` get the same answer.

## Sessions

- `POST /api/v1/auth/session {username, password}` sets `stephania_session`:
  256-bit random value, only its SHA-256 is stored; `HttpOnly`,
  `SameSite=Strict`, `Path=/api/`, `Secure` whenever the request is TLS.
  On the LAN the API is TLS-only, so the cookie is always `Secure` there.
- 12 h idle timeout, 7 day absolute lifetime, at most 8 sessions per user
  (oldest dropped).
- Every state-changing request authenticated by the cookie must carry the
  session's CSRF token in `X-CSRF-Token` (returned at sign-in and by
  `GET /api/v1/auth/me`). This is in addition to the strict same-origin
  check every request already gets and to `SameSite=Strict`.
- `DELETE /api/v1/auth/session` signs out and closes that session's event
  stream.

## Enrolled tokens

Each `management.enroll` over BLE gives Connect a new `t3b_…` token
(stephania-provision stores only its SHA-256 in `tokens.json`, at most 16,
oldest dropped). An admin lists and revokes them:

- `GET /api/v1/credentials/lan-tokens`: `{id, created_unix, current}` per
  token, never the token or its hash; `current` is the token of this
  request.
- `DELETE /api/v1/credentials/lan-tokens/{id}`: revokes one token, e.g. of
  a lost or sold phone. Effective with the next request; event streams
  opened with it end.
- `DELETE /api/v1/credentials/lan-tokens[?keep_current=true]`: revokes all
  (or all but the caller's).

The Studio shows this as "Enrolled phones" in `#/settings`. The control
plane cannot write `tokens.json`, so it keeps the revoked hashes in
`lan-token-revocations.json` next to its database (outside it, so a
database restore after a rejected update cannot undo a revocation) and
drops hashes that have left `tokens.json`. An unreadable revocation list
refuses every enrolled token.

## Approvals

A computer (stephctl) keeps no credential on disk or in a keychain: there
is nothing on it worth stealing. For each operation it asks the owner,
who approves it in Connect with Face ID (`services/control/lib/approvals.rb`,
`contracts/openapi.yaml` `/approvals`).

1. The computer makes a random token (`t3g_` + 64 hex), kept only in
   memory, and sends `POST /api/v1/approvals {client, scope,
   token_sha256}` with no credentials (TLS to the pinned device CA).
2. Connect lists `GET /api/v1/approvals` when it opens and shows "*client*
   wants to *scope*". Approving (`POST /api/v1/approvals/{id}/approve`) or
   denying is an admin write.
3. The computer polls `GET /api/v1/approvals/current` with its token.
   Once approved the token works for its scope's routes only, for one
   hour, or until the computer ends it (`DELETE /api/v1/approvals/current`,
   when stephctl exits).

| Scope | Routes |
|---|---|
| `status` | `GET /system/update`, `/telemetry`, `/telemetry/series`, `/activity` |
| `update` | `GET /system/update`, `POST /system/update/check`, `POST /system/update` |
| `maintenance`, `maintenance_root` | the `/maintenance` routes |

First contact: a computer that has not pinned the device's CA yet fetches
it unverified, sends its request with `first_contact: true` and does not
send its token anywhere yet. When the owner allows it, Connect copies
`stephania-pin:<sha256 of the device CA>` to the clipboard, which reaches
the Mac through Universal Clipboard (elsewhere stephctl asks for the line
to be pasted). stephctl compares it with the certificate it saw: on a
mismatch something else answered, and it stops without ever sending the
token; on a match it pins the CA (`devices.toml`, public data only) and
goes on. Nobody compares a fingerprint by eye.

Rules:
- A request waits 120 s. Only one may wait: a second request while one
  waits refuses both (state `conflict`, Connect warns), so a machine on the
  LAN cannot slip its request in under the owner's approval. There is no
  code or number to compare.
- The token is stored as SHA-256 only, in the control database, so an
  approval for `update` outlives the device's restart into the new
  version.
- Maintenance: Connect sends the maintenance code (the root code for
  `maintenance_root`) with its approval; the approval opens one window
  with it (`POST /api/v1/maintenance/window` with no body), and
  stephania-maint still checks the code, so control alone cannot open a
  shell. The audit names the approval as actor `approval.<id>`; account
  names starting with `approval.` are reserved.
- Not covered by any scope: accounts, credentials, scenes, streaming,
  audio, approvals of others.

## Revocations and update rollback

A rejected update trial puts the pre-update control database back
(docs/UPDATE.md). So that this does not bring back access that was taken
away during the trial, every revocation is also appended to
`revocations.jsonl` next to the database: revoked camera credentials,
ended sessions, and the state of a user after a role, disabled or password
change or a deletion (with the sessions that change ended). The control
plane replays the journal at every start (each entry is idempotent and
matches a user by id, name and creation time); stephania-bootctl empties
it when it takes a new snapshot (the snapshot then contains every entry).

## Factory reset

There is no reset button on a Raspberry Pi 5, so the physical confirmation
is the microSD card: power off, put the card in a computer, create an
empty file named `factory-reset` (`factory-reset.txt` also works) on the
small FAT drive labelled SELECTOR, put the card back and power on.
`stephania-factory-reset.service` (`stephania-provision factory-reset`,
`src/factory_reset.rs`) runs before any Stephania service and removes:

- ownership (the device is claimable over BLE again) and every enrolled
  LAN token;
- the control database: Studio accounts and sessions, camera credentials,
  scenes, templates and audio settings, plus the token revocation list,
  the revocation journal and uploaded assets;
- the bootstrap token (`control.env`; stephania-firstboot makes a new one);
- the maintenance state: SSH user and host CAs, host key, maintenance code
  secret, KRL and window state (docs/MAINTENANCE.md);
- the device PKI (stephania-pki issues a new device CA, PC CA and
  certificates, so pinned phones and `stephctl` must enroll again and PCs
  must install the new PC CA);
- the pre-update snapshot, so no later rollback restores the old database;
- the Wi-Fi profiles Stephania created (`stephania-*`).

The host name, update state and installed slots stay. The trigger file is
removed last, so a power loss during the reset repeats it on the next boot.
Rewriting the whole card is the other way to reset.

## Login throttling

Five failures for a username, or from one client address, lock that key
for 60 s, doubling to at most 15 min (`429 login_throttled`, `Retry-After`).
The client address is the TCP peer, never `X-Forwarded-For`. Only
well-formed usernames get a username key. Unknown usernames cost the same
scrypt work as known ones and get the same `401 invalid_login`, so the
response does not reveal which usernames exist.

The counters are in memory (reset on restart); at most 4096 keys of at most
128 bytes are kept. A full table evicts the least recently failed key that
is not locked; a running lock is never evicted, and when every key is
locked, new keys are refused until the first lock expires.

Password checks are bounded overall, because scrypt holds Ruby's global
lock and would stall every other request: at most 2 run at once and 2 per
second on average (bursts of 10). Beyond that a sign-in is refused without
any work (`429 login_busy`, `Retry-After: 1`) and does not count as a
failure.

## Event streams

`GET /api/v1/events` allows 8 streams in total. One credential (a session
or a token) holds at most 3 and one account at most 4; a new stream beyond
that replaces that credential's or account's oldest stream, so a client
that reconnects also frees the slot its dead connection still held.
Operators cannot take the last 2 slots, which stay for admins. Idle streams
send a keepalive every 15 s, and TCP_USER_TIMEOUT (45 s) drops peers that
stopped acknowledging. Every 15 s the stream re-checks its credential and
ends once the session has expired (idle or absolute) or the enrolled token
was revoked; sign-out, password changes and account changes end streams
immediately.

## Request bodies

Puma refuses bodies over 8 MiB (the image upload limit) before buffering
them, and chunked bodies as soon as they pass it. Before anything is
parsed, every route is limited to 64 KiB except `POST /api/v1/assets`
(8 MiB) (`413 body_too_large`), and `multipart/form-data` is refused
everywhere (`415 unsupported_media_type`).

## Studio

The Studio signs in with an account; a "Connect with the admin token" fallback is
kept for first-time setup and maintenance. Routes: `#/` dashboard,
`#/studio` scenes and layout, `#/audio` program audio, `#/settings`
stream destination (admins edit it, operators see whether it is set),
password and (admins) users and enrolled phones.

## Phone app and PCs

The device has two CAs of its own (crate::pki), both created on first
start and both created again after a factory reset (which empties the PKI
directory):

- the **device CA**, pinned by the phone app and `stephctl`. Its leaf
  covers `<host>.local` and the device's private addresses, because phones
  and `stephctl` reach the device by address when mDNS does not resolve.
  Nothing installs it as a trusted root;
- the **PC CA**, the root a PC installs to open the Studio in a browser.
  It can only vouch for `<host>.local`.

The control plane picks the chain by the TLS server name (SNI,
services/control/lib/tls_sni.rb): a ClientHello that names `<host>.local`
gets the PC CA chain; connections by address (clients send no SNI for an
IP literal) and any other name get the device CA chain.

The phone app (apps/mobile) talks to the management API only through its
native pinned client (`modules/stephania-pinned-fetch`): the TLS chain must
end in a CA whose SHA-256 the device delivered sealed over BLE
(`management.enroll`): `pc_ca_sha256` for the name URL, `ca_sha256` for
address URLs. The leaf must validate with that CA as the only anchor
(dates, signatures, host name), and system roots, proxies, cookies and
redirects are not used. It tries the device's URLs in order (name, then
addresses) and never falls back to weaker trust. A phone enrolled before
the PC CA existed has only `ca_sha256`; its name URL then fails the pin
and it uses the addresses, with its pin unchanged.

The address URLs are what the device PKI certified when the phone enrolled.
A new address (a Wi-Fi join, a DHCP change) re-runs stephania-pki at once
through a NetworkManager dispatcher script
(`os/networkmanager/50-stephania-pki`), not only on its 5-minute timer, and
`management.enroll` waits up to 8 s until every current private IPv4
address is certified. So an enrollment right after a Wi-Fi join over BLE
carries the new address, and the phone has a URL that works where mDNS
does not pass. If the refresh is late, the enrollment carries what is
published. When none of the stored URLs answers later (mDNS blocked by the
network, a new DHCP address, another network), Connect asks the device
over Bluetooth where it is now: `management.urls` returns the current URLs
sealed under the owner key, like the enrollment, and issues no token. The
phone stores them only if the pins are the ones it enrolled (the PC CA may
be new to a phone that enrolled before it existed); a device answering
with another CA must be set up again. It asks at most once a minute and
only when the phone is near the device. A network that isolates its
clients is not helped by this: the address is known but not reachable.
`stephctl` sends no SNI,
so it always gets the device CA chain, which it pins after comparing the
fingerprint of `GET /device-ca.pem` with Connect's maintenance screen.

A PC has no pin. The trusted way to give it the PC CA is the phone: the
"Open on PC" screen fetches `/ca.pem` over the pinned connection, checks it
against `pc_ca_sha256`, and **sends the certificate file itself** through
the system share sheet (AirDrop, e-mail, a shared folder). The person
installs that `stephania-ca.crt` as a trusted root (Windows: Install
Certificate, Local Machine, Trusted Root Certification Authorities; macOS:
Keychain Access, Always Trust) and opens `https://<host>.local:9443/`.

Fallback, when no file can be sent: `GET /ca.pem` and `GET /ca.crt` (no
credentials; on the LAN only over TLS to a certified name) serve the PC CA
in PEM and DER. That download is not authenticated: the PC does not trust
the device yet (the browser shows a certificate warning), and anyone on the
LAN can answer mDNS for `<host>.local` and serve their own CA. The only
protection is comparing fingerprints, so the screen shows the full SHA-256:

1. Download `https://<host>.local:9443/ca.crt`. Accept the browser warning
   for this download only; do not sign in there.
2. Hash the file: `certutil -hashfile stephania-ca.crt SHA256` (Windows),
   `shasum -a 256 stephania-ca.crt` (macOS), `sha256sum stephania-ca.crt`
   (Linux). The DER file's hash is the certificate fingerprint.
3. Install it as a trusted root only if all 64 hex characters match the
   phone; otherwise delete it, since something on the network is
   impersonating the device.

What a PC trusts by installing the PC CA:

- Extended key usage `serverAuth` only, path length 0, key usage
  `keyCertSign`/`cRLSign`: on platforms that enforce EKU chaining (Windows,
  macOS, Chrome, OpenSSL) it cannot vouch for code signing, S/MIME or
  client authentication.
- Name constraints: the only permitted name is DNS `<host>.local`; every
  IPv4 and IPv6 address is an excluded subtree (`0.0.0.0/0`, `::/0`), and
  a permitted e-mail subtree `invalid` excludes every real mailbox. Even
  with `pc-ca-key.pem` stolen from the SD card, nobody can use it to
  impersonate a router, a NAS, `localhost` or another `.local` name to that
  PC (ci/lan-tls-e2e.sh forges such certificates and OpenSSL rejects them).
  URI and directory-name forms are not constrained (rcgen cannot encode URI
  constraints, and rustls rejects every directory-name constraint), so they
  rely on the EKU.
- 10-year validity; the CA key never leaves the device (`pc-ca-key.pem`,
  0600 root).

The device CA has the same profile but also permits the IPv4 private and
link-local ranges and IPv6 ULA (10/8, 172.16/12, 192.168/16, 169.254/16,
fd00::/8), so the pin survives DHCP changes. Only the phone and `stephctl`
trust it, and only for this device. Remove the PC CA from a PC when it no
longer manages the device.

The PC CA is replaced, with a log line, when it is missing, damaged or made
for another host name; PCs must then install the new one, and phones fall
back to the addresses until they enroll again.

The device CA changes only when the device's host name changes (its name
constraint cannot cover the new name; logged, and phones and PCs must be
set up again) or when no client can have pinned it yet. A missing or
damaged CA file is otherwise an error, not a new CA: `ca.pem` is restored
from the chain in `server.pem` when possible, and a lost `ca-key.pem` stops
`stephania-pki` until it is restored or the PKI directory is removed.
