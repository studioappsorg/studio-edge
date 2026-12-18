#!/usr/bin/env bash
# Studio Apps edge: one Caddy for every Studio app on a server.
#
# It holds ports 80 and 443 and gets every app's certificates. Each app's installer adds
# a small site file of its own; this script checks the whole configuration before Caddy
# reloads it, so one app's bad file can never take the other apps down.
#
# Installed on the server as /usr/local/bin/studioapps.
#
#   studioapps edge ensure [--email you@example.com]   set up or update the shared Caddy
#   studioapps edge status                             is it running, and what does it serve
#   studioapps edge reload                             check the configuration and reload it
#   studioapps edge logs [NAME]                        Caddy's log, or one app's access log
#   studioapps edge backup [--to DIR]                  back up certificates and site files
#   studioapps site add NAME --file PATH               add or replace an app's site file
#   studioapps site remove NAME                        remove an app's site file
#   studioapps sites                                   list the sites, and whether each answers
#   studioapps encrypt status                          is the apps' data on the encrypted volume
#   studioapps encrypt setup [--size 40G] [--yes]      move every app's data onto an encrypted volume
#   studioapps encrypt finish                          then delete the old, unencrypted copy
#   studioapps encrypt undo                            or put the old copy back (before finish)
#   studioapps encrypt grow --size 80G                 make the volume bigger
#   studioapps version
#
# MIT licence. Source: https://github.com/studioappsorg/studio-edge
set -euo pipefail

EDGE_VERSION="0.2.0"

# These are fixed on purpose: every app trusts forwarded addresses from EDGE_IP only.
NETWORK="studioapps"
SUBNET="172.31.250.0/24"
EDGE_IP="172.31.250.2"
EDGE_CONTAINER="studioapps-edge"

# Overridable for tests and unusual servers.
EDGE_DIR="${STUDIOAPPS_EDGE_DIR:-/opt/studioapps/edge}"
EDGE_IMAGE="${STUDIOAPPS_EDGE_IMAGE:-caddy:2.10}"
SITES="$EDGE_DIR/sites"

