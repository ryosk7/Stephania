# stephctl

Maintenance, metrics and updates for a Stephania device from a laptop
(docs/MAINTENANCE.md). It keeps no credential: each command asks the
device for one operation and you allow it in Stephania Connect on your
phone (docs/AUTH.md "Approvals"). It wraps the system OpenSSH client;
there are no keys to create or register.

```text
stephctl ssh                       # allow it in Connect, then a maintenance shell
stephctl ssh -- steph status       # one command
stephctl cp bundle.raucb device:   # to the maintenance inbox
stephctl cp device:/var/log/x.log .
stephctl metrics                   # current CPU, memory, temperature, network… (--watch)
stephctl metrics cpu.percent --range 24h   # min/avg/max and a sparkline
stephctl activity --kind maintenance.      # who did what, newest first
stephctl update                    # stephctl, then the device
```

Needs Stephania Connect on the owner's phone and the OpenSSH client
(`ssh`, `scp` ≥ 8.7). The first contact with a device reads the pin Connect
copies when you allow it (Universal Clipboard on a Mac with the same Apple
Account; elsewhere you paste the line).

Files: `devices.toml` in `~/.config/stephctl` (`%APPDATA%\stephctl` on
Windows): names, addresses and the pinned CA. Nothing secret.

Tests:

| Variable | Effect |
|---|---|
| `STEPHCTL_CONFIG_DIR` | another config directory |
| `STEPHCTL_SSH_USER`, `STEPHCTL_SSH_PORT` | test only: log in as another user/port than the device says (ci/stephctl-e2e.sh) |

Exit codes: 2 device unreachable, 3 certificate does not match the pin (or
the pin from Connect), 4 the maintenance window could not be opened,
5 not allowed in Connect (denied, two requests at once, no answer),
6 OpenSSH client missing; otherwise the exit code of `ssh`/`scp`.
