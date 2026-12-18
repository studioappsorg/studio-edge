# studio-edge

One Caddy for every Studio app on a server. It holds ports 80 and 443, gets every app's
certificates, and lets MailStudio, LedgerStudio, AstrologyStudio, FormStudio, BookingStudio and
StudioHub run side by side, each at its own address. The order apps are installed in doesn't
matter, and one app's bad site file can never take the others down.

`edge.sh` is installed on a server as `/usr/local/bin/studioapps`. It's both what every app
installer calls and the owner's command.

## Commands

| Command | Does |
|---|---|
| `studioapps edge ensure [--email you@x]` | Sets up the shared Caddy, or updates its files. Creates the network, starts Caddy and opens 80/443 in ufw. Safe to run again. |
| `studioapps site add NAME --file PATH` | Adds or replaces an app's site file, checks Caddy's whole configuration, then reloads. A refused file is put back. |
| `studioapps site remove NAME` | Removes it, then reloads |
| `studioapps sites` | Each site's address, where it passes requests to, and whether it answers |
| `studioapps edge status` | Whether Caddy is running, and the sites |
| `studioapps edge logs [NAME]` | Caddy's log, or one app's access log |
| `studioapps edge reload` | Checks the configuration and reloads it |
| `studioapps edge backup [--to DIR]` | Backs up the certificates and site files (default `/opt/studioapps/backups`) |
| `studioapps encrypt status` | Whether every app's data (`/opt/studioapps`) is on the encrypted volume |
| `studioapps encrypt setup [--size 40G] [--yes]` | Moves it onto an encrypted volume: stops the apps for a few minutes, copies, checks every file, swaps it in, and has it open at boot before Docker. The old copy is kept. |
| `studioapps encrypt finish` | Deletes the old, unencrypted copy, once everything works |
| `studioapps encrypt undo` | Puts the old copy back instead (before `finish`) |
| `studioapps encrypt grow --size 80G` | Makes the volume bigger, with the apps running |
| `studioapps version` | The script's version |

## Encrypted data

