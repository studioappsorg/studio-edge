#!/usr/bin/env bash
# Tests edge.sh against a real Docker. They take over ports 80 and 443 and the studioapps
# network, so run them on a throwaway VM or a CI runner, never on a server in use:
#
#   sudo tests/edge-test.sh
#
# Needs: Docker with compose, curl, and the Caddy image edge.sh uses (STUDIOAPPS_EDGE_IMAGE).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
EDGE="$HERE/../edge.sh"
WORK="$(mktemp -d)"
export STUDIOAPPS_EDGE_DIR="$WORK/edge"
IMAGE="${STUDIOAPPS_EDGE_IMAGE:-caddy:2.10}"
PASSED=0

cleanup() {
  docker rm -f studioapps-edge t-app-one t-app-two t-squatter >/dev/null 2>&1 || true
  docker network rm studioapps t-clash >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT
cleanup_quiet() { docker rm -f studioapps-edge >/dev/null 2>&1 || true; }

ok() { PASSED=$((PASSED + 1)); printf '  \033[32mok\033[0m %s\n' "$*"; }
bad() { printf '  \033[31mFAILED\033[0m %s\n' "$*" >&2; exit 1; }
expect_fail() { # expect_fail "what" "text in the error" command...
  local what="$1" text="$2" out
  shift 2
  if out="$("$@" 2>&1)"; then bad "$what: it should have stopped"; fi
  grep -qF -- "$text" <<<"$out" || bad "$what: expected \"$text\" in: $out"
  ok "$what"
}
# What the edge answers for HOST over plain HTTP on port 80.
answer() { curl -s --max-time 5 -H "Host: $1" "http://127.0.0.1/${2:-}"; }
app() { # app NAME TEXT: a tiny web app on the studioapps network
  docker rm -f "$1" >/dev/null 2>&1 || true
  docker run -d --name "$1" --network studioapps --network-alias "$1" "$IMAGE" \
    caddy respond --listen :8080 "$2" >/dev/null
}
site() { # site NAME HOST UPSTREAM: write a site file and print its path
  local file="$WORK/$1.caddy"
  printf 'http://%s {\n\timport studio %s\n\treverse_proxy %s\n}\n' "$2" "$1" "$3" >"$file"
  echo "$file"
}

cleanup
mkdir -p "$WORK"

echo "edge ensure"
expect_fail "a network on an overlapping subnet stops it" "overlaps 172.31.250.0/24" \
  bash -c "docker network create --subnet 172.31.250.128/25 t-clash >/dev/null && '$EDGE' edge ensure"
docker network rm t-clash >/dev/null
docker run -d --name t-squatter -p 80:80 --label com.docker.compose.project=mailstudio "$IMAGE" \
  caddy respond --listen :80 squatter >/dev/null
expect_fail "an old-style Studio app's Caddy on port 80 stops it" "mailstudio's own Caddy" "$EDGE" edge ensure
docker rm -f t-squatter >/dev/null
docker run -d --name t-squatter -p 80:80 "$IMAGE" caddy respond --listen :80 squatter >/dev/null
expect_fail "anything else on port 80 stops it" "The container t-squatter is using ports 80 and 443" "$EDGE" edge ensure
docker rm -f t-squatter >/dev/null
[ ! -e "$STUDIOAPPS_EDGE_DIR/compose.yml" ] || bad "nothing should have been written yet"
ok "nothing is written when it stops"

"$EDGE" edge ensure --email ops@example.com >/dev/null
[ "$(docker inspect -f '{{(index .NetworkSettings.Networks "studioapps").IPAddress}}' studioapps-edge)" = 172.31.250.2 ] ||
  bad "the edge should be at 172.31.250.2"
grep -q "email ops@example.com" "$STUDIOAPPS_EDGE_DIR/Caddyfile" || bad "the ACME email should be set"
[ "$(stat -c %a "$STUDIOAPPS_EDGE_DIR/data")" = 700 ] || bad "data/ should be 0700"
ok "a clean server: the edge starts at 172.31.250.2 with the email set"
first="$(docker inspect -f '{{.Id}}' studioapps-edge)"
"$EDGE" edge ensure >/dev/null
[ "$(docker inspect -f '{{.Id}}' studioapps-edge)" = "$first" ] || bad "a second run shouldn't recreate the edge"
grep -q "email ops@example.com" "$STUDIOAPPS_EDGE_DIR/Caddyfile" || bad "the email should be kept"
ok "running it again changes nothing and keeps the email"
expect_fail "a bad email is refused" "isn't an email address" "$EDGE" edge ensure --email nope

echo "site add"
app t-app-one "one"
app t-app-two "two"
"$EDGE" site add one --file "$(site one one.test t-app-one:8080)" >/dev/null
[ "$(answer one.test)" = one ] || bad "one.test should reach app one"
ok "a good site file goes live"
"$EDGE" site add two --file "$(site two two.test t-app-two:8080)" >/dev/null
[ "$(answer two.test)" = two ] && [ "$(answer one.test)" = one ] || bad "both sites should answer"
ok "a second app's site doesn't disturb the first"
printf 'http://two.test {\n\treverse_proxy t-app-two:8080\n\tthis_is_not_caddy\n}\n' >"$WORK/broken.caddy"
expect_fail "a broken file is refused" "Caddy refused two's site file" "$EDGE" site add two --file "$WORK/broken.caddy"
grep -q "import studio two" "$STUDIOAPPS_EDGE_DIR/sites/two.caddy" || bad "two's old file should be back"
[ "$(answer two.test)" = two ] && [ "$(answer one.test)" = one ] || bad "both sites should still answer"
ok "after a refused file, the old one is back and every site still answers"
expect_fail "a new broken site is removed again" "Caddy refused three's site file" "$EDGE" site add three --file "$WORK/broken.caddy"
[ ! -e "$STUDIOAPPS_EDGE_DIR/sites/three.caddy" ] || bad "three.caddy shouldn't be left behind"
ok "a refused new site leaves nothing behind"
expect_fail "two sites can't claim one address" "Caddy refused copy's site file" \
  "$EDGE" site add copy --file "$(site copy one.test t-app-two:8080)"
"$EDGE" site add two --file "$(site two two.example t-app-two:8080)" >/dev/null
[ "$(answer two.example)" = two ] && [ -z "$(answer two.test)" ] || bad "two should have moved to two.example"
ok "replacing a site file moves the site"
expect_fail "site names are checked" "isn't a site name" "$EDGE" site add "../evil" --file "$WORK/one.caddy"
[ -f "$STUDIOAPPS_EDGE_DIR/data/logs/one.log" ] || bad "one's access log should exist"
ok "each site gets its own access log"

echo "sites, reload, backup"
listing="$("$EDGE" sites)"
grep -E -q '^one +http://one.test +t-app-one:8080 +200' <<<"$listing" || bad "sites should list one as answering: $listing"
ok "sites lists each site, where it passes to, and that it answers"
"$EDGE" edge reload >/dev/null
ok "edge reload"
"$EDGE" edge backup --to "$WORK/backups" >/dev/null
tar -tzf "$WORK"/backups/edge-*.tar.gz | grep -q 'sites/one.caddy' || bad "the backup should hold the site files"
ok "edge backup keeps the site files and certificates"

echo "site remove"
"$EDGE" site remove two >/dev/null
[ -z "$(answer two.example)" ] && [ "$(answer one.test)" = one ] || bad "two should be gone, one still there"
ok "removing one site leaves the others"
"$EDGE" site remove one >/dev/null
[ -z "$(ls "$STUDIOAPPS_EDGE_DIR"/sites/*.caddy 2>/dev/null)" ] || bad "no sites should be left"
"$EDGE" edge reload >/dev/null
ok "with the last site removed, the edge still runs and reloads"
"$EDGE" site remove one | grep -q "no site called one" || bad "removing a missing site should just say so"
ok "removing a site that isn't there is harmless"

echo "edge ensure, after a restart"
cleanup_quiet
"$EDGE" edge ensure >/dev/null
edge_ip="$(docker inspect -f '{{(index .NetworkSettings.Networks "studioapps").IPAddress}}' studioapps-edge)"
[ "$edge_ip" = 172.31.250.2 ] || bad "the edge should be back at 172.31.250.2"
ok "a removed edge container comes back with ensure"

echo
echo "All $PASSED edge checks passed."
