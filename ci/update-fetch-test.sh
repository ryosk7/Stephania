#!/usr/bin/env bash
# os/rauc/stephania-update-fetch against a fake release server: curl, rauc
# and systemctl are stand-ins on PATH that log what they were asked to do.
# What runs on the device for real (RAUC, the trial boot) is covered by
# ci/update-e2e.sh; this covers deciding, downloading and reporting.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
script=$repo/os/rauc/stephania-update-fetch
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail=0

mkdir -p "$work/bin"
cat >"$work/bin/curl" <<'EOF'
#!/bin/sh
# FAKE_LATEST: the tag /releases/latest redirects to ("" = unreachable,
# "none" = a page that is not a release). FAKE_BYTES: bundle contents.
echo "curl $*" >>"$FAKE_LOG"
out= head= effective= url=
while [ $# -gt 0 ]; do
  case $1 in
    -o) out=$2; shift ;;
    -w) effective=1; shift ;;
    -I) head=1 ;;
    --proto|--connect-timeout|--retry|--retry-delay) shift ;;
    -*) ;;
    *) url=$1 ;;
  esac
  shift
done
case $url in https://*) ;; *) echo "curl: refused non-https $url" >&2; exit 1 ;; esac
case $url in
  */releases/latest)
    [ -n "$FAKE_LATEST" ] || exit 6
    [ "$FAKE_LATEST" = none ] && { printf 'https://example.test/login'; exit 0; }
    printf 'https://example.test/o/r/releases/tag/%s' "$FAKE_LATEST" ;;
  */releases/download/*)
    if [ -n "$head" ]; then printf 'HTTP/2 200\r\ncontent-length: %s\r\n\r\n' "${#FAKE_BYTES}"
    else [ -z "${FAKE_DOWNLOAD_FAILS:-}" ] || exit 56; printf '%s' "$FAKE_BYTES" >"$out"
    fi ;;
  *) exit 22 ;;
esac
EOF
cat >"$work/bin/rauc" <<'EOF'
#!/bin/sh
echo "rauc $* $(cat "$2")" >>"$FAKE_LOG"
[ -z "${FAKE_RAUC_REFUSES:-}" ] || { echo "Installation error: $FAKE_RAUC_REFUSES" >&2; exit 1; }
EOF
cat >"$work/bin/systemctl" <<'EOF'
#!/bin/sh
echo "systemctl $*" >>"$FAKE_LOG"
EOF
# macOS has no flock(1); the device (util-linux) does.
command -v flock >/dev/null || printf '#!/bin/sh\nexit 0\n' >"$work/bin/flock"
chmod +x "$work/bin/"*

# run <name> <mode> <installed> <latest> [VAR=value...]: fresh state dir.
run() {
  name=$1 mode=$2 installed=$3 latest=$4; shift 4
  d=$work/$name; mkdir -p "$d/state"
  echo "$installed" >"$d/version"
  : >"$d/log"
  set +e
  env PATH="$work/bin:$PATH" FAKE_LOG="$d/log" FAKE_LATEST="$latest" FAKE_BYTES=signed-bundle \
    STEPHANIA_UPDATE_RELEASES=https://example.test/o/r/releases STEPHANIA_UPDATE_DIR="$d/state" \
    STEPHANIA_VERSION_FILE="$d/version" "$@" sh "$script" "$mode" >"$d/out" 2>&1
  status=$?
  set -e
}
field() { python3 -c 'import json,sys; v=json.load(open(sys.argv[1]))[sys.argv[2]]; print("" if v is None else v)' "$d/state/state.json" "$1"; }
check() { # check <description> <command...>
  if "${@:2}"; then echo "ok   $1"; else echo "FAIL $1 ($name: status $status)"; sed 's/^/     /' "$d/out" "$d/log" "$d/state/state.json" 2>/dev/null; fail=1; fi
}
logged() { grep -qF -- "$1" "$d/log"; }

run same install 0.2.6 v0.2.6
check "the installed release is up to date" test "$status:$(field state)" = 0:up_to_date
check "nothing is downloaded for it" bash -c "! grep -q releases/download '$d/log'"

run older install 0.2.6 v0.2.5
check "an older published release is not installed" test "$(field state)" = up_to_date

run check check 0.2.6 v0.2.7
check "a check reports a newer release" test "$status:$(field state):$(field latest):$(field current)" = 0:available:0.2.7:0.2.6
check "a check downloads nothing" bash -c "! grep -q releases/download '$d/log'"

run natural check 0.2.9 v0.2.10
check "0.2.10 is newer than 0.2.9" test "$(field state)" = available

run install install 0.2.6 v0.2.7
check "install ends rebooting into the trial" test "$status:$(field state)" = 0:rebooting
check "the bundle of that exact tag is downloaded over https" logged "https://example.test/o/r/releases/download/v0.2.7/stephania-os-pi5.raucb"
check "rauc installs the downloaded bundle" logged "rauc install $d/state/bundle.raucb signed-bundle"
check "it reboots once into the other slot" logged "systemctl reboot 0 tryboot"
check "the size is reported" test "$(field size)" = 13
check "the bundle does not stay on the data partition" test ! -e "$d/state/bundle.raucb"

run refused install 0.2.6 v0.2.7 FAKE_RAUC_REFUSES="streaming is active"
check "a refused install fails with RAUC's reason" test "$status:$(field state):$(field message)" = "1:failed:Installation error: streaming is active"
check "a refused install does not reboot" bash -c "! grep -q 'systemctl reboot' '$d/log'"
check "a refused bundle is removed" test ! -e "$d/state/bundle.raucb"

run broken install 0.2.6 v0.2.7 FAKE_DOWNLOAD_FAILS=1
check "a failed download is reported" test "$status:$(field state)" = 1:failed
check "a failed download installs nothing" bash -c "! grep -q '^rauc' '$d/log'"

run offline check 0.2.6 ""
check "no internet is reported, not hidden" test "$status:$(field state)" = 1:failed
check "and says so" bash -c "grep -q 'internet' '$d/state/state.json'"

run captive check 0.2.6 none
check "a page that is not a release is refused" test "$status:$(field state)" = 1:failed

run quoting install 0.2.6 v0.2.7 'FAKE_RAUC_REFUSES=bad "quote" \ and {json}'
check "state.json stays valid JSON whatever RAUC prints" python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$d/state/state.json"

run usage nonsense 0.2.6 v0.2.7
check "an unknown mode is refused" test "$status" = 2

exit $fail
