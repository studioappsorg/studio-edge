# Changelog

## 0.2.1 — 18 December 2026

- `encrypt setup` without `--size` makes the volume three-quarters of the disk's free space, so
  mail and files have room to grow (it was twice what's there now, which fills up on a new server).

## 0.2.0 — 18 December 2026

- **Encrypted data**: `studioapps encrypt setup` moves every app's data (`/opt/studioapps`) onto an
  encrypted volume (LUKS2, AES-256), opened at boot before Docker, which waits for it. The copy is
  checked file by file; the old copy is kept until `encrypt finish`, and `encrypt undo` puts it
  back. Also `encrypt status` and `encrypt grow`.
- `tests/encrypt-test.sh`: 12 checks, with real LUKS2 in CI.

## 0.1.0 — 25 November 2026

The first release: one Caddy for every Studio app on a server.

- `studioapps edge ensure`: sets up `/opt/studioapps/edge`, the `studioapps` network
  (`172.31.250.0/24`) and Caddy 2.10 at `172.31.250.2` on ports 80 and 443. Stops, and says why,
  if the subnet clashes or something else holds the ports.
- `studioapps site add | remove`: each app's own site file, checked with `caddy validate` before
  Caddy reloads; a refused file is put back.
- `studioapps sites`, `edge status`, `edge reload`, `edge logs`, `edge backup`.
- `tests/edge-test.sh`: 24 checks against real Docker and Caddy.

Not yet: `studioapps edge migrate`, for moving an old-style install with its own Caddy.