`studioapps encrypt setup` puts everything under `/opt/studioapps` (every app's data, its backups,
the edge's certificates) on an encrypted volume: LUKS2 with AES-256 (XTS), in one file,
`/var/lib/studioapps/data.luks`. Its key is `/etc/studioapps/data.key` (root's alone, 64 random
bytes), outside the data and outside every backup. `studioapps-data.service` opens it at boot, and
Docker waits for it (`docker.service.d/studioapps-data.conf`), so no app ever starts on the empty
folder underneath, which is also made read-only.

It protects a disk, a snapshot or a copied folder that leaves the server. It doesn't protect a
running server someone has got into: a server that restarts by itself has to be able to unlock its
own data. Backups copied off the server are encrypted separately, with a recovery key the owner
keeps (StudioHub 0.22, Inbox 0.12).

`tests/encrypt-test.sh` checks it all in a folder of its own, with real LUKS where the kernel has
device-mapper (CI does), never touching the server's own data.

## On the server

```
/opt/studioapps/edge/
  compose.yml      the Caddy container (studioapps-edge); rewritten by edge ensure
  .env             ACME_EMAIL, EDGE_VERSION
  Caddyfile        imports snippets/*.caddy and sites/*.caddy, nothing else
  snippets/
    studio.caddy   settings every app shares: compression, security headers, one log per app
  sites/
    <app>.caddy    one file per app, written by that app's installer (or by StudioHub)
    .lock          taken for every change, by studioapps and by StudioHub
  data/            certificates and Caddy's state (0700); data/logs/<app>.log
  config/
```

- **Network:** `studioapps`, `172.31.250.0/24`, created by the edge. Caddy is always at
  **`172.31.250.2`**. Both are fixed, because every app trusts forwarded addresses from that one
  address. `edge ensure` stops if another Docker network or a route on the server overlaps.
- **Image:** `caddy:2.10` (StudioHub's gateway needs 2.10 or later). `STUDIOAPPS_EDGE_IMAGE`
  overrides it, for example with a Caddy built with a DNS provider's module for wildcard
  certificates.
- **Admin API:** Caddy's default, `localhost:2019` inside its container. Nothing outside the
  container can reach it. Changes go through `caddy validate` and `caddy reload` run inside it.
- **Ports 80 and 443:** if something else holds them, `edge ensure` stops and says what. An
  old-style Studio app's own Caddy is named (by its compose project), with the advice to update
  that app. It never takes the ports over.

## For an app's installer

1. Pin the edge version you tested with, download it, check its SHA-256, and install it as
   `/usr/local/bin/studioapps` **unless** `studioapps version` is already that version or newer:

   ```sh
   EDGE_VERSION=0.1.0
   EDGE_SHA256=e52391e30d05f40ff1c0c42074e36c4658f9892d0be76277d058d7a6cb066bef
   curl -fsSL "https://getstudioapps.com/edge/edge-$EDGE_VERSION.sh" -o /tmp/edge.sh
   echo "$EDGE_SHA256  /tmp/edge.sh" | sha256sum -c --quiet - && install -m 0755 /tmp/edge.sh /usr/local/bin/studioapps
   ```

   StudioHub's `install/bootstrap.sh` does exactly this; copy it.
2. `studioapps edge ensure --email …`, instead of the app's own Caddy and its own port checks.
3. In the app's `compose.yml`: no `caddy` service. Only the service that serves web pages joins
   `studioapps`, under a unique alias, `<app>-app`; workers and databases stay on the app's own
   network. The app trusts forwarded addresses from `172.31.250.2` only, never `*`.

   ```yaml
   services:
     app:
       environment:
         ASTROLOGYSTUDIO_TRUSTED_PROXIES: "172.31.250.2"
       networks:
         default: {}
         studioapps:
           aliases: [astrologystudio-app]
   networks:
     studioapps:
       external: true
   ```

4. Write the site file and add it:

   ```caddy
   # Written by the AstrologyStudio installer (/opt/studioapps/astrologystudio).
   astro.example.com {
   	import studio astrologystudio
   	request_body {
   		max_size 5MB
   	}
   	reverse_proxy astrologystudio-app:8080
   }
   ```

   `studioapps site add astrologystudio --file /tmp/astrologystudio.caddy`. If it fails, show
   Caddy's message and stop; nothing has changed.
5. On uninstall: `studioapps site remove astrologystudio`.

## Releasing

1. Change `EDGE_VERSION` in `edge.sh`, add the release to `CHANGELOG.md`, and push a matching tag:
   `git tag -a v0.2.0 -m "studio-edge 0.2.0" && git push origin v0.2.0`.
2. The release workflow runs the checks, makes sure the tag matches `EDGE_VERSION`, and attaches
   `edge-<version>.sh` and its `.sha256` to a GitHub release. The run's summary shows the lines to
   pin in an installer.
3. Upload `edge-<version>.sh` **byte for byte** as `https://getstudioapps.com/edge/edge-<version>.sh`.
   Never replace a published version.
4. Update the pinned version and SHA-256 in each app's installer when that app has been tested
   with it.

## Tests

```sh
shellcheck edge.sh tests/edge-test.sh
sudo tests/edge-test.sh
```

The tests take over ports 80 and 443 and the `studioapps` network, so run them on a throwaway
VM or a CI runner. They need Docker with compose, curl, and the `caddy:2.10` image. There are 24
checks:
- `edge ensure` on a clean server and run twice; a subnet clash; ports held by an old-style
  Studio Caddy or by anything else.
- `site add` with good, broken, replacement and duplicate-address files; the other sites keep
  answering throughout.
- `site remove`, including the last site; `sites`, `reload` and `backup`; and coming back after the
  container is removed.

## Decisions (shared-caddy-plan.md)

- **Subnet:** fixed at `172.31.250.0/24`, so every app can trust `172.31.250.2` without asking.
  If it clashes, `edge ensure` stops and explains rather than choosing another.
- **The `studioapps` command** sits alongside each app's own command (`astrologystudio update`
  and so on). It manages only the shared Caddy.
- **Where things live:** one tree, `/opt/studioapps/<app>`, with the edge in
  `/opt/studioapps/edge`. StudioHub is the first app there.

## Not yet

- **`studioapps edge migrate`:** moving an old-style install (an app with its own Caddy) across,
  carrying its certificates over. It needs to rewrite the app's own compose file, so it comes with
  each app's new installer, starting with AstrologyStudio's. Until then, `edge ensure` stops and
  says which app's Caddy holds the ports.

MIT licence: see [LICENSE](LICENSE).
