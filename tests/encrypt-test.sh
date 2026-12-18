#!/usr/bin/env bash
# Tests `studioapps encrypt` (the encrypted data volume) in a folder of its own: it never touches
# /opt/studioapps, Docker or the server's own services (systemctl is a stand-in that only logs).
#
#   sudo tests/encrypt-test.sh
#
# Where the kernel has device-mapper (a real server or VM), the real cryptsetup is used, so the
# volume really is LUKS2 and the data in it really is encrypted. Without it (a container), a
# stand-in cryptsetup maps the loop device straight through, which still checks everything else:
# the copy, the swap, the boot units, open and close, undo, finish and grow.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
EDGE="$HERE/../edge.sh"
WORK="$(mktemp -d)"
PASSED=0
ok() { PASSED=$((PASSED + 1)); printf '  \033[32mok\033[0m %s\n' "$*"; }
bad() { printf '  \033[31mFAILED\033[0m %s\n' "$*" >&2; exit 1; }

export STUDIOAPPS_ROOT="$WORK/opt/studioapps"
export STUDIOAPPS_EDGE_DIR="$STUDIOAPPS_ROOT/edge"
export STUDIOAPPS_VOLUME="$WORK/var/data.luks"
export STUDIOAPPS_VOLUME_KEY="$WORK/etc/data.key"
export STUDIOAPPS_VOLUME_NAME="studioapps-test-$$"
export STUDIOAPPS_SYSTEMD_DIR="$WORK/systemd"
export STUDIOAPPS_STAGE="$WORK/stage"
export STUDIOAPPS_SYSTEMCTL="$WORK/bin/systemctl"
mkdir -p "$WORK/bin"
printf '#!/bin/sh\necho "$*" >> %s/systemctl.log\n' "$WORK" > "$STUDIOAPPS_SYSTEMCTL"
chmod +x "$STUDIOAPPS_SYSTEMCTL"

REAL=0
if command -v cryptsetup >/dev/null && [ -e /dev/mapper/control ] && dmsetup version >/dev/null 2>&1; then
  REAL=1
  echo "Using the real cryptsetup (device-mapper is here)."
else
  echo "No device-mapper here: using a stand-in cryptsetup."
  export STUDIOAPPS_MAPPER_DIR="$WORK/mapper"
  mkdir -p "$STUDIOAPPS_MAPPER_DIR"
  cat > "$WORK/bin/cryptsetup" <<SHIM
#!/bin/sh
# open --type luks2 --key-file K DEV NAME | close NAME | luksFormat ... DEV | resize ...
case "\$1" in
  open) eval "dev=\\\${\$((\$# - 1))}"; eval "name=\\\${\$#}"; ln -sf "\$dev" "$STUDIOAPPS_MAPPER_DIR/\$name" ;;
  close) rm -f "$STUDIOAPPS_MAPPER_DIR/\$2" ;;
  *) : ;;
esac
SHIM
  chmod +x "$WORK/bin/cryptsetup"
  export STUDIOAPPS_CRYPTSETUP="$WORK/bin/cryptsetup"
fi

