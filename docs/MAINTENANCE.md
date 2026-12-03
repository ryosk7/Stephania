# Maintenance shell access (design)

Status: the [plan](#plan) is implemented.
`stephania-maint` (`src/maint.rs`, `src/sshcert.rs`, `src/totp.rs`),
`stephania-sshd`, the polkit rule and the nftables table are in the image,
tested by `ci/maint-ssh-e2e.sh` (real OpenSSH) and the QEMU smoke test.
Control serves `/api/v1/maintenance` (tested against the real
`stephania-maint`), and `management.enroll` delivers the code secret to
Connect (tested from the TypeScript client through the real
`stephania-provision` and `stephania-maint`). Connect shows the code behind Face ID or the passcode
(`apps/mobile/src/features/maintenance`); a code computed by the shared
TypeScript module opens a window on the real `stephania-maint` in CI.
`stephctl` (`tools/stephctl`) signs in with the pinned CA, opens windows,
logs in and copies files with the system OpenSSH client, tested end to end
against the real control plane, `stephania-maint` and OpenSSH by
`ci/stephctl-e2e.sh`, and is built for Linux, macOS and Windows with each
release. `steph` (`src/bin/steph.rs`) reads the device directly (status,
whoami, version, logs, services, update status, net, hw, time, disk, diag)
and changes it through `stephania-maint`'s broker socket (restart, reboot,
update apply, window close), tested with the real OpenSSH session by
`ci/maint-ssh-e2e.sh` and on the image by the QEMU smoke test.
`ci/maint-ssh-e2e.sh` also checks the refusals: wrong and reused codes,
the normal code for a root window, a single certificate revoked inside
its window,
loopback and device-own client addresses, certificates for another
account or address than the window's opener, certificates used from
another address, expired, not-yet-valid and revoked (earlier window)
certificates, `maint` certificates for root, non-Ed25519 keys, signing
after a window closed, and a forged actor on the broker socket. It runs
sshd with the image's own `sshd_config` (same PAM, revocation and limit
settings). The QEMU smoke test checks on the image that sessions run in
`stephania-sshd.service`'s cgroup and end, background processes
included, when the window closes, and that a root window logs in as
root. The LAN-only firewall rule is checked on the image; a non-private
source cannot be simulated there.

The owner sometimes needs a shell on the device: read logs, restart a
service, look at the network, collect evidence. Stephania gives that as
**SSH with short-lived certificates**, opened from a laptop with the
`stephctl` CLI and confirmed with a 6-digit code shown in Stephania Connect.
Nobody creates, copies or registers an SSH key; nothing listens for SSH
while no maintenance window is open.

The model follows Teleport (short-lived OpenSSH certificates from a CA,
host certificates instead of trust-on-first-use, a second factor per
access, an audit trail), cut down to one device on a LAN with no proxy.

## Goals

- No long-lived user keys anywhere: every login uses a fresh key pair and
  a certificate valid for minutes.
- Two independent checks before a certificate is signed: a Studio admin
  account (something you know) and a code from the owner's phone
  (something you have).
- The SSH port is closed unless a window is open; it only accepts LAN
  addresses.
- Every window and certificate is attributable (who, from where, when).
- A factory reset revokes everything (docs/AUTH.md, "Factory reset").

## Non-goals (for now)

