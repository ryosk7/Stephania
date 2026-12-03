#!/usr/bin/env bash
# stephctl end to end (docs/MAINTENANCE.md, docs/AUTH.md "Approvals"): the
# real CLI against the real control plane (Puma, TLS with the device PKI),
# the real stephania-maint and the real OpenSSH server and client. A script
# plays Stephania Connect: it answers each request over the loopback API
# with the owner's token, sending the maintenance code for maintenance
# requests. stephctl keeps no credential; a first contact checks the CA pin
# "Connect" hands over (pasted on stdin here, Universal Clipboard on a Mac).
# sshd runs as the current user on a free port; STEPHCTL_SSH_USER and
# STEPHCTL_SSH_PORT point the CLI at it instead of maint@<device>:22.
# stephania-maint refuses loopback and the device's own addresses as
# clients, so the "device" (control plane and sshd) listens on one LAN
# address and connections to it leave from another, as from a laptop:
# STEPHANIA_E2E_LAN="<device> <client>" names existing ones; otherwise
# 10.213.0.1 and 10.213.0.2 are added to lo, with a local route that makes
# the second the source for the first (root or passwordless sudo), and
# removed again on exit.
# Usage: ci/stephctl-e2e.sh <dir with stephctl, stephania-maint, stephania-pki>
set -euo pipefail
bins=$(cd "$1" && pwd)
root=$(cd "$(dirname "$0")/.." && pwd)
sshd_bin=$(command -v sshd || echo /usr/sbin/sshd)
[ -x "$sshd_bin" ] || { echo "sshd not found" >&2; exit 1; }
w=$(mktemp -d)
me=$(id -un)
pids=()
pass=0
read -r dev cli <<<"${STEPHANIA_E2E_LAN:-10.213.0.1 10.213.0.2}"
lan_added=
asroot() { if [ "$(id -u)" = 0 ]; then "$@"; else sudo -n "$@"; fi; }
if [ -z "${STEPHANIA_E2E_LAN:-}" ]; then
  lan_added=1
  { asroot ip addr replace "$cli/32" dev lo && asroot ip addr replace "$dev/32" dev lo &&
    asroot ip route replace local "$dev" dev lo table local src "$cli"; } \
    || { echo "need root or sudo -n to add $dev and $cli to lo (or set STEPHANIA_E2E_LAN)" >&2; exit 1; }
