#!/usr/bin/env bash
# Real BLE end-to-end (protocol v3) on a Linux host with two virtual LE
# controllers:
#   hci0: stephania-ble (GATT server, supervised like systemd Restart=always)
#         -> stephania-provision (device core)
#   hci1: tests/ble/client.py (independent Python client via BlueZ/bleak)
# Phases: claim/scan/join, then bluetoothd is restarted and the client must
# find the same, still-owned device again (self-healing adapter).
# Requires root (vhci, bluetoothd, D-Bus). Usage:
#   tests/ble/run-e2e.sh <target-dir> [--min-mtu]
set -Eeuo pipefail
target=${1:?target dir with stephania-provision and stephania-ble}
mode=${2:-}
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
# Per-run log directory: runs must not see each other's log lines.
logs=${BLE_E2E_LOGS:-$work}/run-$(basename "$work")
mkdir -p "$logs"
pids=()
cleanup() {
  touch "$work/stop"
  for p in "${pids[@]}"; do sudo kill "$p" 2>/dev/null || true; done
  sudo pkill -x stephania-ble 2>/dev/null || true
  sudo pkill -x bluetoothd 2>/dev/null || true
  sudo pkill -x btvirt 2>/dev/null || true
  sudo systemctl unmask --runtime bluetooth.service 2>/dev/null || true
  wait 2>/dev/null || true
}
trap cleanup EXIT

# Hosted runner kernels differ; some ship hci_vhci only in modules-extra.
if ! sudo modprobe hci_vhci 2>/dev/null; then
  sudo apt-get install -y -qq "linux-modules-extra-$(uname -r)" >/dev/null
  sudo modprobe hci_vhci
fi

start_bluetoothd() {
  sudo /usr/libexec/bluetooth/bluetoothd -n -d >>"$logs/bluetoothd.log" 2>&1 &
  for _ in $(seq 50); do sudo btmgmt --index 0 info >/dev/null 2>&1 && break; sleep 0.1; done
  for i in 0 1; do sudo btmgmt --index "$i" power on >/dev/null; done
}

# Mask, not just stop: while our bluetoothd is down (restart phase) a
# D-Bus call to org.bluez would otherwise activate the system unit, which
# then owns the name and our bluetoothd fails with "Name already in use".
sudo systemctl mask --runtime bluetooth.service 2>/dev/null || true
sudo systemctl stop bluetooth 2>/dev/null || true
sudo pkill -x stephania-ble 2>/dev/null || true
sudo pkill -x bluetoothd 2>/dev/null || true
sudo pkill -x btvirt 2>/dev/null || true
for _ in $(seq 50); do pgrep -x 'bluetoothd|btvirt|stephania-ble' >/dev/null || break; sleep 0.1; done
sudo pkill -9 -x btvirt 2>/dev/null || true
# Controllers of a previous run must be gone, or the new ones get other
# indexes and hci0/hci1 would point at stale devices.
for _ in $(seq 100); do ls /sys/class/bluetooth 2>/dev/null | grep -q '^hci' || break; sleep 0.1; done
if ls /sys/class/bluetooth 2>/dev/null | grep -q '^hci'; then echo "stale controllers: $(ls /sys/class/bluetooth)"; exit 1; fi
# btvirt reuses controller addresses between runs; drop BlueZ's persisted
# remote GATT caches and keys so the client side cannot use stale handles
# from a previous run (disposable test host only).
sudo rm -rf /var/lib/bluetooth/*
sudo btvirt -L -l2 >"$logs/btvirt.log" 2>&1 & pids+=($!)
for _ in $(seq 50); do [ -e /sys/class/bluetooth/hci0 ] && [ -e /sys/class/bluetooth/hci1 ] && break; sleep 0.1; done
test -e /sys/class/bluetooth/hci1 || { echo "virtual controllers missing"; cat "$logs/btvirt.log"; exit 1; }
sudo btmon -w "$logs/btmon.snoop" >/dev/null 2>&1 & pids+=($!)
start_bluetoothd

# A fake LED class device: the claim must blink its code on it.
mkdir -p "$work/led"; printf 'none [mmc0]' >"$work/led/trigger"; echo 0 >"$work/led/brightness"
STEPHANIA_PROVISION_SOCKET="$work/provisioning.sock" STEPHANIA_CREDENTIALS_DIR="$work" \
  STEPHANIA_NETWORK_BACKEND=virtual STEPHANIA_LED="$work/led" \
  "$target/stephania-provision" >"$logs/provision.log" 2>&1 & pids+=($!)
for _ in $(seq 50); do [ -S "$work/provisioning.sock" ] && break; sleep 0.1; done

# Supervisor equivalent to systemd Restart=always RestartSec=1.
(
  while [ ! -e "$work/stop" ]; do
    sudo env STEPHANIA_PROVISION_SOCKET="$work/provisioning.sock" STEPHANIA_BLE_ADAPTER=hci0 \
      "$target/stephania-ble" >>"$logs/ble.log" 2>&1 || true
    echo "stephania-ble exited; restarting" >>"$logs/ble.log"
    sleep 1
  done
) & pids+=($!)
wait_adverts() {
  for _ in $(seq 100); do [ "$(grep -c advertising "$logs/ble.log" 2>/dev/null || true)" -ge "$1" ] && return 0; sleep 0.2; done
  return 1
}
wait_adverts 1

dump() {
  echo "---- stephania-ble"; cat "$logs/ble.log"
  echo "---- provision"; cat "$logs/provision.log"
  echo "---- bluetoothd (tail)"; sudo tail -60 "$logs/bluetoothd.log"
  echo "---- ATT (btmon)"; sudo btmon -r "$logs/btmon.snoop" 2>/dev/null | grep -E "ATT: |Data(\[|:)" | tail -80
}
run_client() {
  if ! sudo timeout 200 python3 "$here/client.py" "$1" --adapter hci1 ${mode:+$mode}; then
    echo "---- client retry with bleak debug logging"
    sudo btmgmt --index 1 info || true
    sudo BLEAK_LOGGING=1 timeout 120 python3 "$here/client.py" "$1" --adapter hci1 ${mode:+$mode} 2>&1 | tail -80 || true
    dump; exit 1
  fi
}

run_client claim
grep -q "claim blink codes on $work/led" "$logs/provision.log" || { echo "stephania-provision did not use the LED"; dump; exit 1; }
# The sequence takes a few seconds and ends by handing the LED back.
for _ in $(seq 150); do [ "$(cat "$work/led/trigger")" = mmc0 ] && break; sleep 0.1; done
[ "$(cat "$work/led/trigger")" = mmc0 ] || { echo "LED trigger not restored after the blink code"; dump; exit 1; }
echo "PASS the claim blinked the LED and restored its trigger"

echo "== restarting bluetoothd (adapter must self-heal)"
sudo pkill -x bluetoothd
for _ in $(seq 50); do pgrep -x bluetoothd >/dev/null || break; sleep 0.1; done
pgrep -x bluetoothd >/dev/null && { echo "bluetoothd did not stop"; exit 1; }
start_bluetoothd
wait_adverts 2 || { echo "stephania-ble did not re-register after bluetoothd restart"; dump; exit 1; }
grep -q "exited; restarting" "$logs/ble.log" && echo "PASS stephania-ble exited and was restarted by its supervisor"

run_client resume
echo "BLE end-to-end ${mode:-default}: passed"