cleanup() {
  for m in "$STUDIOAPPS_ROOT" "$STUDIOAPPS_STAGE"; do umount "$m" 2>/dev/null || true; done
  if [ "$REAL" = 1 ]; then cryptsetup close "$STUDIOAPPS_VOLUME_NAME" 2>/dev/null || true; fi
  for l in $(losetup -j "$STUDIOAPPS_VOLUME" -O NAME -n 2>/dev/null); do losetup -d "$l" || true; done
  chattr -i "$STUDIOAPPS_ROOT" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

# Some app data: a database, a file with a known word in it, a hard link and odd permissions.
mkdir -p "$STUDIOAPPS_ROOT/inbox/data" "$STUDIOAPPS_EDGE_DIR/data"
echo "the secret word is pomegranate" > "$STUDIOAPPS_ROOT/inbox/data/mail.txt"
ln "$STUDIOAPPS_ROOT/inbox/data/mail.txt" "$STUDIOAPPS_ROOT/inbox/data/linked.txt"
python3 -c "import sqlite3; c=sqlite3.connect('$STUDIOAPPS_ROOT/inbox/data/inbox.db'); c.execute('create table t(x)'); c.execute(\"insert into t values ('hi')\"); c.commit()"
echo cert > "$STUDIOAPPS_EDGE_DIR/data/cert.pem"
chmod 600 "$STUDIOAPPS_EDGE_DIR/data/cert.pem"
chown 10001:10001 "$STUDIOAPPS_ROOT/inbox/data/inbox.db"
before="$(cd "$STUDIOAPPS_ROOT" && find . -type f -exec sha256sum {} + | sort)"

e() { "$EDGE" encrypt "$@"; }

grep -q "Not encrypted" <<<"$(e status)" && ok "status: not encrypted yet"
e setup --size 200M --yes >/dev/null
grep -q "Encrypted:" <<<"$(e status)" || bad "status should say encrypted"
ok "setup: the data is on the volume"
after="$(cd "$STUDIOAPPS_ROOT" && find . -type f -exec sha256sum {} + | sort)"
[ "$before" = "$after" ] || bad "the files changed in the copy"
ok "every file is the same, byte for byte"
[ "$(stat -c %u "$STUDIOAPPS_ROOT/inbox/data/inbox.db")" = 10001 ] || bad "the owner wasn't kept"
[ "$(stat -c %a "$STUDIOAPPS_EDGE_DIR/data/cert.pem")" = 600 ] || bad "the permissions weren't kept"
[ "$(stat -c %i "$STUDIOAPPS_ROOT/inbox/data/mail.txt")" = "$(stat -c %i "$STUDIOAPPS_ROOT/inbox/data/linked.txt")" ] || bad "the hard link wasn't kept"
ok "owners, permissions and hard links kept"
[ "$(stat -c %a "$STUDIOAPPS_VOLUME_KEY")" = 400 ] && [ "$(stat -c %s "$STUDIOAPPS_VOLUME_KEY")" = 64 ] || bad "the key isn't a private 64-byte file"
ok "the key is root's alone"
grep -q "Requires=studioapps-data.service" "$STUDIOAPPS_SYSTEMD_DIR/docker.service.d/studioapps-data.conf" || bad "Docker doesn't wait for the volume"
grep -q "ExecStart=/usr/local/bin/studioapps encrypt open" "$STUDIOAPPS_SYSTEMD_DIR/studioapps-data.service" || bad "no boot unit"
grep -q "enable studioapps-data.service" "$WORK/systemctl.log" && grep -q "^stop docker" "$WORK/systemctl.log" && grep -q "^start docker" "$WORK/systemctl.log" || bad "systemctl wasn't asked right: $(cat "$WORK/systemctl.log")"
ok "it opens at boot, before Docker, which waits for it"
[ -d "$STUDIOAPPS_ROOT.unencrypted/inbox" ] || bad "the old copy should be kept until finish"
ok "the old copy is kept until finish"
if [ "$REAL" = 1 ]; then
  cryptsetup isLuks "$STUDIOAPPS_VOLUME" || bad "the volume isn't LUKS"
  if grep -q pomegranate "$STUDIOAPPS_VOLUME"; then bad "the data is readable in the volume file"; fi
  ok "the volume is LUKS2, and nothing in it is readable"
fi

# A restart: closed, then opened again by the boot unit.
e close
[ -f "$STUDIOAPPS_ROOT/inbox/data/mail.txt" ] && bad "the data shows with the volume closed"
if touch "$STUDIOAPPS_ROOT/stray" 2>/dev/null; then
  rm -f "$STUDIOAPPS_ROOT/stray"; echo "  (this filesystem doesn't keep the empty folder read-only; a server's does)"
else ok "nothing can be written to the empty folder while the volume is closed"; fi
e open
grep -q pomegranate "$STUDIOAPPS_ROOT/inbox/data/mail.txt" || bad "the data didn't come back on open"
e open
ok "close and open again (as at a restart); opening twice is fine"

# Undo puts the old copy back; then set up again and finish.
e undo --yes >/dev/null
[ ! -e "$STUDIOAPPS_VOLUME" ] && [ ! -e "$STUDIOAPPS_SYSTEMD_DIR/studioapps-data.service" ] || bad "undo left the volume or its unit"
grep -q pomegranate "$STUDIOAPPS_ROOT/inbox/data/mail.txt" || bad "undo didn't put the data back"
grep -q "Not encrypted" <<<"$(e status)" || bad "status after undo"
ok "undo puts everything back as it was"
e setup --size 200M --yes >/dev/null
e finish >/dev/null
[ ! -e "$STUDIOAPPS_ROOT.unencrypted" ] || bad "finish left the old copy"
grep -q pomegranate "$STUDIOAPPS_ROOT/inbox/data/mail.txt" || bad "finish lost the data"
if e undo --yes 2>/dev/null; then bad "undo after finish should stop"; fi
ok "finish deletes the old copy; undo can't follow it"

if e grow --size 300M >/dev/null 2>"$WORK/grow.err"; then
  size_mb=$(df -BM --output=size "$STUDIOAPPS_ROOT" | tail -n1 | tr -dc 0-9)
  [ "$size_mb" -gt 250 ] || bad "grow didn't make it bigger ($size_mb MB)"
  ok "grow makes it bigger, with the apps running"
elif [ "$REAL" = 0 ] && grep -q "Permission denied" "$WORK/grow.err"; then
  echo "  (a container can't grow a mounted filesystem; a server can)"
else
  bad "grow: $(cat "$WORK/grow.err")"
fi

if grep -q "Already encrypted" <<<"$(e setup --yes 2>&1)"; then ok "setup again does nothing"; else bad "setup twice"; fi
e close
echo "$PASSED checks passed."