- Access from outside the LAN, relays or tunnels.
- Root by default: root is a separate, explicit request (see
  [Privileges](#privileges)).
- A browser terminal. The same window and certificate API could back one
  later.
- Android Connect (paused) and Windows-specific polish beyond what the
  OpenSSH client in Windows already provides.

## Overview

```text
laptop: stephctl                         device
────────────────                         ──────
login ── HTTPS (pinned CA) ────────────▶ control: Studio account (admin)
ssh:
  code from Connect ───────────────────▶ control ──unix──▶ stephania-maint
                                          verifies code, opens a 10 min window,
                                          starts stephania-sshd (LAN only)
  fresh Ed25519 key (memory/temp)
  public key ──────────────────────────▶ control ──unix──▶ stephania-maint
  ◀───────────── 5 min user certificate + host CA public key
  ssh -o CertificateFile … ────────────▶ stephania-sshd (port 22)
                                          trusts the user CA; presents a host
                                          certificate, so no host-key prompt
```

## Components

### stephania-maint (new, device)

A small Rust binary (`src/bin/stephania-maint.rs`) running as its own
system user `stephania-maint`. It owns everything that can grant shell
access, so that a compromise of the control plane alone cannot.

- State in `/var/lib/stephania/maint` (0700): the SSH **user CA** and
  **host CA** (Ed25519), the sshd host key and its host certificate, the
  OTP secret, the used code steps, the certificate serial counter and the
  KRL (`revoked.krl`). Created on first boot and again after a factory
  reset (which empties the directory), like the TLS device CA
  (`stephania-pki`).
- Unix socket `/run/stephania-maint/maint.sock`, group `stephania-control`
  (0660), JSON requests like the engine IPC (`contracts/` gets a schema).
- Starts and stops `stephania-sshd.service` through systemd D-Bus. A polkit
  rule (like `systemd/stephania-provision.polkit.rules`) lets the
  `stephania-maint` user manage that unit, restart the units in the
  [steph allowlist](#what-steph-may-change), install RAUC bundles and
  reboot, and nothing else.
- A second socket, `/run/stephania-maint/ops.sock`, group `maint` (0660),
  is the broker for `steph` (see [steph](#steph-on-device-cli)). The
  service is in group `stephania` to read engine status.

Socket operations:

| Operation | Request | Result |
|---|---|---|
| `window.open` | `{actor, client_addr, code, root}` | `{window_id, expires_at, root}`; starts sshd |
| `cert.sign` | `{window_id, public_key, actor, client_addr}` | `{certificate, valid_before, serial, host_ca, principal, user}` · `not_window_opener` unless `actor` and `client_addr` are the window's opener's |
| `cert.revoke` | `{serial, actor}` | `{serial, revoked}`; lists one certificate of the open window in the KRL · `certificate_not_found` for a serial it did not issue · `window_closed` |
| `window.close` | `{window_id?, actor, opener?}` | `{closed}`; stops sshd and ends its sessions. With `opener`, only a window that account opened |
| `status` | `{}` | `{open, window, code_locked_until}`; `window.certificates` lists the window's certificates (`serial`, `valid_before`, `revoked`) |
| `otp.rotate` | `{}` | `{otp_secret}` (hex); closes any open window |

Peers are told apart by uid: the control plane (`STEPHANIA_IPC_ALLOWED_UIDS`)
may call the first five, the provisioning core
(`STEPHANIA_MAINT_ENROLL_UIDS`, `stephania-provision` in group
`stephania-maint`) only `otp.rotate`, which `management.enroll` calls to
give each new Connect enrollment a fresh secret.

Rules enforced here, not in control:

- **Code check.** TOTP (RFC 6238, SHA-1, 6 digits, 30 s step), accepting
  the current step and one step either side. A step that has been used
  once is rejected afterwards (replay), and so is any step before the most
  recent use while the clock is at or past it. If the most recent use lies
  ahead of the device clock (a cold boot without RTC battery or network
  time puts the clock back), current codes are accepted unless their step
  is among the last 32 used, instead of refusing every code until the
  clock catches up. Five wrong codes lock code entry for 60 s, doubling
  to 15 min, the same curve as Studio sign-in.
- **Root code.** A root window needs the root code: the same TOTP over
  a second secret, the first 20 bytes of HMAC-SHA-256(code secret,
  `"stephania-maint-root-code-v1"`). Connect derives it from the secret it
  already holds and shows it apart from the normal code; a normal code is
  refused for a root window (and counts as a wrong code). The control plane
  never sees the secret, so it cannot turn a normal code the owner typed
  into a root window. Both codes share the used-step list, so a step used
  by either works for neither again.
- **Clients.** `client_addr` must be a private IPv4 or IPv6 (ULA) address
  or IPv4 link-local. Loopback and the device's own addresses (the PKI
  endpoint's) are refused, so a request relayed by a compromised control
  plane cannot get a certificate that works from the device itself. IPv6
  link-local clients are refused with a reason: sshd compares the
  interface scope of such a peer and a certificate's `source-address`
  cannot carry one, so the certificate could never match.
- **Window.** One window at a time, 10 minutes to start sessions, closed
  early by `window.close`. Sessions started in the window may run to an
  absolute limit of 60 minutes; closing the window or reaching the limit
  ends them (`KillMode=control-group`). sshd runs without PAM so that
  sessions stay in the unit's cgroup: with PAM, `pam_systemd` would move
  each login into a logind session scope that stopping the unit does not
  touch. The image sets the password field of `maint` and `root` to `*`
  (no password, not locked), which sshd without PAM requires.
- **Opener.** A window belongs to the account and address that opened it.
  `cert.sign` carries the requesting account; certificates are issued only
  to the opener from the opener's address, so another admin cannot take
  over a window without the code. Control shows the window ID only to the
  opener.
- **Certificate.** Signed with the user CA: principal `maint`, or
  `maint-root` when the window was opened with `root` (see
  [Privileges](#privileges)), validity
  from now − 30 s to now + 5 min, key ID `"<actor>@<window_id>"`, serial
  from a counter, `source-address=<client_addr>/32`, and only the
  `permit-pty` extension (no agent, port or X11 forwarding, no user rc).
  Only Ed25519 keys are accepted.
- **Revocation.** `revoked.krl` (sshd `RevokedKeys`, read on every
  authentication) revokes every user certificate serial issued before the
  current window. It is rewritten when a window opens, when it closes and
  when the service starts, so a certificate never works in a later window.
  `cert.revoke` adds one serial of the open window to it at once (any
  admin: one who does not recognise a certificate in the list). That
  certificate starts no new session; sessions it already started keep
  running until the window closes, which is how to end them.
- **Audit.** Every request and result goes to the journal with actor,
  client address, window ID and certificate serial. Control publishes
  window and certificate events on `/api/v1/events` so the Studio can
  show them.

### stephania-sshd.service (new, device)

The Debian OpenSSH server with its own config, never enabled at boot.

```text
# /etc/stephania/sshd_config (in the image)
Port 22
HostKey /var/lib/stephania/maint/ssh_host_ed25519_key
HostCertificate /var/lib/stephania/maint/ssh_host_ed25519_key-cert.pub
TrustedUserCAKeys /var/lib/stephania/maint/user_ca.pub
RevokedKeys /var/lib/stephania/maint/revoked.krl
AuthorizedPrincipalsFile /etc/stephania/ssh_principals/%u   # maint: "maint"; root: "maint-root"
AuthorizedKeysFile none
AuthenticationMethods publickey
PubkeyAcceptedAlgorithms ssh-ed25519-cert-v01@openssh.com
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password   # certificate only, principal maint-root
AllowUsers maint root
DisableForwarding yes
PermitUserRC no
MaxAuthTries 2
LoginGraceTime 20
MaxStartups 10:30:60                # pre-auth connections, at most 3 per client
PerSourceMaxStartups 3
PerSourceNetBlockSize 32:64
ClientAliveInterval 30
ClientAliveCountMax 4
ExposeAuthInfo yes                  # steph reads the certificate key ID for audit
UsePAM no                           # sessions stay in the unit's cgroup
```

The host certificate is signed by the host CA for the names the TLS
certificate already covers (`<host>.local` and the current LAN addresses)
and is reissued when they change, alongside `stephania-pki`.

**Firewall.** An nftables table loaded at boot (`os/nftables/stephania.nft`)
accepts TCP 9443 (the management plane's TLS listener) and UDP 40100
(phone media) only from private, link-local and loopback ranges (`10/8`,
`172.16/12`, `192.168/16`, `169.254/16`, `127/8`, `fc00::/7`,
`fe80::/10`, `::1`), and TCP 22 (sshd) only from the private ranges and
IPv4 link-local (`10/8`, `172.16/12`, `192.168/16`, `169.254/16`,
`fc00::/7`): no loopback, since nothing on the device itself has a reason
to reach the maintenance sshd, and no IPv6 link-local (see Clients).
Everything else is dropped on those ports. On a venue network that hands
out public addresses these services are unreachable, from the internet
and from that network alike; the control plane's host checks stay as a
second layer.

### Privileges

Two levels, chosen when the window is opened. A window is one or the
other; switching means closing it and opening a new one with a new code.

**`maint` (default).** Not root, no `sudo`.

- Member of `systemd-journal` (read all logs).
- Changes go through `steph`, which asks `stephania-maint`; the `maint`
  user itself has no polkit rights.
- Read access to `/var/lib/stephania` except key material.

**`root` (explicit).** Logs in as `root` with a certificate for the
principal `maint-root`; `/etc/stephania/ssh_principals/root` lists only
that principal, so a `maint` certificate can never log in as root.

- Requested with `stephctl ssh --root`; the window request carries
  `root: true` and the **root code**, which Connect shows on the
  Maintenance screen as "Root code", behind the same Face ID / passcode
  unlock as the normal code and one more tap ("Show root code"). The
  normal code does not open a root window (see Root code above).
- Admin role required, as for `maint`. The window lasts 5 minutes to start
  sessions instead of 10, and sessions end after 30 minutes instead of 60.
- Audited as its own event type (`maintenance.root_window_opened`,
  `maintenance.root_certificate_issued`), published on `/api/v1/events`
  with the account name.
- Root can change the running system (the root file system is read-only
  SquashFS with an overlay, so changes outside `/var/lib/stephania` are
  lost on reboot or update). It is the escape hatch, not the way to do
  routine work.

### control (changes)

New endpoints under `/api/v1/maintenance`, admin role only. They accept
a Studio session (cookie + CSRF) or an enrolled owner token.

| Method and path | Body | Result |
|---|---|---|
| `GET /maintenance` | | `{open, window, code_locked_until}`; `window.window_id` only for the account that opened it |
| `POST /maintenance/window` | `{code, root?}` | `201 {window_id, expires_at, sessions_end_at, root, user}` · `401 invalid_code` (also the normal code with `root`) · `409 window_open` · `429 code_throttled` (`Retry-After`) |
| `POST /maintenance/certificate` | `{window_id, public_key}` | `{certificate, valid_before, serial, host_ca, principal, user, host, port}` (`user` is `maint` or `root`) · `403 not_window_opener` · `409 window_closed` |
| `DELETE /maintenance/certificates/{serial}` | | `204` · `404 certificate_not_found` · `409 window_closed`; any admin |
| `DELETE /maintenance/window` | | `204` |

`503 maintenance_unavailable` when `stephania-maint` does not answer,
`503 maintenance_failed` when sshd could not be started. Opening, closing
and certificate issuance (`maintenance.certificate_issued`,
`maintenance.root_certificate_issued`: actor, serial, valid_before,
client_addr) and revocation (`maintenance.certificate_revoked`: actor,
serial) are also published on `/api/v1/events`; the events carry no
window ID.

Control passes the account name (`owner` for an owner token) as `actor`
and the TCP peer address (never `X-Forwarded-For`) as `client_addr`; it never sees the OTP secret or any CA key. Non-browser
clients send no `Origin` header, which the existing check already allows.
Account names that the maintenance audit uses for other identities
(`owner`, `root`, `maint`, `maint-root`, `steph`, `stephania`,
`stephania-maint`, `stephania-control`, `unknown`) cannot be created; an
older account with such a name gets `409 reserved_username` from the
maintenance routes. Disabling, deleting or changing an account (role,
password) closes the window it opened, which stops sshd and ends its
sessions.

`stephctl login` gets the device CA from the unauthenticated
`GET /device-ca.pem` (`/ca.pem` on devices from before the PC CA; the TLS
server also sends it in its chain) and shows its fingerprint before
trusting it. It sends no TLS server name, so the device always answers
with the device CA chain (docs/AUTH.md).

### Stephania Connect (changes)

- **Secret delivery.** `management.enroll` (BLE, sealed to the owner key)
  returns one more field, `otp_secret` (20 random bytes, base64). Connect
  stores it in its own secure-store item with `requireAuthentication`
  (iOS keychain access control for the current Face ID / Touch ID set,
  Android Keystore user authentication), separate from the device's token
  and CA pin, so the OS releases it only after biometrics, not merely
  because the phone is unlocked. On a phone without biometrics it stays
  in the token's item and only the in-app Face ID or passcode prompt
  guards it; it moves to the protected item once biometrics are set up
  (and secrets stored by older app versions move the same way). Changing
  the enrolled faces or fingerprints invalidates the protected item; the
  app then asks to set the device up again. No QR code, no key shown to
  the user. A re-enroll rotates it.
- **Codes.** The device screen links to a "Maintenance" screen: the current
  6 digits, a countdown ring, tap to copy. "Show root code" adds the root
  code (derived from the same secret, see Root code) in a separate,
  warning-outlined card; phones enrolled before root codes existed show it
  without a new enrollment. Showing it requires Face ID or
  Touch ID (the passcode on phones without biometrics), the secret is read
  only then, and leaving the app hides it and drops it from memory again. Phones set up before
  this get a prompt to set the device up again.
- **Clock.** The device may have no RTC battery and no internet, so its
  clock can be off. When Connect reaches the device over the LAN it
  records the offset from the HTTPS `Date` header (control sends it on
  every response) and computes codes on the device's time, measuring again
  every few minutes. Without an offset from the last 5 minutes it uses the
  phone's time and says so.
- **Use from a Mac.** One button on the Maintenance screen: after Face ID
  (or the passcode), Connect asks the device over Bluetooth for a token of
  the computer's own (`management.enroll`, sealed to the owner key), keeps
  the rotated code secret it carries, and copies a pairing string for
  `stephctl pair` (below). Nobody compares a fingerprint: the string
  carries the CA pin Connect got from the device. On a Mac with the same
  Apple account the clipboard is shared (Universal Clipboard).

## stephctl (CLI)

A single static binary for macOS, Linux and Windows. Rust, in this
workspace (`tools/stephctl`), built with rustls (pinned CA, no system
trust store), `ssh-key` for key generation and certificates, and mDNS
discovery. It wraps the system `ssh`/`scp` rather than implementing SSH.
Released with each `v*` tag next to the OS image.

### Commands

```text
stephctl pair [<pairing>]          pair with the string Connect copied (no password)
stephctl login [<device>]          trust a device and sign in to it
stephctl logout [<device>]         forget the session or revoke the pairing (keeps the CA pin)
stephctl devices                   list known devices, session state
stephctl ssh [<device>] [--root] [-- <command…>]   open a maintenance shell or run a command
stephctl cp <src> <dst>            copy files (scp syntax; device:path)
stephctl window [<device>] [--close | --revoke <serial>]
                                   show or close the current window (with its
                                   certificates), or revoke one certificate
stephctl forget <device>           remove the device, its pin and session
stephctl metrics [<device>] [<name>[,<name>…] [--range <r>]] [--watch] [--json]
                                   current metrics, or a summary of their history
stephctl activity [<device>] [--kind <prefix>] [--limit <n>] [--json]
                                   the activity log, newest first
```

`<device>` is a name from `stephctl devices`, a `<host>.local` name or an
address. With one known device it can be left out; with none, `login`
browses `_stephania._tcp` and lists what it finds.

### `stephctl pair`

The way to start. Connect's "Use from a Mac" copies

```text
stephania-pair:1?host=<host>.local[&ip=<address>…]&port=<port>&ca=<sha256>&token=t3b_<64 hex>&id=<8 hex>
```

(examples and refused variants: `contracts/fixtures/pairing/v1.json`,
tested by both Connect and stephctl). `stephctl pair` reads it from the
argument, the macOS clipboard or a prompt, and checks every field's shape
(only `.local` names, only private, link-local or ULA addresses). It
fetches `/device-ca.pem` from the listed addresses (then mDNS) and pins it
only if its SHA-256 equals `ca`; something answering with another CA is
refused (exit 3). It then checks the token against the device and stores
it like a session; a pairing read from the clipboard is cleared from it.

The token is an enrolled owner token (docs/AUTH.md) of this computer
alone: the device audits its maintenance as `owner`, and it is revoked by
`stephctl logout`, by "Enrolled phones" in the Studio, or by a factory
reset. The per-window code from Connect is still required for `ssh` and
`cp`, so a copied pairing alone does not open a shell.

When the device does not answer, stephctl checks whether the OS routes its
address into a VPN tunnel (Cloudflare WARP and similar clients route
private ranges into theirs) and says so, with what to exclude.

### `stephctl login`

For Studio accounts.

1. Resolve the device (mDNS, or the given name/address, port 9443).
2. **First contact only:** fetch the CA certificate, compute its SHA-256
   and print its first 16 bytes as 8 groups of 4 upper-case hex digits
   (`shortFingerprint` in `packages/provisioning-client`). The
   user compares it with the fingerprint on the device screen in Connect
   and confirms. The pin is saved; later connections fail hard if the CA
   changes (factory reset: `stephctl forget` and log in again).
3. Ask for username and password (`POST /api/v1/auth/session`). The
   account must be an admin to use `ssh`/`cp`.
4. Keep the session value and CSRF token in the OS credential store
   (macOS Keychain, Secret Service on Linux, Windows Credential Manager).
   The Studio's limits apply (12 h idle, 7 days absolute).

Files: `~/.config/stephctl/devices.toml` (name, addresses, port, CA pin;
no secrets), per-OS equivalent on Windows.

### `stephctl ssh`

1. Use the saved session; if it has expired, run the login prompt again.
2. If no window of the requested level is open (`GET /maintenance`),
   prompt `Code from Stephania Connect:` and `POST /maintenance/window`
   (with `root: true` for `--root`; the prompt then asks for the
   `Root code from Stephania Connect:`).
3. Generate a fresh Ed25519 key pair in memory. Write the private key, the
   certificate and a `known_hosts` file into a new 0700 temporary
   directory.
4. `POST /maintenance/certificate` with the public key.
5. Run the system client:

   ```text
   ssh -F none \
       -o IdentitiesOnly=yes -o IdentityAgent=none \
       -o IdentityFile=<tmp>/id -o CertificateFile=<tmp>/id-cert.pub \
       -o UserKnownHostsFile=<tmp>/known_hosts -o GlobalKnownHostsFile=none \
       -o StrictHostKeyChecking=yes -o HostKeyAlias=<host>.local \
       -p <port> -l maint -- <address> [command…]   # -l root with --root
   ```

   with `known_hosts` holding
   `@cert-authority <host>.local,<addresses> <host CA public key>`.
   What the device returns is checked first: the login user must be
   `maint` or `root`, and the certificate and host CA must each be one
   well-formed key line, so a compromised device cannot pass options to
   the local `ssh` or add `known_hosts` entries. `--` keeps the address
   and anything after it from being read as options.
6. When `ssh` exits, overwrite and delete the temporary directory. The
   certificate expires within 5 minutes anyway.

`stephctl cp` does the same with `scp`. `--keep-window` leaves the window
open after exit; by default the CLI closes it when the last session it
started ends.

### `stephctl metrics` and `stephctl activity`

Read-only views of what the device observes (docs/OBSERVABILITY.md),
with the same pairing or session as the other commands; no maintenance
window or code is needed.

- `stephctl metrics` prints the latest 1 s sample (`GET /telemetry`) as a
  table sorted by name, values in their units (KiB/MiB/GiB, B/s, %, °C,
  MHz; `cpu.throttled` as words, `none` when clear). `--watch` prints it
  again every 2 s until Ctrl-C, clearing the screen only on a terminal.
- `stephctl metrics cpu.percent,mem.used_percent --range 6h` summarises
  each metric over the range (`GET /telemetry/series`; `15m`, `1h` (the
  default), `6h`, `24h`, `7d` or `30d`): minimum, average, maximum and
  last of the averages, the highest maximum, and a sparkline of the
  averages (at most 60 characters). A name without data is an error that
  lists the metrics that have some. With one argument, a known device
  name wins over a metric name.
- `stephctl activity` prints the activity log (`GET /activity`), newest
  first: time (UTC), event and its data as `key=value` pairs. `--kind
  maintenance.` keeps events whose name starts with it; `--limit` takes
  1 to 1000 (default 100). Admin accounts and paired computers only; an
  operator account gets exit 5.

### Versions and updates
stephctl and the device's software come out together, in the same release.
- `stephctl version`: this stephctl, each known device (installed version
  and the state of its network update) and the latest release.
- `stephctl update`: stephctl first, then every known device, to the
  latest release. `stephctl update stephctl` and
  `stephctl update device [<device>]` do one of them; `--check` only
  looks; `--no-wait` returns once the device has started.
- stephctl replaces itself only with a newer release whose SHA256SUMS is
  signed by the release key built into it (os/release/keys/), after the
  archive matched the signed hash and the new program reported that
  version. On macOS the keychain asks once whether the new program may use
  the stored pairing.
- The device downloads and installs its update itself and comes back on
  the new version, or on the old one if the new one is unhealthy
  (docs/UPDATE.md "Updating from the network"). Admin accounts and paired
  computers only (operators: exit 5).

`--json` prints the API response as it is. Parameters are checked as the
device checks them (range names, metric names `^[a-z0-9_.-]{1,64}$`, 1 to
16 of them, kind `^[a-z_.]{1,64}$`), so a typo fails with exit 1 before
any request.

### Errors

| Situation | Message (exit code) |
|---|---|
| CA does not match the pin | `device certificate changed: refusing (run 'stephctl forget' after a factory reset)` (3) |
| Wrong code | `code not accepted` (4), up to 3 prompts |
| Throttled | `too many wrong codes, try again in <n> s` (4) |
| Not admin | `this account cannot open maintenance` (5); for `activity`, `this account cannot read the activity log (admins only)` (5) |
| Window closed meanwhile | asks for a new code (4) |
| `ssh` not found | `OpenSSH client not found in PATH` (6) |
| Device unreachable | `cannot reach <device> on the LAN` (2) |

## steph (on-device CLI)

`steph` is the command people use once they are on the device. It covers
routine maintenance so that a root window is rarely needed, and it is the
same for `maint` and `root` sessions. One Rust binary,
`/usr/bin/steph` (`src/bin/steph.rs`), reusing the engine crate's IPC,
`bootctl` and NetworkManager code.

`stephctl` runs on the laptop and gets you in; `steph` runs on the device
once you are in. `stephctl ssh -- steph status` runs one command.

### Principles

- **Reads directly, changes through the broker.** Read-only commands read
  the journal, `/proc`, `rauc status`, `stephania-bootctl` state,
  NetworkManager and `vcgencmd` themselves. Anything that changes the
  device goes to `stephania-maint` over `ops.sock`, which checks it,
  performs it and audits it. Root uses the same path, so its routine
  changes are audited the same way.
- **Audited with the window.** `stephania-maint` names the open window's
  account and ID (`<account>@<window>`, the key ID of the session
  certificates) and the caller's uid in every change it logs. The key ID
  `steph` reads from the session certificate (sshd's `ExposeAuthInfo`) and
  sends is only a claim, kept as `claimed_actor`.
- **Broadcast first.** A command that would interrupt the stream (restart
  the engine or the phone receiver, reboot, apply an update) is refused
  while on air. `--while-live` overrides it after the device name is
  typed back.
- **Machine-readable.** Every read command takes `--json`; the shapes are
  in `contracts/steph.schema.json` and are the same the maintenance API
  would return, so a Studio page can reuse them later.
- Plain output, no colour when not a TTY, exit code 0 on success.

### Commands

```text
steph status                    one screen: version, slot, uptime, engine and
                                stream state, sources, network, temperature,
                                throttling, data partition use, window time left
steph whoami                    session: user, level (maint/root), account,
                                window ID, certificate expiry, window time left
steph version                   OS version, slot, engine/control/Studio versions

steph logs [<service>] [-f] [-n <lines>] [--since <time>] [--boot <n>]
                                journal of one service or of all Stephania
                                units; services by short name (below)
steph services                  every Stephania unit: active state, since,
                                restarts, memory
steph restart <service>         restart one service (allowlist, broker)
steph reboot                    reboot into the committed slot (broker)

steph update status             slots A/B, booted, primary, state, trial boot
steph update apply <bundle>     verify and install a .raucb, then trial boot
                                (copy it first with `stephctl cp`)

steph net                       interfaces, addresses, Wi-Fi SSID and signal,
                                mDNS name, management URLs, default route
steph hw                        temperature, throttling history, bootloader,
                                USB tree, capture devices (V4L2), audio inputs
steph time                      device clock, NTP sync, RTC presence and
                                battery, offset to the laptop (given by stephctl)
steph disk                      data partition and overlay usage

steph diag [-o <file>|-]        evidence bundle (tar.gz) as collect.sh does,
                                secrets excluded; `-` writes to stdout:
                                stephctl ssh -- steph diag -o - > diag.tar.gz
                                (assembled in a fresh 0700 directory with a
                                random name, since /tmp is shared by maint
                                and root sessions; the default output name
                                is never written through an existing file)

steph window close              end this window and its sessions now
```

Service short names: `engine` (`stephania`), `control`, `phone`, `ble`,
`provision`, `pki`, `update` (`stephania-update-confirm` and the deadline
timer).

### What steph may change

| Command | Done by | `maint` | `root` | Refused while on air |
|---|---|---|---|---|
| `restart control`, `ble`, `provision`, `pki` | broker | yes | yes | no |
| `restart engine`, `phone` | broker | yes | yes | yes |
| `reboot` | broker | yes | yes | yes |
| `update apply` | broker (`stephania-update`) | yes | yes | yes |
| `window close` | broker | yes | yes | no |
| everything else that changes the system | root shell | no | yes | — |

Not in `steph` on purpose: Wi-Fi changes, accounts, tokens and factory
reset. They stay with the owner-authenticated paths (Connect over BLE,
the Studio, the factory reset by a file on the card's SELECTOR partition),
so a maintenance window cannot take over the device. (The `maint` user
cannot write the SELECTOR partition; a root window can, but root already
controls the device.)

`ops.sock` operations: `ops.restart {unit, actor, force}`,
`ops.reboot {actor, force}`, `ops.update_apply {path, actor, force}`,
`ops.window_close {actor}`. `unit` must be in the allowlist; `path` must be
a regular file under `/var/lib/stephania/inbox` and is verified by RAUC
as usual. The inbox (group `maint`, 0770, cleared at boot and when the
window closes) is where `stephctl cp <file> device:` puts uploads by
default; it is separate from `/var/lib/stephania/maint`, which only the
broker can read.

### Errors

| Situation | Message (exit code) |
|---|---|
| Change refused while on air | `on air: this would interrupt the stream (use --while-live)` (3) |
| Unit not in the allowlist | `steph cannot restart <unit>` (4) |
| Bundle rejected by RAUC | RAUC's message (5) |
| Broker unreachable | `stephania-maint is not running` (6) |
| Window expired during the command | `maintenance window closed` (7) |

## Revocation and reset

- Certificates expire in 5 minutes; closing a window stops sshd and ends
  its sessions, and revokes every certificate issued so far in the KRL
  (`revoked.krl`), so none of them works in a later window.
- Disabling, deleting or changing the account that opened a window closes
  it.
- One certificate can be revoked inside a window
  (`DELETE /maintenance/certificates/{serial}`, `stephctl window --revoke
  <serial>`): it starts no new session. Sessions it already started end
  when the window closes.
- Factory reset (docs/AUTH.md) empties `/var/lib/stephania/maint` before
  stephania-maint starts: new CAs, new OTP secret, new host key, no KRL or
  window. It also deletes the Studio accounts and sessions and the device
  PKI, so old pins in `stephctl` and Connect stop working and the new
  owner enrolls again.

## Threats considered

| Threat | Mitigation |
|---|---|
| Stolen Studio password | Also needs the code from the owner's phone; another admin's open window gives it nothing (certificates go only to the opener, from the opener's address) |
| Stolen phone | The code secret is released by the OS only after Face ID / Touch ID (in-app passcode prompt on phones without biometrics); still needs the Studio password |
| Control plane compromised | Holds no CA key or OTP secret; can only relay a code the user types. Loopback and the device's own addresses get no certificate and loopback cannot reach port 22, so a relayed code does not give the device itself a shell. A normal code cannot be relayed as a root window: root needs the separate root code |
| Code phishing | LAN only, pinned TLS in `stephctl`; codes are single-use and live 30–90 s |
| Leaked certificate or key | Valid ≤ 5 min, bound to the client address, revocable on its own in the window, revoked when its window closes |
| LAN host holding pre-auth connections | `PerSourceMaxStartups 3`, `MaxStartups 10:30:60`, `LoginGraceTime 20` (many source addresses can still fill the global limit) |
| Port scanning from outside | sshd not running outside a window; nftables drops non-private sources |
| Host impersonation | Host certificate from the device's host CA; no TOFU prompt |
| `maint` certificate used for root | Root accepts only the `maint-root` principal, issued only for a root window |

## Plan

1. `stephania-maint`: CAs, OTP, socket, audit; unit and polkit rule;
   nftables table; `stephania-sshd` unit and config; image changes.
2. Control endpoints and OpenAPI; `management.enroll` adds `otp_secret`
   (BLE contract and fixtures).
3. Connect: secret storage, code view with Face ID, clock offset,
   fingerprint.
4. `stephctl`: login, ssh, cp, window, devices; release builds.
   `steph`: read commands first (status, logs, services, update status,
   net, hw, time, disk, diag), then the brokered changes.
5. CI: virtual-lab test opening a window, signing a certificate and
   logging in with the real OpenSSH client; negative tests (wrong code,
   replay, expired certificate, non-private source, window closed).

## Open questions

- Should operators (not only admins) be able to read logs through a
  narrower principal?
- Window and certificate lifetimes (10 min / 5 min / 60 min) need a
  check against real maintenance work.
- Name of the CLI (`stephctl` is a working name).
- Ending the running sessions of a single revoked certificate (today they
  end with the window).
- A Studio page for the maintenance window and its certificates (today:
  `stephctl window` and the `/api/v1/events` stream).
