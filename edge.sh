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
#   studioapps version
#
# MIT licence. Source: https://github.com/studioappsorg/studio-edge
set -euo pipefail

EDGE_VERSION="0.1.0"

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

usage() { sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; }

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
    version | --version) echo "$EDGE_VERSION" ;;
    help | -h | --help) usage ;;
    *) usage; exit 2 ;;
  esac
}

main "$@"
