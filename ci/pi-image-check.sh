#!/usr/bin/env bash
# Structural checks of the Raspberry Pi 5 image variant (it cannot boot in
# QEMU): boot slots carry what the Pi firmware loads, and the kernel,
# device tree and command line are the ones the slot expects.
# Usage: ci/pi-image-check.sh <image-out-dir>
set -euo pipefail
d=$(cd "$1" && pwd)
fail() { echo "FAIL $*"; exit 1; }
for slot in a b; do
  upper=$(echo "$slot" | tr a-z A-Z)
  files=$(mdir -b -i "$d/boot-$slot.vfat" ::/)
  for f in vmlinuz initrd.img bcm2712-rpi-5-b.dtb config.txt cmdline.txt overlays; do
    # mdir -b lists a directory with a trailing slash.
    echo "$files" | grep -qxE "::/$f/?" || fail "boot-$slot lacks $f"
  done
  n=$(mdir -b -i "$d/boot-$slot.vfat" ::/overlays | grep -c '\.dtbo$' || true)
  [ "$n" -gt 0 ] || fail "boot-$slot overlays directory is empty"
  cfg=$(mtype -i "$d/boot-$slot.vfat" ::/config.txt)
  for l in arm_64bit=1 kernel=vmlinuz 'initramfs initrd.img followkernel' dtparam=watchdog=on dtoverlay=ramoops-pi5; do
    echo "$cfg" | grep -qx "$l" || fail "boot-$slot config.txt lacks '$l'"
  done
  cmd=$(mtype -i "$d/boot-$slot.vfat" ::/cmdline.txt)
  echo "$cmd" | grep -q "root=PARTLABEL=rootfs-$slot " && echo "$cmd" | grep -q "rauc.slot=$upper" && echo "$cmd" | grep -q rootwait && echo " $cmd " | grep -q " panic=10 " \
    || fail "boot-$slot cmdline: $cmd"
done
echo "PASS both boot slots carry kernel, initramfs, Pi 5 DTB, overlays, config.txt and their own cmdline"
python3 - "$d" <<'PY'
import gzip, sys
d = sys.argv[1]
raw = open(f"{d}/vmlinuz", "rb").read()
img = gzip.decompress(raw) if raw[:2] == b"\x1f\x8b" else raw
assert img[56:60] == b"ARM\x64", "vmlinuz is not an arm64 Image"
dtb = open(f"{d}/bcm2712-rpi-5-b.dtb", "rb").read()
assert dtb[:4] == b"\xd0\x0d\xfe\xed" and b"raspberrypi,5-model-b" in dtb, "not a Pi 5 device tree"
print("PASS kernel is an arm64 Image; DTB is the Raspberry Pi 5 Model B tree")
PY
# Raspberry Pi OS reference: the Pi 5 kernel from the Raspberry Pi archive
# (versions carry "+rpt"), on Debian trixie.
awk -F'\t' '$1 ~ /^linux-image-.*rpi-2712$/ && $2 ~ /rpt/ {found=1} END {exit !found}' "$d/dpkg.tsv" || fail "Raspberry Pi 2712 kernel package not installed"
grep -q $'^base-files\t13' "$d/dpkg.tsv" || fail "not Debian 13 (trixie) base-files"
echo "PASS Raspberry Pi 5 kernel from the Raspberry Pi archive on Debian 13"
# First-run path and clock: the BLE adapter and the NTP client ship enabled.
r="$d/rootfs"
[ -x "$r/usr/local/bin/stephania-ble" ] || fail "stephania-ble not installed"
[ -L "$r/etc/systemd/system/multi-user.target.wants/stephania-ble.service" ] || fail "stephania-ble.service not enabled"
awk -F'\t' '$1 == "systemd-timesyncd" {found=1} END {exit !found}' "$d/dpkg.tsv" || fail "systemd-timesyncd not installed"
ls "$r/etc/systemd/system/"*.wants/systemd-timesyncd.service >/dev/null 2>&1 || fail "systemd-timesyncd not enabled"
echo "PASS stephania-ble and systemd-timesyncd installed and enabled"
ls "$r/etc/systemd/system/sysinit.target.wants/stephania-trial-log.service" >/dev/null 2>&1 || fail "stephania-trial-log not enabled"
echo "PASS an update trial keeps its log on the data partition (stephania-trial-log enabled)"
# A new address re-runs stephania-pki at once (enrollment address URLs).
dsp="$r/etc/NetworkManager/dispatcher.d/50-stephania-pki"
[ -x "$dsp" ] && [ "$(stat -c '%u %a' "$dsp")" = "0 755" ] || fail "NetworkManager dispatcher script for stephania-pki missing or not root-owned 0755"
echo "PASS NetworkManager dispatcher re-runs stephania-pki on address changes"
# Wi-Fi: brcmfmac asks for the board-specific files first. They are symlinks
# into cypress/ and, for the .bin, through /etc/alternatives, so resolve them
# inside the image rather than on the build host.
awk -F'\t' '$1 == "firmware-brcm80211" && $2 ~ /rpt/ {found=1} END {exit !found}' "$d/dpkg.tsv" || fail "Raspberry Pi firmware-brcm80211 not installed"
awk -F'\t' '$1 == "wireless-regdb" {found=1} END {exit !found}' "$d/dpkg.tsv" || fail "wireless-regdb not installed"
python3 - "$r" <<'PY' || fail "Pi 5 Wi-Fi firmware does not resolve in the image"
import os, sys
root = sys.argv[1]
def resolve(path, hops=0):
    full = root + path
    if hops > 10 or not os.path.lexists(full): return None
    if not os.path.islink(full): return full if os.path.getsize(full) > 0 else None
    t = os.readlink(full)
    return resolve(t if t.startswith("/") else os.path.normpath(os.path.join(os.path.dirname(path), t)), hops + 1)
base = "/usr/lib/firmware/brcm/brcmfmac43455-sdio.raspberrypi,5-model-b"
missing = [base + ext for ext in (".bin", ".txt", ".clm_blob") if resolve(base + ext) is None]
if missing: sys.exit("unresolved: " + ", ".join(missing))
PY
echo "PASS Pi 5 Wi-Fi firmware (firmware-brcm80211 from the Raspberry Pi archive) and wireless-regdb"
# NetworkManager reaches wpa_supplicant by D-Bus activation; without it the
# Wi-Fi device is "unavailable" and never scans.
awk -F'\t' '$1 == "wpasupplicant" {found=1} END {exit !found}' "$d/dpkg.tsv" || fail "wpasupplicant not installed"
[ -x "$r/usr/sbin/wpa_supplicant" ] || fail "wpa_supplicant binary missing"
[ -f "$r/usr/share/dbus-1/system-services/fi.w1.wpa_supplicant1.service" ] || fail "wpa_supplicant D-Bus activation file missing"
echo "PASS wpa_supplicant installed and D-Bus activatable"
# Wi-Fi profiles on the data partition (the root overlay is tmpfs).
grep -qx 'path=/var/lib/stephania/networkmanager' "$r/etc/NetworkManager/conf.d/10-stephania-keyfile.conf" || fail "NetworkManager keyfile path is not on the data partition"
grep -qx 'RequiresMountsFor=/var/lib/stephania' "$r/etc/systemd/system/NetworkManager.service.d/stephania.conf" || fail "NetworkManager does not wait for the data partition"
grep -q '^d /var/lib/stephania/networkmanager 0700 root root' "$r/usr/lib/tmpfiles.d/stephania.conf" || fail "no tmpfiles entry for the NetworkManager profiles"
echo "PASS NetworkManager profiles persist on the data partition"