fi
free_port() { python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])'; }
port=$(free_port); loop=$(free_port); sshport=$(free_port)
fail() {
  echo "FAIL $*" >&2
  for f in "$w"/*.log "$w"/ctl.err; do [ -f "$f" ] && { echo "--- $f" >&2; tail -30 "$f" >&2; }; done
  exit 1
}
ok() { echo "PASS $*"; pass=$((pass + 1)); }
cleanup() {
  [ -f "$w/sshd.pid" ] && kill "$(cat "$w/sshd.pid")" 2>/dev/null
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done
  wait 2>/dev/null || true
  [ -n "$lan_added" ] && { asroot ip addr del "$dev/32" dev lo; asroot ip addr del "$cli/32" dev lo; } 2>/dev/null
  rm -rf "$w"
}
trap cleanup EXIT

# Device PKI, as stephania-pki issues it on the device.
export STEPHANIA_PKI_DIR=$w/pki
"$bins/stephania-pki" ensure --test-loopback --host stephania-ci --ip "$dev" --port "$port" >/dev/null || [ $? = 10 ] || fail "pki"
ca=$(openssl x509 -in "$w/pki/ca.pem" -outform der | sha256sum | cut -c1-64)

# stephania-maint with sshd started through a stand-in for systemctl.
mkdir -p "$w/principals"
printf 'maint\nmaint-root\n' >"$w/principals/$me"
cat >"$w/sshd_config" <<EOF
Port $sshport
ListenAddress $dev
PidFile $w/sshd.pid
HostKey $w/maint/ssh_host_ed25519_key
HostCertificate $w/maint/ssh_host_ed25519_key-cert.pub
TrustedUserCAKeys $w/maint/user_ca.pub
AuthorizedPrincipalsFile $w/principals/%u
AuthorizedKeysFile none
AuthenticationMethods publickey
PubkeyAcceptedAlgorithms ssh-ed25519-cert-v01@openssh.com
HostKeyAlgorithms ssh-ed25519-cert-v01@openssh.com,ssh-ed25519
PasswordAuthentication no
KbdInteractiveAuthentication no
AllowUsers $me
DisableForwarding yes
PermitUserRC no
MaxAuthTries 2
StrictModes no
UsePAM no
RevokedKeys $w/maint/revoked.krl
LogLevel VERBOSE
EOF
cat >"$w/systemctl" <<EOF
#!/bin/sh
case "\$1" in
  start) "$sshd_bin" -t -f "$w/sshd_config" && "$sshd_bin" -f "$w/sshd_config" -E "$w/sshd.log" ;;
  stop) [ -f "$w/sshd.pid" ] && kill "\$(cat "$w/sshd.pid")" 2>/dev/null; rm -f "$w/sshd.pid"; exit 0 ;;
esac
EOF
chmod +x "$w/systemctl"
STEPHANIA_MAINT_DIR="$w/maint" STEPHANIA_MAINT_SOCKET="$w/maint.sock" STEPHANIA_MAINT_SYSTEMCTL="$w/systemctl" \
  "$bins/stephania-maint" 2>"$w/maint.log" & pids+=($!)
for _ in $(seq 50); do [ -S "$w/maint.sock" ] && break; sleep 0.1; done
[ -S "$w/maint.sock" ] || fail "stephania-maint did not listen"

# The control plane: plain HTTP on loopback (bootstrap token) and TLS for the LAN.
bootstrap=ci-bootstrap-token-0123456789abcdef
(cd "$root/services/control" && STEPHANIA_CONTROL_PORT=$loop STEPHANIA_CONTROL_TLS_PORT=$port STEPHANIA_CONTROL_TLS_BIND=$dev \
  STEPHANIA_CONTROL_TOKEN=$bootstrap STEPHANIA_CONTROL_TOKENS_FILE="$w/tokens.json" STEPHANIA_MAINT_SOCKET="$w/maint.sock" \
  STEPHANIA_ENGINE_SOCKET="$w/none.sock" STEPHANIA_CONTROL_DB="$w/control.db" RACK_ENV=production \
  bundle exec puma -C config/puma.rb config.ru >"$w/puma.log" 2>&1) & pids+=($!)
for _ in $(seq 150); do curl -s -o /dev/null "http://127.0.0.1:$loop/" && break; sleep 0.2; done
window_open() {
  curl -sS --cacert "$w/pki/ca.pem" -H "Authorization: Bearer $bootstrap" "http://127.0.0.1:$loop/api/v1/maintenance" \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["open"])'
}

# Stephania Connect, as a script: waits for one request and allows or
# denies it like the approval sheet (maintenance requests get the code, or
# the root code, from the device's secret). Prints the request it saw.
cat >"$w/phone.py" <<'PY'
import hashlib, hmac, json, struct, sys, time, urllib.request
loop, token, action, state_path = sys.argv[1:5]
def api(method, path, body=None):
    req = urllib.request.Request(f"http://127.0.0.1:{loop}/api/v1{path}", method=method,
        data=None if body is None else json.dumps(body).encode(),
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
    with urllib.request.urlopen(req) as r:
        return json.loads(r.read() or b"null")
def code(root):
    state = json.load(open(state_path))
    secret, last = bytes.fromhex(state["otp_secret"]), state.get("last_code_step") or 0
    if root:
        secret = hmac.new(secret, b"stephania-maint-root-code-v1", hashlib.sha256).digest()[:20]
    while int(time.time()) // 30 < last: time.sleep(0.5)
    step = max(last + 1, int(time.time()) // 30)
    mac = hmac.new(secret, struct.pack(">Q", step), hashlib.sha1).digest()
    o = mac[19] & 15
    return "%06d" % ((struct.unpack(">I", mac[o:o + 4])[0] & 0x7fffffff) % 1000000)
for _ in range(300):
    waiting = [r for r in api("GET", "/approvals") if r["state"] == "pending"]
    if waiting:
        r = waiting[0]
        print(json.dumps(r))
        if action == "deny":
            api("POST", f"/approvals/{r['id']}/deny", {})
        elif r["scope"].startswith("maintenance"):
            api("POST", f"/approvals/{r['id']}/approve", {"code": code(r["scope"] == "maintenance_root")})
        else:
            api("POST", f"/approvals/{r['id']}/approve", {})
        sys.exit(0)
    time.sleep(0.2)
sys.exit("no request reached the phone")
PY
phone() { python3 -I "$w/phone.py" "$loop" "$bootstrap" "$1" "$w/maint/state.json" >"$w/request.json" 2>"$w/phone.log" & phone_pid=$!; }
answered() { wait "$phone_pid" || fail "phone: $(cat "$w/phone.log")"; }
req() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$w/request.json" "$1"; }

export STEPHCTL_CONFIG_DIR=$w/stephctl STEPHCTL_SSH_USER=$me STEPHCTL_SSH_PORT=$sshport
ctl() { "$bins/stephctl" "$@"; }

# First contact: the pin "Connect" hands over must match what answered.
phone allow
rc=0; echo "stephania-pin:$(printf '0%.0s' $(seq 64))" | ctl metrics "$dev:$port" >/dev/null 2>"$w/ctl.err" || rc=$?
answered
[ "$rc" = 3 ] && [ ! -f "$w/stephctl/devices.toml" ] && [ "$(req first_contact)" = True ] \
  && ok "a first contact whose pin names another certificate is refused and nothing is pinned (exit 3)" || fail "impostor: exit $rc $(cat "$w/ctl.err")"
phone allow
for _ in $(seq 20); do
  echo "stephania-pin:$ca" | ctl metrics "$dev:$port" >"$w/metrics.out" 2>"$w/ctl.err" && break
  sleep 0.5; phone allow
done
answered
grep -q '^mem\.used_percent  *[0-9.]* %' "$w/metrics.out" && grep -q "$ca" "$w/stephctl/devices.toml" \
  && [ "$(req client_addr)" = "$cli" ] && [ "$(req scope)" = status ] \
  && ok "first contact: allowed in Connect, the pin matches, the CA is pinned and metrics show" || fail "first contact: $(cat "$w/metrics.out" "$w/ctl.err")"

phone deny
rc=0; ctl metrics >/dev/null 2>"$w/ctl.err" || rc=$?
answered
[ "$rc" = 5 ] && grep -q "denied in Stephania Connect" "$w/ctl.err" && ok "a denied request fails (exit 5)" || fail "deny: exit $rc $(cat "$w/ctl.err")"

# Two requests at once: the device refuses both.
ctl metrics >/dev/null 2>"$w/ctl.err" & ctl_pid=$!
for _ in $(seq 50); do
  curl -s -H "Authorization: Bearer $bootstrap" "http://127.0.0.1:$loop/api/v1/approvals" | grep -q '"pending"' && break; sleep 0.1
done
second=$(curl -sS -o /dev/null -w '%{http_code}' --cacert "$w/pki/ca.pem" -H 'Content-Type: application/json' \
  -d "{\"client\":\"intruder\",\"scope\":\"maintenance_root\",\"token_sha256\":\"$(openssl rand -hex 32)\"}" "https://$dev:$port/api/v1/approvals")
rc=0; wait "$ctl_pid" || rc=$?
[ "$second" = 409 ] && [ "$rc" = 5 ] && grep -q "two requests" "$w/ctl.err" \
  && ok "a request slipped in while another waits refuses both" || fail "conflict: second $second, exit $rc $(cat "$w/ctl.err")"

[ "$(window_open)" = False ] || fail "window open before ssh"
phone allow
out=$(ctl ssh -- echo maint-ok </dev/null 2>"$w/ctl.err") || fail "ssh: $(cat "$w/ctl.err")"
answered
id=$(req id)
[ "$out" = maint-ok ] && grep -q "\"actor\":\"approval.$id\",\"client_addr\":\"$cli\"" "$w/maint.log" \
  && ok "ssh: allowed in Connect (code sent with it) → window → certificate → OpenSSH login, audited as the approval" || fail "ssh output: $out $(cat "$w/ctl.err")"
sleep 0.5
[ "$(window_open)" = False ] && [ ! -f "$w/sshd.pid" ] && ok "the window is closed when ssh exits" || fail "window left open"
[ -z "$(ls "${TMPDIR:-/tmp}" | grep '^stephctl-' || true)" ] && ok "no key or certificate left on disk" || fail "scratch left behind"

phone allow
out=$(ctl ssh --root -- echo root-ok </dev/null 2>"$w/ctl.err") || fail "root ssh: $(cat "$w/ctl.err")"
answered
[ "$out" = root-ok ] && [ "$(req scope)" = maintenance_root ] && grep -q '"event":"maintenance.root_window_opened"' "$w/maint.log" \
  && ok "ssh --root asks for a root session; Connect sends the root code" || fail "root: $out $(cat "$w/ctl.err")"
sleep 0.5

printf 'evidence %s\n' "$RANDOM" >"$w/local.txt"
phone allow
ctl cp "$w/local.txt" "device:$w/remote.txt" 2>"$w/ctl.err" && cmp -s "$w/local.txt" "$w/remote.txt" \
  && ok "cp to the device (scp)" || fail "cp up: $(cat "$w/ctl.err")"
answered; sleep 0.5
phone allow
ctl cp "device:$w/remote.txt" "$w/back.txt" 2>"$w/ctl.err" && cmp -s "$w/local.txt" "$w/back.txt" \
  && ok "cp from the device" || fail "cp down: $(cat "$w/ctl.err")"
answered; sleep 0.5

# Observability (docs/OBSERVABILITY.md).
phone allow
ctl metrics --json 2>"$w/ctl.err" | python3 -I -c 'import json, sys; assert "mem.used_percent" in json.load(sys.stdin)["metrics"]' \
  && ok "metrics --json prints the API response" || fail "metrics --json: $(cat "$w/ctl.err")"
answered
phone allow
ctl metrics mem.used_percent,cpu.percent --range 15m >"$w/metrics.out" 2>"$w/ctl.err" \
  && grep -q '^mem\.used_percent  *[0-9.]* %.*[▁▂▃▄▅▆▇█]$' "$w/metrics.out" \
  && ok "metrics <names> --range summarises the history with a sparkline" || fail "metrics history: $(cat "$w/metrics.out" "$w/ctl.err")"
answered
rc=0; ctl metrics mem.used_percent --range 2h >/dev/null 2>"$w/ctl.err" || rc=$?
[ "$rc" = 1 ] && grep -q "range must be one of" "$w/ctl.err" && ok "an unknown range is refused locally, before asking (exit 1)" || fail "range: exit $rc $(cat "$w/ctl.err")"
phone allow
ctl activity --kind maintenance. --limit 50 >"$w/activity.out" 2>"$w/ctl.err" \
  && grep -q " maintenance\.window_opened  *actor=approval\.$id " "$w/activity.out" \
  && ok "activity lists the window the approval opened" || fail "activity: $(cat "$w/activity.out" "$w/ctl.err")"
answered

ctl --version | grep -qx 'stephctl [0-9][0-9.]*\(-dev\)\{0,1\}' && ok "--version prints only the version" || fail "--version: $(ctl --version)"
rc=0; ctl update everything 2>/dev/null || rc=$?
[ "$rc" = 1 ] && ok "an unknown update target is refused" || fail "update everything: exit $rc"
rc=0; ctl pair x 2>/dev/null || rc=$?
[ "$rc" = 1 ] && ok "there is no pairing any more" || fail "pair: exit $rc"
! grep -rq 't3[bg]_' "$w/stephctl" && [ "$(ls "$w/stephctl")" = devices.toml ] \
  && ok "stephctl keeps no credential: only devices.toml (public pins)" || fail "config dir: $(ls -R "$w/stephctl")"

# A different CA (factory reset, or someone else on that address) is refused.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$w/other.key" -out "$w/other.pem" -days 1 -subj /CN=other 2>/dev/null
python3 -I - "$w/stephctl/devices.toml" "$w/other.pem" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
other = open(sys.argv[2]).read()
text = re.sub(r'ca_pem = """.*?"""', lambda m: 'ca_pem = """\n' + other + '"""', text, flags=re.S)
open(sys.argv[1], "w").write(text)
PY
rc=0; ctl metrics 2>"$w/ctl.err" || rc=$?
[ "$rc" = 3 ] && grep -q "device certificate changed" "$w/ctl.err" && ok "a server that does not chain to the pinned CA is refused before asking (exit 3)" || fail "pin: exit $rc $(cat "$w/ctl.err")"
ctl forget "$dev" 2>/dev/null && ! grep -q "$dev" "$w/stephctl/devices.toml" && ok "forget removes the pin" || fail "forget"
echo "stephctl-e2e: $pass checks passed"
