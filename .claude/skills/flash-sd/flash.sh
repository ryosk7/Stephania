#!/usr/bin/env bash
# Write a Stephania release to a microSD card from macOS, no sudo needed:
# download the release ZIP, verify it against the release key committed in
# this repository, format the card FAT32 and extract the ZIP onto it. The
# RAM installer on the card writes the A/B layout at the first boot
# (docs/INSTALL.md).
#
#   flash.sh [version] [diskN]
#
# version: e.g. 0.2.7 (default: the latest release). diskN: the card
# (default: the only external, physical, removable disk; refused when there
# is none, more than one, or it is larger than 512 GB).
set -euo pipefail
repo=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
pub=$repo/os/release/keys/release-signing.pub
fail() { echo "flash-sd: $*" >&2; exit 1; }

tag=${1:+v${1#v}}
tag=${tag:-$(gh release view --repo ryosk7/Stephania --json tagName --jq .tagName)}
disk=${2:-}
if [ -z "$disk" ]; then
  disks=$(diskutil list external physical | sed -n 's#^/dev/\(disk[0-9]*\) (external, physical):#\1#p')
  [ "$(printf '%s\n' "$disks" | grep -c .)" = 1 ] || fail "need exactly one external card, found: ${disks:-none}; pass diskN"
  disk=$disks
fi
info=$(diskutil info "$disk")
grep -q 'Removable Media: *Removable' <<<"$info" || fail "$disk is not removable media"
bytes=$(sed -n 's/.*Disk Size:.*(\([0-9]*\) Bytes).*/\1/p' <<<"$info")
[ "${bytes:-0}" -gt 0 ] && [ "$bytes" -le 512000000000 ] || fail "$disk is ${bytes:-?} bytes; not a microSD card?"

work=${TMPDIR:-/tmp}/stephania-flash-$tag
mkdir -p "$work"
gh release download "$tag" --repo ryosk7/Stephania --dir "$work" --clobber \
  --pattern stephania-os-pi5.zip --pattern SHA256SUMS --pattern SHA256SUMS.sig
# Verify with OpenSSL 3+ (Ed25519 raw signatures); macOS LibreSSL cannot.
ossl=openssl
"$ossl" version | grep -q '^OpenSSL [3-9]' || ossl=/opt/homebrew/opt/openssl@3/bin/openssl
"$ossl" pkeyutl -verify -pubin -inkey "$pub" -rawin -in "$work/SHA256SUMS" -sigfile "$work/SHA256SUMS.sig" >/dev/null \
  || fail "SHA256SUMS is not signed by the release key"
(cd "$work" && grep ' stephania-os-pi5.zip$' SHA256SUMS | shasum -a 256 -c --quiet) || fail "ZIP does not match SHA256SUMS"
echo "verified $tag ZIP against the release key"

diskutil unmountDisk force "/dev/$disk" >/dev/null
diskutil eraseDisk FAT32 STEPHANIA MBRFormat "/dev/$disk" >/dev/null
vol=/Volumes/STEPHANIA
# Some USB card readers drop off the bus right after formatting; wait for
# the new volume and say so if the card is gone.
for _ in $(seq 30); do [ -d "$vol" ] && [ -w "$vol" ] && break; sleep 1; done
if [ ! -w "$vol" ]; then
  diskutil info "$disk" >/dev/null 2>&1 || fail "the card reader disconnected after formatting; unplug and reconnect it, then run again"
  diskutil mount "${disk}s1" >/dev/null 2>&1 || true
  [ -w "$vol" ] || fail "the formatted card did not mount at $vol"
fi
mdutil -i off "$vol" >/dev/null 2>&1 || true
unzip -q -o "$work/stephania-os-pi5.zip" -d "$vol"
find "$vol" -name '._*' -delete
rm -rf "$vol/.Spotlight-V100" "$vol/.fseventsd" 2>/dev/null || true
mkdir -p "$work/zip" && rm -rf "$work/zip"/* && unzip -q -o "$work/stephania-os-pi5.zip" -d "$work/zip"
diff -rq "$work/zip" "$vol" >/dev/null || fail "card contents differ from the ZIP"
sync
diskutil eject "/dev/$disk" >/dev/null
echo "wrote $tag to $disk; insert it into the Pi and power on"