# Compose projects of Studio apps whose old-style installers ran their own Caddy.
OLD_STYLE_APPS="astrologystudio mailstudio ledgerstudio formstudio bookingstudio studio"

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33mNote:\033[0m %s\n' "$*" >&2; }
fail() { printf '\033[31mStopped:\033[0m %s\n' "$*" >&2; exit 1; }

usage() { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; }

# ---------------------------------------------------------------------------- helpers

need_root() {
  [ "$(id -u)" = 0 ] || [ "${STUDIOAPPS_ALLOW_NONROOT:-0}" = 1 ] || fail "Run this as root (sudo)."
}

need_docker() {
  command -v docker >/dev/null 2>&1 || fail "Docker isn't installed."
  docker compose version >/dev/null 2>&1 || fail "Docker's compose plugin isn't installed."
  docker info >/dev/null 2>&1 || fail "Docker isn't running (or this user can't use it)."
}

edge_running() {
  [ "$(docker inspect -f '{{.State.Running}}' "$EDGE_CONTAINER" 2>/dev/null || true)" = "true" ]
}

need_edge() {
  edge_running || fail "The shared Caddy isn't running. Start it with: studioapps edge ensure"
}

# Every change to the configuration happens under this lock, which StudioHub also takes.
lock() {
  mkdir -p "$SITES"
  exec 9>"$SITES/.lock"
  flock -w 120 9 || fail "Another change to the shared Caddy is taking too long; try again shortly."
}

caddy_in() {
  docker exec "$EDGE_CONTAINER" caddy "$1" --config /etc/caddy/Caddyfile --adapter caddyfile
}

# Check the whole configuration, then reload it. Prints Caddy's complaint and fails if either step does.
check_and_reload() {
  local out
  if ! out="$(caddy_in validate 2>&1)"; then
    # Caddy logs JSON lines, then the error itself in plain text.
    printf '%s\n' "$out" | grep -v '^{' | tail -n 5 >&2 || true
    return 1
  fi
  if ! out="$(caddy_in reload 2>&1)"; then
    printf '%s\n' "$out" | tail -n 5 >&2
    return 1
  fi
}

valid_name() {
  [[ "$1" =~ ^[a-z][a-z0-9-]{1,40}$ ]] || fail "\"$1\" isn't a site name: use lowercase letters, digits and hyphens, e.g. mailstudio."
}

ip_to_int() {
  local IFS=. a b c d
  read -r a b c d <<<"$1"
  echo $(((a << 24) + (b << 16) + (c << 8) + d))
}

# Do two CIDR ranges overlap?
overlaps() {
  local n1="${1%/*}" l1="${1#*/}" n2="${2%/*}" l2="${2#*/}" s1 e1 s2 e2
  [ "$l1" = "$1" ] && l1=32
  [ "$l2" = "$2" ] && l2=32
  s1=$(($(ip_to_int "$n1") & ~((1 << (32 - l1)) - 1) & 0xffffffff))
  e1=$((s1 + (1 << (32 - l1)) - 1))
  s2=$(($(ip_to_int "$n2") & ~((1 << (32 - l2)) - 1) & 0xffffffff))
  e2=$((s2 + (1 << (32 - l2)) - 1))
  [ "$s1" -le "$e2" ] && [ "$s2" -le "$e1" ]
}

# ---------------------------------------------------------------------------- checks

check_network() {
  if docker network inspect "$NETWORK" >/dev/null 2>&1; then
    local have
    have="$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' "$NETWORK")"
    case " $have " in
      *" $SUBNET "*) return 0 ;;
      *) fail "Docker already has a network called $NETWORK, on ${have:-no subnet} rather than $SUBNET. Remove it (docker network rm $NETWORK) and run this again." ;;
    esac
  fi
  local name subnet
  while read -r name subnet; do
    [ -n "$subnet" ] || continue
    for s in $subnet; do
      case "$s" in *:*) continue ;; esac
      if overlaps "$s" "$SUBNET"; then
        fail "Docker network $name ($s) overlaps $SUBNET, which the shared Caddy needs. Remove or move that network, then run this again."
      fi
    done
  done < <(docker network ls -q | xargs -r docker network inspect -f '{{.Name}} {{range .IPAM.Config}}{{.Subnet}} {{end}}')
  if command -v ip >/dev/null 2>&1; then
    local route
    while read -r route _; do
      case "$route" in */*) ;; *) continue ;; esac
      if overlaps "$route" "$SUBNET"; then
        fail "This server already routes $route (a VPN or the provider's network?), which overlaps $SUBNET, which the shared Caddy needs."
      fi
    done < <(ip -4 route show 2>/dev/null)
  fi
}

check_ports() {
  edge_running && return 0
  local name project ports
  # "|" rather than a tab: read would merge the empty field of a container with no project.
  while IFS='|' read -r name project ports; do
    [ "$name" = "$EDGE_CONTAINER" ] && continue
    case "$ports" in *":80->"* | *":443->"*) ;; *) continue ;; esac
    case " $OLD_STYLE_APPS " in
      *" $project "*)
        fail "$project's own Caddy (container $name) is using ports 80 and 443. Update $project with its newest installer, which moves it onto the shared Caddy, then run this again." ;;
      *)
        fail "The container $name is using ports 80 and 443, which the shared Caddy needs. Stop it, or move it behind the shared Caddy, then run this again." ;;
    esac
  done < <(docker ps --format '{{.Names}}|{{.Label "com.docker.compose.project"}}|{{.Ports}}')
  if command -v ss >/dev/null 2>&1; then
    local line
    line="$(ss -Hltnp '( sport = :80 or sport = :443 )' 2>/dev/null | grep -v docker-proxy | head -n 1 || true)"
    if [ -n "$line" ]; then
      fail "Something else is using port 80 or 443 (nginx, Apache or another proxy?): $line
Studio Apps needs these ports for its shared Caddy. It won't take them over."
    fi
  fi
}

# ---------------------------------------------------------------------------- files

write_files() {
  local email="$1"
  mkdir -p "$SITES" "$EDGE_DIR/snippets" "$EDGE_DIR/data/logs" "$EDGE_DIR/config"
  chmod 700 "$EDGE_DIR/data"

  printf 'ACME_EMAIL=%s\nEDGE_VERSION=%s\n' "$email" "$EDGE_VERSION" >"$EDGE_DIR/.env"

  cat >"$EDGE_DIR/compose.yml" <<COMPOSE
# Written by the Studio Apps edge script ($EDGE_VERSION). Re-running it replaces this file.
name: studioapps-edge

services:
  caddy:
    image: $EDGE_IMAGE
    container_name: $EDGE_CONTAINER
    restart: unless-stopped
    ports:
      - "80:80"
      - "443:443"
      - "443:443/udp"
    networks:
      $NETWORK:
        ipv4_address: $EDGE_IP     # fixed: every app trusts forwarded addresses from here only
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./snippets:/etc/caddy/snippets:ro
      - ./sites:/etc/caddy/sites:ro
      - ./data:/data
      - ./config:/config
    logging:
      driver: local
      options: { max-size: 10m }

networks:
  $NETWORK:
    name: $NETWORK
    ipam:
      config:
        - subnet: $SUBNET
COMPOSE

  # Written in place (not replaced) because it's bind-mounted as a single file.
  {
    echo "# Written by the Studio Apps edge script. Re-running it replaces this file."
    if [ -n "$email" ]; then
      printf '{\n\temail %s\n}\n' "$email"
    fi
    echo
    echo "import /etc/caddy/snippets/*.caddy"
    echo "import /etc/caddy/sites/*.caddy"
  } >"$EDGE_DIR/Caddyfile"

  cat >"$EDGE_DIR/snippets/studio.caddy" <<'SNIPPET'
# Settings every Studio app's site shares. Use it with: import studio <name>
(studio) {
	encode zstd gzip
	header Strict-Transport-Security "max-age=31536000"
	header -Server
	log {
		output file /data/logs/{args[0]}.log {
			roll_size 10MiB
			roll_keep 5
		}
	}
}
SNIPPET
}

open_firewall() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow 80/tcp >/dev/null && ufw allow 443/tcp >/dev/null && ufw allow 443/udp >/dev/null
    say "Opened ports 80 and 443 in the firewall"
  fi
}

# ---------------------------------------------------------------------------- commands

cmd_edge_ensure() {
  local email=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --email) email="${2:-}"; shift 2 ;;
      *) fail "Unknown option for edge ensure: $1" ;;
    esac
  done
  need_root
  need_docker
  lock
  if [ -z "$email" ] && [ -f "$EDGE_DIR/.env" ]; then
    email="$(sed -n 's/^ACME_EMAIL=//p' "$EDGE_DIR/.env")"
  fi
  if [ -n "$email" ] && ! [[ "$email" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]]; then
    fail "\"$email\" isn't an email address."
  fi
  check_ports
  check_network

  local first=1
  [ -f "$EDGE_DIR/compose.yml" ] && first=0
  write_files "$email"
  say "Starting the shared Caddy ($EDGE_IMAGE)"
  local out
  if ! out="$(docker compose --project-directory "$EDGE_DIR" -f "$EDGE_DIR/compose.yml" up -d --remove-orphans --quiet-pull 2>&1)"; then
    printf '%s\n' "$out" | tail -n 5 >&2
    fail "The shared Caddy didn't start (see above)."
  fi

  local ready=0
  for _ in $(seq 1 30); do
    if edge_running && docker exec "$EDGE_CONTAINER" caddy version >/dev/null 2>&1; then ready=1; break; fi
    sleep 1
  done
  [ "$ready" = 1 ] || fail "The shared Caddy didn't start. See: docker logs $EDGE_CONTAINER"
  if [ "$first" = 0 ]; then
    check_and_reload || fail "Caddy refused the configuration in $EDGE_DIR. Fix the site file it names, then run: studioapps edge reload"
  fi
  open_firewall
  say "The shared Caddy is running at $EDGE_IP on the $NETWORK network ($EDGE_DIR)"
}

cmd_edge_reload() {
  need_root
  need_docker
  need_edge
  lock
  check_and_reload || fail "Caddy refused the configuration, so it kept the one it had. Fix the file it names, then try again."
  say "Reloaded"
}

cmd_edge_status() {
  need_docker
  if edge_running; then
    say "The shared Caddy is running ($(docker exec "$EDGE_CONTAINER" caddy version 2>/dev/null | cut -d' ' -f1)) at $EDGE_IP, from $EDGE_DIR"
  else
    say "The shared Caddy isn't running. Start it with: studioapps edge ensure"
  fi
  cmd_sites
}

cmd_edge_logs() {
  if [ $# -gt 0 ]; then
    valid_name "$1"
    local file="$EDGE_DIR/data/logs/$1.log"
    [ -f "$file" ] || fail "No access log for $1 yet ($file)."
    tail -n 200 "$file"
  else
    docker logs --tail 200 "$EDGE_CONTAINER"
  fi
}

cmd_edge_backup() {
  local to="${EDGE_DIR%/*}/backups"
  while [ $# -gt 0 ]; do
    case "$1" in
      --to) to="${2:-}"; shift 2 ;;
      *) fail "Unknown option for edge backup: $1" ;;
    esac
  done
  need_root
  lock
  mkdir -p "$to"
  chmod 700 "$to"
  local file
  file="$to/edge-$(date +%Y%m%d-%H%M%S).tar.gz"
  tar -C "$EDGE_DIR" --exclude=data/logs --exclude=sites/.lock -czf "$file" .env Caddyfile snippets sites data
  chmod 600 "$file"
  say "Backed up the certificates and site files to $file"
}

cmd_site_add() {
  local name="${1:-}" file=""
  [ -n "$name" ] || fail "Usage: studioapps site add NAME --file PATH"
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --file) file="${2:-}"; shift 2 ;;
      *) fail "Unknown option for site add: $1" ;;
    esac
  done
  valid_name "$name"
  [ -n "$file" ] && [ -f "$file" ] || fail "No site file to add (--file PATH)."
  need_root
  need_docker
  need_edge
  lock
  local target="$SITES/$name.caddy" had=0
  if [ -f "$target" ]; then
    cp -p "$target" "$target.previous"
    had=1
  fi
  install -m 0644 "$file" "$target.new"
  mv -f "$target.new" "$target"
  if ! check_and_reload; then
    if [ "$had" = 1 ]; then mv -f "$target.previous" "$target"; else rm -f "$target"; fi
    fail "Caddy refused $name's site file, so it was put back as it was. The other sites carry on."
  fi
  rm -f "$target.previous"
  say "Site $name is live"
}

cmd_site_remove() {
  local name="${1:-}"
  [ -n "$name" ] || fail "Usage: studioapps site remove NAME"
  valid_name "$name"
  need_root
  need_docker
  need_edge
  lock
  local target="$SITES/$name.caddy"
  if [ ! -f "$target" ]; then
    say "There's no site called $name"
    return 0
  fi
  mv -f "$target" "$target.removed"
  if ! check_and_reload; then
    mv -f "$target.removed" "$target"
    fail "Caddy refused the configuration without $name, so it was put back."
  fi
  rm -f "$target.removed"
  say "Site $name removed"
}

cmd_sites() {
  local found=0 file name address upstreams url host code
  printf '%-18s %-36s %-30s %s\n' "SITE" "ADDRESS" "PASSES TO" "ANSWERS"
  for file in "$SITES"/*.caddy; do
    [ -f "$file" ] || continue
    found=1
    name="$(basename "$file" .caddy)"
    address="$(grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*(' "$file" | grep -m1 '{[[:space:]]*$' | sed 's/[[:space:]]*{[[:space:]]*$//')"
    upstreams="$(grep -oE 'reverse_proxy[[:space:]]+[^[:space:]{]+' "$file" | awk '{print $2}' | sort -u | paste -sd, -)"
    code="-"
    host="${address%%,*}"
    host="${host%% *}"
    if [ -n "$host" ] && command -v curl >/dev/null 2>&1 && edge_running; then
      case "$host" in
        http://*) url="$host/"; host="${host#http://}" ;;
        :*) url="http://127.0.0.1$host/"; host="" ;;
        *) url="https://$host/" ;;
      esac
      if [ -n "$host" ]; then
        local hostname="${host%%:*}" port="${host##*:}"
        [ "$port" = "$host" ] && case "$url" in https*) port=443 ;; *) port=80 ;; esac
        code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 --resolve "$hostname:$port:127.0.0.1" "$url" || true)"
      else
        code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "$url" || true)"
      fi
      [ "$code" = "000" ] && code="no answer"
    fi
    printf '%-18s %-36s %-30s %s\n' "$name" "${address:-?}" "${upstreams:--}" "$code"
  done
  [ "$found" = 1 ] || echo "(no sites yet)"
}

# ---------------------------------------------------------------------------- encrypted data volume
#
# Every Studio app keeps its data under /opt/studioapps. `encrypt setup` moves all of it onto an
# encrypted volume (LUKS2, AES-256) kept in one file, unlocked at boot before Docker starts, with
# its key in a root-only file outside the data and outside every backup. Nothing is written to
# disk unencrypted after that. The old copy is kept until `encrypt finish`, so `encrypt undo` can
# put it back if anything looks wrong.
#
# It protects a disk, a snapshot or a copied folder that leaves the server. It doesn't protect a
# server someone has got into while it runs: a server that restarts by itself must unlock its own
# data, so the key is on it. Backups copied off the server are encrypted on their own (StudioHub,
# Inbox).

ENC_ROOT="${STUDIOAPPS_ROOT:-${EDGE_DIR%/*}}"
ENC_FILE="${STUDIOAPPS_VOLUME:-/var/lib/studioapps/data.luks}"
ENC_KEY="${STUDIOAPPS_VOLUME_KEY:-/etc/studioapps/data.key}"
ENC_NAME="${STUDIOAPPS_VOLUME_NAME:-studioapps-data}"
ENC_MAPPER="${STUDIOAPPS_MAPPER_DIR:-/dev/mapper}"
ENC_SYSTEMD="${STUDIOAPPS_SYSTEMD_DIR:-/etc/systemd/system}"
ENC_OLD="$ENC_ROOT.unencrypted"
CRYPTSETUP="${STUDIOAPPS_CRYPTSETUP:-cryptsetup}"
SYSTEMCTL="${STUDIOAPPS_SYSTEMCTL:-systemctl}"
ENC_STAGE="${STUDIOAPPS_STAGE:-/mnt/studioapps-new}"

enc_device() { printf '%s/%s' "$ENC_MAPPER" "$ENC_NAME"; }

# Whether ENC_ROOT is the encrypted volume, mounted.
enc_mounted() {
  local source
  source="$(findmnt -n -o SOURCE --target "$ENC_ROOT" 2>/dev/null || true)"
  [ -n "$source" ] && [ "$(findmnt -n -o TARGET --target "$ENC_ROOT" 2>/dev/null)" = "$ENC_ROOT" ] || return 1
  [ "$(readlink -f "$source")" = "$(readlink -f "$(enc_device)")" ]
}

enc_loop() { losetup -j "$ENC_FILE" -O NAME -n 2>/dev/null | head -n1; }

need_cryptsetup() {
  command -v "$CRYPTSETUP" >/dev/null 2>&1 && return
  if command -v apt-get >/dev/null 2>&1; then
    say "Installing cryptsetup"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q cryptsetup-bin >/dev/null || fail "Couldn't install cryptsetup."
  else
    fail "cryptsetup isn't installed."
  fi
}

stop_apps() { "$SYSTEMCTL" stop docker.socket docker.service 2>/dev/null || "$SYSTEMCTL" stop docker; }
start_apps() { "$SYSTEMCTL" start docker.service; }

# Unlock and mount (at boot, from studioapps-data.service). Safe to run again.
cmd_encrypt_open() {
  need_root
  enc_mounted && return 0
  [ -f "$ENC_FILE" ] || fail "There's no encrypted volume at $ENC_FILE."
  [ -f "$ENC_KEY" ] || fail "The volume's key isn't at $ENC_KEY."
  local loop
  loop="$(enc_loop)"
  [ -n "$loop" ] || loop="$(losetup --find --show "$ENC_FILE")"
  [ -e "$(enc_device)" ] || "$CRYPTSETUP" open --type luks2 --key-file "$ENC_KEY" "$loop" "$ENC_NAME"
  mkdir -p "$ENC_ROOT"
  mount "$(enc_device)" "$ENC_ROOT"
}

cmd_encrypt_close() {
  need_root
  if enc_mounted; then umount "$ENC_ROOT"; fi
  if [ -e "$(enc_device)" ]; then "$CRYPTSETUP" close "$ENC_NAME"; fi
  local loop
  loop="$(enc_loop)"
  [ -z "$loop" ] || losetup -d "$loop"
}

cmd_encrypt_status() {
  if enc_mounted; then
    say "Encrypted: $ENC_ROOT is on the encrypted volume ($ENC_FILE)."
    df -h --output=size,used,avail "$ENC_ROOT" | sed 's/^/    /'
    if [ -f "$ENC_KEY" ]; then echo "    Key: $ENC_KEY"; else warn "The key file $ENC_KEY is missing: the volume won't open at the next start."; fi
    if [ -d "$ENC_OLD" ]; then
      warn "The old, unencrypted copy is still in $ENC_OLD. When everything works, run: studioapps encrypt finish"
    fi
  elif [ -f "$ENC_FILE" ]; then
    warn "There's an encrypted volume at $ENC_FILE, but it isn't open. Open it with: studioapps encrypt open"
    return 1
  else
    say "Not encrypted: $ENC_ROOT is on the server's ordinary disk. Encrypt it with: studioapps encrypt setup"
  fi
}

# A size like 40G, or one worked out: twice what's there now and 5G more, at least 10G.
enc_size() {
  local used_kb free_kb want_kb
  used_kb="$(du -sk "$ENC_ROOT" 2>/dev/null | cut -f1)"
  want_kb=$(( used_kb * 2 + 5 * 1024 * 1024 ))
  [ "$want_kb" -ge $((10 * 1024 * 1024)) ] || want_kb=$((10 * 1024 * 1024))
  mkdir -p "$(dirname "$ENC_FILE")"
  free_kb="$(df -Pk "$(dirname "$ENC_FILE")" | awk 'NR==2 {print $4}')"
  # Leave a tenth of the free space, and room for the copy (the old data stays until finish).
  if [ "$want_kb" -gt $(( (free_kb - used_kb) * 9 / 10 )) ]; then want_kb=$(( (free_kb - used_kb) * 9 / 10 )); fi
  [ "$want_kb" -gt $(( used_kb + 1024 * 1024 )) ] || fail "There isn't enough free disk space: $ENC_ROOT holds $((used_kb / 1024)) MB and the volume needs room for it beside the old copy."
  echo "${want_kb}K"
}

enc_write_units() {
  mkdir -p "$ENC_SYSTEMD/docker.service.d"
  cat >"$ENC_SYSTEMD/studioapps-data.service" <<UNIT
[Unit]
Description=Studio Apps encrypted data volume ($ENC_ROOT)
DefaultDependencies=no
After=local-fs.target systemd-udevd.service
Before=docker.service
ConditionPathExists=$ENC_FILE

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/studioapps encrypt open
ExecStop=/usr/local/bin/studioapps encrypt close

[Install]
WantedBy=multi-user.target
UNIT
  # Docker (and so every app) only starts once the volume is open: an app must never start on the
  # empty folder underneath and think it's a new install.
  cat >"$ENC_SYSTEMD/docker.service.d/studioapps-data.conf" <<UNIT
[Unit]
Requires=studioapps-data.service
After=studioapps-data.service
UNIT
  "$SYSTEMCTL" daemon-reload
  "$SYSTEMCTL" enable studioapps-data.service >/dev/null 2>&1 || "$SYSTEMCTL" enable studioapps-data.service
}

enc_remove_units() {
  rm -f "$ENC_SYSTEMD/docker.service.d/studioapps-data.conf"
  "$SYSTEMCTL" disable studioapps-data.service >/dev/null 2>&1 || true
  rm -f "$ENC_SYSTEMD/studioapps-data.service"
  "$SYSTEMCTL" daemon-reload
}

cmd_encrypt_setup() {
  local size="" yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --size) size="${2:-}"; shift 2 ;;
      --yes) yes=1; shift ;;
      *) fail "Unknown option for encrypt setup: $1" ;;
    esac
  done
  need_root
  enc_mounted && { say "Already encrypted: $ENC_ROOT is on the encrypted volume."; return 0; }
  [ -e "$ENC_FILE" ] && fail "$ENC_FILE is already there. If it's left from an earlier try, remove it first."
  [ -e "$ENC_OLD" ] && fail "$ENC_OLD is already there. If it's left from an earlier try, move it away first."
  [ -d "$ENC_ROOT" ] || mkdir -p "$ENC_ROOT"
  if mountpoint -q "$ENC_ROOT"; then fail "$ENC_ROOT is a disk of its own. Encrypt that disk instead (this works on a folder)."; fi
  need_cryptsetup
  command -v rsync >/dev/null 2>&1 || { DEBIAN_FRONTEND=noninteractive apt-get install -y -q rsync >/dev/null 2>&1 || fail "rsync isn't installed."; }
  [ -n "$size" ] || size="$(enc_size)"
  if [ "$yes" -ne 1 ]; then
    printf 'This moves everything in %s onto an encrypted volume (%s).\nEvery Studio app stops for a few minutes while it copies. Type "encrypt" to go on: ' "$ENC_ROOT" "$size"
    local answer
    read -r answer
    [ "$answer" = "encrypt" ] || fail "Nothing was changed."
  fi

  say "Making the encrypted volume ($size)"
  mkdir -p "$(dirname "$ENC_FILE")" "$(dirname "$ENC_KEY")"
  chmod 700 "$(dirname "$ENC_KEY")"
  ( umask 077; head -c 64 /dev/urandom >"$ENC_KEY" )
  chmod 400 "$ENC_KEY"
  fallocate -l "$size" "$ENC_FILE" 2>/dev/null || truncate -s "$size" "$ENC_FILE"
  chmod 600 "$ENC_FILE"
  local loop
  loop="$(losetup --find --show "$ENC_FILE")"
  undo_volume() {
    umount "$ENC_STAGE" 2>/dev/null || true
    "$CRYPTSETUP" close "$ENC_NAME" 2>/dev/null || true
    losetup -d "$loop" 2>/dev/null || true
    rm -f "$ENC_FILE" "$ENC_KEY"
  }
  if ! "$CRYPTSETUP" luksFormat --batch-mode --type luks2 --cipher aes-xts-plain64 --key-size 512 \
      --key-file "$ENC_KEY" "$loop" || ! "$CRYPTSETUP" open --type luks2 --key-file "$ENC_KEY" "$loop" "$ENC_NAME"; then
    undo_volume
    fail "Couldn't make the encrypted volume. Nothing was changed."
  fi
  mkfs.ext4 -q -L studioapps "$(enc_device)" || { undo_volume; fail "Couldn't format the volume. Nothing was changed."; }
  mkdir -p "$ENC_STAGE"
  mount "$(enc_device)" "$ENC_STAGE"

  say "Stopping the apps and copying their data"
  stop_apps
  if ! rsync -aHAX --numeric-ids "$ENC_ROOT/" "$ENC_STAGE/"; then
    undo_volume; start_apps
    fail "The copy failed. Nothing was changed; the apps are starting again."
  fi
  # Checked: every file the same, byte for byte.
  local differ
  differ="$(rsync -aHAXn --numeric-ids --checksum --itemize-changes "$ENC_ROOT/" "$ENC_STAGE/" | head -n 5)"
  if [ -n "$differ" ]; then
    undo_volume; start_apps
    fail "The copy didn't match ($differ). Nothing was changed; the apps are starting again."
  fi
  umount "$ENC_STAGE"
  rmdir "$ENC_STAGE" 2>/dev/null || true

  say "Swapping it in"
  mv "$ENC_ROOT" "$ENC_OLD"
  mkdir -p "$ENC_ROOT"
  chmod 755 "$ENC_ROOT"
  # The empty folder underneath can't be written to, so nothing lands there if the volume isn't open.
  chattr +i "$ENC_ROOT" 2>/dev/null || true
  mount "$(enc_device)" "$ENC_ROOT"
  enc_write_units
  start_apps
  say "Done: every app's data is on the encrypted volume, and it opens by itself when the server starts."
  echo "    Check your apps now. The old, unencrypted copy is in $ENC_OLD:"
  echo "      studioapps encrypt finish   deletes it, once everything works"
  echo "      studioapps encrypt undo     puts it back instead"
}

cmd_encrypt_finish() {
  need_root
  enc_mounted || fail "$ENC_ROOT isn't on the encrypted volume, so the old copy is still the real one. Nothing was deleted."
  [ -d "$ENC_OLD" ] || { say "There's no old copy left."; return 0; }
  say "Deleting the old, unencrypted copy ($ENC_OLD)"
  rm -rf --one-file-system "$ENC_OLD"
  say "Done. On some disks deleted data stays readable until it's written over; for the strongest"
  echo "    protection, a new server set up encrypted from the start, restored from a backup, is best."
}

cmd_encrypt_undo() {
  need_root
  [ -d "$ENC_OLD" ] || fail "There's no old copy to put back (encrypt finish deleted it)."
  if [ "${1:-}" != "--yes" ]; then
    printf 'This puts back the copy from before encrypting. Anything changed since is lost.\nType "undo" to go on: '
    local answer
    read -r answer
    [ "$answer" = "undo" ] || fail "Nothing was changed."
  fi
  stop_apps
  cmd_encrypt_close
  enc_remove_units
  chattr -i "$ENC_ROOT" 2>/dev/null || true
  rmdir "$ENC_ROOT"
  mv "$ENC_OLD" "$ENC_ROOT"
  rm -f "$ENC_FILE" "$ENC_KEY"
  start_apps
  say "Put back: the apps run from the ordinary disk again."
}

cmd_encrypt_grow() {
  local size=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --size) size="${2:-}"; shift 2 ;;
      *) fail "Unknown option for encrypt grow: $1" ;;
    esac
  done
  need_root
  [ -n "$size" ] || fail "Say how big: studioapps encrypt grow --size 80G"
  enc_mounted || fail "The encrypted volume isn't open."
  truncate -s "$size" "$ENC_FILE"
  losetup -c "$(enc_loop)"
  "$CRYPTSETUP" resize --key-file "$ENC_KEY" "$ENC_NAME"
  resize2fs "$(enc_device)" >/dev/null
  say "The volume is now $size."
  df -h --output=size,used,avail "$ENC_ROOT" | sed 's/^/    /'
}

main() {
  local group="${1:-help}"
  [ $# -gt 0 ] && shift
  case "$group" in
    edge)
      local cmd="${1:-}"
      [ $# -gt 0 ] && shift
      case "$cmd" in
        ensure) cmd_edge_ensure "$@" ;;
        reload) cmd_edge_reload ;;
        status) cmd_edge_status ;;
        logs) cmd_edge_logs "$@" ;;
        backup) cmd_edge_backup "$@" ;;
        *) usage; exit 2 ;;
      esac ;;
    site)
      local cmd="${1:-}"
      [ $# -gt 0 ] && shift
      case "$cmd" in
        add) cmd_site_add "$@" ;;
        remove) cmd_site_remove "$@" ;;
        *) usage; exit 2 ;;
      esac ;;
    sites) need_docker; cmd_sites ;;
    encrypt)
      local cmd="${1:-status}"
      [ $# -gt 0 ] && shift
      case "$cmd" in
        status) cmd_encrypt_status ;;
        setup) cmd_encrypt_setup "$@" ;;
        finish) cmd_encrypt_finish ;;
        undo) cmd_encrypt_undo "$@" ;;
        grow) cmd_encrypt_grow "$@" ;;
        open) cmd_encrypt_open ;;
        close) cmd_encrypt_close ;;
        *) usage; exit 2 ;;
      esac ;;
    version | --version) echo "$EDGE_VERSION" ;;
    help | -h | --help) usage ;;
    *) usage; exit 2 ;;
  esac
}

main "$@"
