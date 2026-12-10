# AGENTS.md

This file is for agents working on the source. The README is the short, human-facing
intro; everything detailed about how the environment behaves is in [Reference](#reference) below.

## What this repo is

A Docker image that turns an agent workstation into a hosted,
sign-in-protected service, with OpenCode v2 as one component among others. The
moving parts:

- `Dockerfile` — the image. Debian trixie, XFCE + noVNC, Chromium, mise, and
  four fetched static binaries (pitchfork, ttyd, oauth2-proxy, caddy).
- `rootfs/opt/clankerpod/components/` — the built-in components: what the
  environment runs. Each is a directory with an `clankerpod-component.toml` and a
  `pitchfork.toml`, and optionally `mise.toml`, `env.sh` and `run`;
  `CLANKERPOD_COMPONENTS` picks which are on. The entrypoint knows nothing about
  any one of them (OpenCode included): `rootfs/opt/clankerpod/bin/clankerpod-components`
  turns the enabled set into routes, the index, environment and mise links.
  Tools every environment gets would go in `rootfs/opt/clankerpod/mise.d/`,
  separate from any component; none ship there by default.
  [`docs/components.md`](docs/components.md) is the user-facing guide, including
  writing your own.
- `rootfs/` — everything baked into the image's filesystem. The entrypoint is
  `rootfs/usr/local/bin/entrypoint.sh`; it validates configuration, renders the
  Caddyfile and the pitchfork daemon definitions, then execs pitchfork as PID 1.
- `scripts/smoke-test.sh` — end-to-end check against a *running* container.
- `setup.ts` — the deployment wizard: prompts, files, exit codes. Runs on plain
  Node ≥ 22.18 (`node setup.ts`) with nothing installed, through Node's built-in
  type stripping — so it may import only `node:` builtins and `generate.ts`, and
  only erasable TypeScript (no enums, namespaces or parameter properties).
- `generate.ts` — the pure module both front ends call: answers in,
  `compose.yaml` + `.env` out, no runtime APIs.
- `web/` — the browser configurator, a Preact stepper over `generate.ts`
  styled with the dt.in.th tokens claw uses (dark only), built with Vite+
  (`vite.config.ts`) and published to GitHub Pages by
  `.github/workflows/pages.yml`. `?demo` and `?demo=ready` start it from a
  half-filled and a complete deployment, for screenshots.
- `vp check` (format, lint, typecheck) and `vp test` (`*.test.ts`, Vitest) cover
  all of the above; `vp build` builds the page to `dist/`, `vp dev` serves it.
  None of them need a container. Run `vp install` first.
- `.github/workflows/docker.yml` — builds per-arch, smoke-tests each, then
  publishes.

## Running the smoke test

It tests a live container, so it needs the image built and running first. CI
runs it three times, and all are worth reproducing — each covers a
configuration the others cannot reach:

```bash
docker build -t clankerpod:smoke .

password="ci-$(openssl rand -hex 12)"
docker run -d --name clankerpod --shm-size=2g \
  -p 8080:8080 -p 2222:22 \
  -e AUTH_MODE=basic -e "GATEWAY_PASSWORD=${password}" \
  -e PUBLIC_URL=http://localhost:8080 \
  -e CLANKERPOD_COMPONENTS=opencode,desktop,terminal,files \
  clankerpod:smoke

# Wait for the image's own HEALTHCHECK before testing anything. Give up on
# unhealthy or exited rather than spinning — that is how a bad run presents,
# and the logs are the whole diagnosis.
for _ in $(seq 1 60); do
  state=$(docker inspect -f '{{.State.Health.Status}}/{{.State.Status}}' clankerpod)
  case "${state}" in
    healthy/*) break ;;
    unhealthy/*|*/exited|*/dead)
      docker logs clankerpod 2>&1 | tail -60; exit 1 ;;
  esac
  sleep 5
done
[ "$(docker inspect -f '{{.State.Health.Status}}' clankerpod)" = healthy ] || {
  echo "timed out waiting for healthy"; docker logs clankerpod 2>&1 | tail -60; exit 1; }

CONTAINER=clankerpod ./scripts/smoke-test.sh http://localhost:8080 "dev:${password}"
```

The second run leaves `CLANKERPOD_COMPONENTS` unset (the default
`desktop,terminal,files`) on a different port and container name, and gives it a
startup script and an oversized `*_FILE`:
`-v "$PWD/scripts/smoke-provision.sh:/etc/clankerpod/provision.d/10-smoke:ro"
-e SMOKE_OVERSIZE_FILE=/etc/ssl/certs/ca-certificates.crt`. The third is the
defaults plus a supplied command (`-e 'PRIMARY_COMMAND=python3 -m http.server
"$PORT" --bind 127.0.0.1' -e 'SMOKE_PRIMARY_EXPECT=Directory listing'`). See the
`Smoke test, opencode component` and `Smoke test, default components` steps in
`.github/workflows/docker.yml`. The suite reads the desktop backend from the
enabled components; `SMOKE_DESKTOP_BACKEND` still overrides it.

A clean opencode run reports 102 passed, 0 failed, 2 skipped — the oversized
`*_FILE` guard and the startup-script checks, since it is given neither. The
default-components run reports 103 passed, 0 failed, 2 skipped — the
credential-isolation check, since nothing is supervised at `/` to inspect, and
where a component's `[env]` goes, which needs `opencode`.
Skips are counted and printed rather than dropped, so a total that moves means a
check appeared or vanished; `passed + skipped` is what stays constant across
auth modes. A full build from cold cache takes ~10 minutes; the
container reaches healthy in well under a minute.

---

## Claude Code on the web / cloud remote sessions

These sessions run in an ephemeral Firecracker VM behind an HTTPS-intercepting
egress proxy. Three things bite in that environment, all of them environmental
rather than repo bugs. None of the workarounds below should be committed.

### 1. The Docker daemon is not running

The `docker` CLI is installed but nothing started `dockerd`. Start it before
anything else:

```bash
nohup dockerd > /tmp/dockerd.log 2>&1 &
until docker info >/dev/null 2>&1; do sleep 1; done
```

### 2. The build fails on TLS: "self-signed certificate in certificate chain"

Outbound HTTPS is transparently re-terminated by the agent proxy, so build
containers see a certificate they do not trust. The first `curl` in the
Dockerfile — the pitchfork/ttyd/oauth2-proxy/caddy layer — fails with
`curl: (60)`. The apt layer *succeeds*, because Debian's repositories are
plain HTTP, which makes the failure look arch- or release-specific when it is
not.

The fix (documented in `/root/.ccr/README.md`) is to trust the proxy CA in the
build, without editing the repo's Dockerfile. Build from a generated copy:

```bash
cp /root/.ccr/ca-bundle.crt ./ccr-ca-bundle.crt   # must be inside the build context

sed '\#rm -rf /var/lib/apt/lists/\*#a\
\
COPY ccr-ca-bundle.crt /usr/local/share/ca-certificates/ccr-agent-proxy.crt\
RUN update-ca-certificates\
ARG SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt\
ARG NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt\
ARG DENO_CERT=/etc/ssl/certs/ca-certificates.crt' Dockerfile > /tmp/Dockerfile.ccr

docker build -f /tmp/Dockerfile.ccr -t clankerpod:smoke .

rm -f ccr-ca-bundle.crt   # afterwards — never commit it
```

Placing it directly after the apt layer keeps that layer's cache and gets the
CA in before the first HTTPS fetch. `ca-certificates` is installed by the apt
layer, so `update-ca-certificates` cannot run any earlier.

Never disable TLS verification and never unset `HTTPS_PROXY` to get around
this. A 403/407 from the proxy is an egress-policy denial, not a certificate
problem — report the blocked host instead of retrying.

### 3. Use `ARG`, not `ENV`, for those CA variables

`ENV SSL_CERT_FILE=...` persists into the final image, where the entrypoint's
`expand_file_secrets` (`rootfs/usr/local/bin/entrypoint.sh`) reads *any*
`*_FILE` variable and re-exports its file's contents as the name minus the
suffix — so `SSL_CERT_FILE` turns into a ~228KB `SSL_CERT`.

`ARG` avoids it: BuildKit exposes `ARG`s to `RUN` instructions but does not
persist them into the image, which is exactly the scope wanted here. The CA is
only needed while fetching things at build time.

Since it is now bounded (see below) an oversized value is skipped with a
warning rather than breaking the container, so this is no longer fatal — but
`ARG` is still right, because `SSL_CERT` was never a variable anyone wanted.

#### If you see `Argument list too long`

Before the size guard landed, an oversized `*_FILE` bricked startup, and the
only clue was:

```
/usr/local/bin/entrypoint.sh: line 61: /usr/bin/ln: Argument list too long
```

That line is the `ln -snf` for `/etc/localtime`. It has nothing to do with
timezones — it is simply the first `exec` after the environment grew past
`MAX_ARG_STRLEN`, so chasing it is a dead end. `expand_file_secrets` now
measures the file first and skips anything over 64KiB with a warning naming
the variable:

```
[clankerpod] WARN SSL_CERT_FILE=... is 456896 bytes, over the 65536-byte limit
for a file secret; not exporting SSL_CERT
```

If you meet the old error on an older image, that is the cause. The bound is
`FILE_SECRET_MAX_BYTES`, and the OpenCode-off CI run passes an oversized
`*_FILE` so the regression cannot come back quietly.

### 4. The container needs the CA too

OpenCode is not baked into the image: the entrypoint installs it with mise at
first start. In the cloud sandbox that fetch goes
through the same intercepting proxy, so run the smoke containers with the CA
mounted and the two variables set, or the install fails and OpenCode never
starts:

```bash
docker run -d ... \
  -v /root/.ccr/ca-bundle.crt:/tmp/ca.crt:ro \
  -e NODE_EXTRA_CA_CERTS=/tmp/ca.crt -e SSL_CERT_FILE=/tmp/ca.crt \
  clankerpod:smoke
```

`SSL_CERT_FILE` is a `*_FILE` variable and the file is over the size limit, so
the entrypoint logs the usual "not exporting SSL_CERT" warning; that is expected.

### Housekeeping

- Writable disk is a fixed per-session allowance, and the built image is ~3.9GB.
  `docker system prune` and removing stale images frees it if writes start
  failing with "no space left on device" while `df` still shows low usage.
- The container, the image and the daemon do not survive the session. Anything
  worth keeping must be committed and pushed.
- `vp` is not preinstalled. `npm i -g vite-plus` from outside the repo (inside
  it, `npx` trips over the `devEngines` pin), then `vp install`.

---

# Reference

What the environment does and why, section by section. Keep it in step with the
code: if you change behaviour described here, change it here too.

## The configurator

The browser form and `node setup.ts` ask about a dozen things and produce `compose.yaml` and `.env`, using the
same code, so they agree. How the environment is reached is **three orthogonal
axes** — a boundary, a web ingress, and SSH — carried on the answers as
`boundary`, `tls`/`publish` and `ssh`. The forms ask them one at a time and only
offer the combinations that make sense; a flat `mode` enum (versions ≤ 2) is
read back and migrated to these by `migrateAnswers`.

**Boundary** — who owns the network namespace:

| Boundary | What you get |
|---|---|
| **This machine** (`host`) | The clankerpod container owns the network; its web ingress and SSH are the two choices below. |
| **A tailnet** (`tailscale`) | A Tailscale sidecar. The tailnet is the boundary; `tailscale serve` terminates TLS, and SSH and mosh work with nothing published. |
| **A WireGuard tunnel** (`wireguard`) | A WireGuard sidecar, for a public-IP host that is not on a tailnet. clankerpod shares the sidecar's namespace, so a peer reaches the gateway on the server's tunnel address (plain HTTP — the tunnel carries the encryption); only the sidecar's UDP `ListenPort` is published. The server's private key is the one secret (`.env`, `WG_PRIVATE_KEY`, interpolated into the inlined `wg0.conf`); the configurator generates every key and writes a `wireguard/<peer>.conf` for each peer. |

**Web ingress** (the host boundary; a shared namespace owns its own) — who
terminates TLS (`tls`), and how the gateway's port is bound (`publish`):

| Web ingress | What you get |
|---|---|
| **Loopback** (`tls: upstream`, `publish: loopback`) | Bound to `127.0.0.1:8080`. Reach it locally, or put your own TLS proxy in front and give its URL. |
| **Public domain** (`tls: gateway`, `publish: public`) | The gateway Caddy terminates TLS itself and gets a Let's Encrypt certificate, on 443 unless you pick another port — no separate proxy, and 80 is published for ACME. The certificate lives on the state volume (`/var/lib/clankerpod`), so it survives a recreate. That directory is `0700 root`, for the SSH host keys, so the entrypoint adds search permission (`o+x`) to it at every start: Caddy runs as `gateway` and has to pass through to reach `caddy/`, and a volume seeded by an earlier image keeps the old mode. The "domain" can be the host's IPv4 address, certified on Let's Encrypt's six-day `shortlived` profile; Google sign-in refuses an IP in its redirect URI, so a name like `203-0-113-7.sslip.io` is the way round that. |
| **Behind a platform** (`tls: upstream`, `publish: expose`) | For Dokploy, Coolify and the like. No ports are published; `expose:` lists 8080 for the platform's proxy, and you give the URL it serves. |

A **WireGuard** boundary optionally takes a public domain too (`tls` becomes
`gateway`): the in-container gateway then terminates TLS on a public 443 —
`PUBLIC_URL` becomes `https://<domain>`, `GATEWAY_TLS_DOMAIN`/`ACME_EMAIL` are
set, and the *sidecar* publishes 80 and 443 beside its UDP port — so `https://`
works with a real certificate while SSH and mosh stay on the tunnel.

**SSH** — independent of the web, and mosh follows it:

| SSH | What you get |
|---|---|
| **Host port** (`host-port`) | SSH (and the mosh UDP range) are published on a host port. Under a tunnel boundary that port rides the *sidecar*, beside the tunnel, so SSH can be forwarded alongside it; on the host it is public, or loopback when the web is. |
| **Over the boundary** (`tunnel`) | Reached only over the boundary — a tailnet, a WireGuard tunnel, or a platform's own routing (`expose: 22`); nothing published on the host. |
| **Off** (`off`) | No SSH, and no mosh. |

Those choices set `PUBLIC_URL`, the port layout, which sidecars exist, and the
sensible default for authentication — which is most of what there is to get
wrong. It also does the things that are tedious by hand and easy to forget:

- Generates and **persists** `OAUTH2_PROXY_COOKIE_SECRET`, so sessions survive a
  restart instead of silently rotating.
- Walks through Google's console in its own order: a link to
  [create the client](https://console.cloud.google.com/auth/clients/create),
  "Web application" and the redirect URI to copy, then the client ID and secret
  to paste. The secret goes to `.env` only (`generate`'s `clientSecret` option),
  never into the answers `compose.yaml` carries; the wizard asks for it only at
  a terminal, and blank keeps the one `.env` has.
- **Strongly discourages** a world-reachable endpoint with `AUTH_MODE=none` — a
  public host ingress, or a WireGuard public domain — since everything in this
  container is root-capable. It is a prominent warning rather than a refusal
  (`Problem` carries a `severity`), so a deliberate choice (your own edge auth,
  a throwaway box) still generates; `validate` reports it and `generate` writes
  past it. An OAuth deployment with no allow list is still a hard **refusal**:
  the image refuses to start without one, so there is nothing to generate.
- Defaults authentication to Google sign-in for a world-reachable endpoint and
  to basic auth otherwise.
- Writes `CLANKERPOD_COMPONENTS` every time, even when it is the default, so a
  later image's default never changes what a deployment runs. It refuses
  `desktop` with `desktop-selkies`, and `desktop-selkies` on plain HTTP to
  anything but localhost. It never publishes `smb`'s port 445 (a file share
  cannot sit behind the gateway's sign-in); on a host boundary the next
  steps say to forward it yourself.
- Emits all five host flags the `docker` component needs together, or none —
  four out of five leaves the daemon down.
- Reads `PUID`/`PGID` off a host directory you mount, so files stay yours.
- Publishes `:80` alongside the HTTPS port whenever the gateway owns TLS
  (`tls: gateway`), because ACME only ever validates on 80 or 443, and the
  HTTPS port may be neither.
- Names the deployment (`clankerpod` unless you say otherwise). The name is the
  Compose project, so two deployments on one host need different names, or the
  second takes over the first's containers and volumes. It is also the
  container's hostname, and so the shell prompt's, except under Tailscale, where
  the sidecar's hostname applies. The host ports must differ too.
- Optionally limits memory, swap and CPU (`mem_limit`, `memswap_limit`,
  `cpus` on the clankerpod service), for a shared host. They cover everything
  in the container, rootless Docker's containers included; past the memory the
  kernel kills the largest process and its supervisor restarts it. Swap is asked
  as an amount *on top of* the memory, since Docker counts `memswap_limit` as the
  two together: blank leaves Docker's default (as much again as the memory, if
  the host has swap), and 0 means none. A host whose Docker cannot apply limits
  (no cgroup controllers delegated, as under some rootless setups) ignores them
  with a warning. Disk is not limited: Compose has no way to cap a volume, so
  that has to come from the filesystem the volumes or host directories live on.
- Takes a startup script, which it mounts at
  `/etc/clankerpod/provision.d/10-startup` (see [Components](docs/components.md)).
  It is how components of your own get installed: a clone and an
  `clankerpod component install`. The browser has a box for it; `setup.ts` keeps
  the one from last time, or takes `startupScript` from an `--answers` file,
  since a prompt is no place to type a script.

The output is those two files — the Tailscale or WireGuard sidecar config and the
startup script are inlined in `compose.yaml` as `configs:` content (Docker Compose 2.23.1 or newer) —
plus, in WireGuard mode, a `wireguard/<peer>.conf` for each peer to install on a
device (an output to hand out, not part of the stack).
So the pair can be pasted into Dockge, Dokploy, or anything else that takes a
compose stack and an env file. The generation logic is `generate.ts`, a pure,
dependency-free module (`generate(answers, { existingEnv })` returns the files)
that both the wizard and the configurator call.

**Re-running it is the point.** It reads back what it wrote, offers those as the
defaults, and keeps the secrets already in `.env` — so it upgrades a deployment
as well as creating one. The answers ride in `compose.yaml` itself, on one
`x-clankerpod:` line at the end: Compose ignores `x-` keys, and the value is JSON,
which YAML reads as-is, so reading it back needs no YAML parser. Keep it on one
line if you edit the file. A deployment from before this has its answers in
`clankerpod.setup.json` instead; that is still read, and the wizard then says the
file can go.

In the browser, **Import existing…** in the header does the same: give it your
`compose.yaml` (or an old `clankerpod.setup.json`) and `.env`.

```bash
node setup.ts --out ~/clankerpod-deploy   # again, later: answers pre-filled, secrets kept
```

`.env.example` stays the reference for the fifty-odd keys it does not ask about;
a test asserts the wizard never emits one that is missing from it.

## Authentication

`AUTH_MODE` picks the gate on the way in:

- **`google`** (default) — oauth2-proxy handles the sign-in; Caddy checks every
  request against it with `forward_auth`. Requires `GOOGLE_CLIENT_ID`,
  `GOOGLE_CLIENT_SECRET`, and at least one of `ALLOWED_EMAILS` /
  `ALLOWED_EMAIL_DOMAINS`. The container **refuses to start** without an allow
  list, because otherwise any Google account on the internet could sign in.
- **`github`** — the same gate with GitHub as the provider. Requires
  `GITHUB_CLIENT_ID`, `GITHUB_CLIENT_SECRET`, and an allow list — see below.
- **`basic`** — HTTP basic auth (`GATEWAY_USER` / `GATEWAY_PASSWORD`). Good for
  local runs. A password is generated and printed to the log if you omit it.
  The username defaults to `dev`.
- **`none`** — no gate at all. Only sane behind your own authenticating proxy.

Optionally restrict `google` further by Google Workspace group with
`GOOGLE_GROUPS` (needs `GOOGLE_ADMIN_EMAIL` and a delegated service-account key).

`ALLOWED_EMAIL_DOMAINS=*` is accepted and means what it says: anyone with a
Google account. It is deliberately allowed rather than blocked — the check
exists to stop you *forgetting* an allow list, not to overrule one you wrote on
purpose.

### GitHub sign-in

Register an OAuth app at
[github.com/settings/developers](https://github.com/settings/developers) with
the **Authorization callback URL** set to exactly `<PUBLIC_URL>/oauth2/callback`,
then:

```bash
AUTH_MODE=github
GITHUB_CLIENT_ID=Iv1.....
GITHUB_CLIENT_SECRET=...        # or GITHUB_CLIENT_SECRET_FILE=/run/secrets/...
GITHUB_USERS=octocat,hubot      # and/or GITHUB_ORG / GITHUB_TEAM
```

The allow list is whichever of these you set, and at least one is **required**:

| Variable | Means |
|---|---|
| `GITHUB_USERS` | these logins, comma-separated, regardless of org or team |
| `GITHUB_ORG` | members of this organisation |
| `GITHUB_TEAM` | these team slugs within `GITHUB_ORG`; without it, spell each one `org:team` — an unqualified name there is refused at startup, because oauth2-proxy would reject every login instead |
| `ALLOWED_EMAILS` / `ALLOWED_EMAIL_DOMAINS` | the account's primary verified address |

The consent screen asks for `user:email read:org` whatever the allow list says.
That is not over-asking: oauth2-proxy reads `/user/orgs` and `/user/teams` on
every sign-in, before it looks at any restriction and whether or not an org is
configured, and both need `read:org`. Narrowing the scope breaks the callback
even for a deployment restricted only by username.

Whichever check lets someone in, oauth2-proxy still validates their email — so
when the allow list is written against accounts rather than addresses the
gateway passes `--email-domain=*`, and the account restrictions are the whole
boundary. Set `ALLOWED_EMAILS` or `ALLOWED_EMAIL_DOMAINS` as well to narrow it
on both axes.

An allow list is counted after the separators and whitespace come out of it, so
`GITHUB_USERS=,` is refused rather than treated as a restriction that happens to
match nobody.

A GitHub OAuth app belongs to one account or organisation, and organisations can
require approval before it may read their membership — so if sign-in works but
everyone is rejected, check the app is approved in the org's *Third-party access*
settings.

`/~env/healthz` is always reachable without auth, so load balancers can probe it.

### The reserved `/~env/` prefix

Everything this image serves for *itself* lives under `/~env/`. Nothing else
does, so whatever answers at `/` owns its entire path space:

| Path | What |
|---|---|
| `/~env/` | index of what this environment is running |
| `/~env/healthz` | health probe, never behind auth |
| `/~env/terminal` | a login shell, over ttyd (the `terminal` component) |
| `/~env/desktop` | XFCE over noVNC (`desktop`), or over Selkies (`desktop-selkies`) |
| `/~env/files` | the workspace file manager (`files`) |
| `/~env/<name>` | a component of your own, by default |
| `/~env/daemons` | redirects to `/pitchfork` (see below) |

A component's path exists only while that component is on; with it off, the
path is one of the unknown ones below.

An unknown path under the prefix is answered with a 404 by the gateway rather
than being passed through, so a request addressed to the environment never
reaches your application by accident.

Two things sit outside the prefix on purpose:

- **`/oauth2/*`** — oauth2-proxy's own endpoints. This is where the redirect URI
  you registered with the provider already points, and moving it would
  invalidate every existing OAuth client for no gain.
- **`/pitchfork`** — pitchfork validates `PITCHFORK_WEB_PATH` as a single
  `[A-Za-z0-9_-]` segment and bakes it into a `<base href>`, so its dashboard
  cannot be nested. It keeps a top-level path, and `/~env/daemons` redirects
  there so the prefix is still a complete index. Its logo is a hard-coded
  absolute `/img/logo.png` in its JS bundle; the gateway serves that path from
  pitchfork **only** when the `Referer` says the request came from the dashboard,
  so it cannot shadow the same path in your own app. If a referrer policy strips
  the path, the dashboard loses its logo and nothing else.

`~` is in RFC 3986's unreserved set, so it needs no encoding, and no framework
generates it — which is the whole reason for choosing it. The prefix is fixed
rather than configurable: it is a documented contract, and a knob would only
make this table wrong.

### Components, and what lives at `/`

What the environment runs is a set of **components**. A component is a directory
with an `clankerpod-component.toml` (its name, title, optional web route, links
and `[env]`) and usually a `pitchfork.toml` (its daemons), plus optionally a
`mise.toml` (tools), an `env.sh` (sourced by login shells), `bin/` (commands) and
a `run` script. The entrypoint knows nothing about any particular one, OpenCode
included. [`docs/components.md`](docs/components.md) is the user-facing guide to
choosing them and writing your own; this section is how they are wired.

The built-in ones are in
[`rootfs/opt/clankerpod/components`](rootfs/opt/clankerpod/components), and
`CLANKERPOD_COMPONENTS` picks them:

| Component | What | Where |
|---|---|---|
| `desktop` | XFCE on a virtual display, over noVNC | `/~env/desktop` |
| `desktop-selkies` | the same desktop over Selkies; conflicts with `desktop`, since both serve `/~env/desktop` | `/~env/desktop` |
| `terminal` | a login shell, over ttyd | `/~env/terminal` |
| `files` | dufs, over the workspace | `/~env/files` |
| `opencode` | OpenCode's web UI and API | `/` |
| `docker` | a rootless Docker engine of your own; see [Docker inside the container](#docker-inside-the-container) | — |
| `smb` | the workspace over SMB, as `dev`, on port 445; see [The SMB share](#the-smb-share) | `smb://<host>/workspace` |

Unset, `CLANKERPOD_COMPONENTS` is `desktop,terminal,files`. Set, it *replaces*
that list rather than adding to it — so OpenCode with the defaults is
`opencode,desktop,terminal,files` — and set but empty means none at all. An
unknown name, or two components claiming the same path, refuses to start.
SSH, sign-in, the `/~env/` index and `/pitchfork` are not components; they are
always there.

The user's own components are links in `~/.clankerpod/components/<name>`, made by
`clankerpod component install`. They are on for as long as they are there, and
are not listed in `CLANKERPOD_COMPONENTS`. A broken one is skipped with a warning
rather than stopping the container; a broken built-in, which the operator asked
for by name, is fatal.

The settings this replaced are refused, not ignored: `CLANKERPOD_PRESET`,
`DESKTOP_ENABLE`, `DESKTOP_BACKEND`, `TTYD_ENABLE`, `DUFS_ENABLE` and
`DOCKER_ROOTLESS_ENABLE` each stop the container at startup, printing the
`CLANKERPOD_COMPONENTS` value that means the same thing. Silently dropping one
would turn off something the operator asked for — OpenCode, say — with no sign
of why. The services' ports and paths are no longer settings either
(`DUFS_PATH`, `TTYD_PORT` and the like): each is fixed in its component's files.

#### One record, every reader

`rootfs/opt/clankerpod/bin/clankerpod-components` (standard-library Python, since
it runs before mise has installed anything) is the reconciler. The entrypoint
runs `reconcile --boot` as root before anything starts, and
`clankerpod component install` and `uninstall` run the same code under sudo
later. From the enabled set it writes:

| File | For |
|---|---|
| `/run/clankerpod/components.json` | what is enabled and what serves `/`, for the healthcheck, `clankerpod urls` and the smoke test |
| `/run/clankerpod/caddy/{routes,root,errors}.caddy` | imported by the Caddyfile |
| `/opt/clankerpod/web/index.html` | the `/~env/` index |
| `/etc/environment`, `/etc/profile.d/98-clankerpod-components.sh` | each component's `[env]`, and its `env.sh` |
| `~/.config/mise/conf.d/clankerpod-<name>.toml` | links to each component's `mise.toml` |
| `~/.clankerpod/bin/<command>` | links to each component's `bin/` entries |

So the index, `clankerpod urls` and the routes cannot disagree about what is
running: they are rendered from the same record. Installing a component at
runtime rewrites the imports, validates the Caddyfile (putting the old imports
back if it is rejected) and reloads Caddy through its admin socket — no restart.

#### What lives at `/`

Exactly one of these, in this order:

1. **A component whose `[http] path = "/"`** — `opencode` is the built-in one.
   Only one component may claim it.
2. **`PRIMARY_COMMAND`**, run under a login shell in the workspace as the dev
   user, in their own supervisor as the `primary` daemon, with the port
   (`PRIMARY_PORT`, default `3000`) in `$PORT`. It is restarted if it exits, and
   `clankerpod logs primary` follows it. Together with the `opencode` component it
   is refused at startup: both would want `/`.
3. **Whatever you run on `PRIMARY_PORT` yourself.**

```
PRIMARY_PORT=3000
PRIMARY_COMMAND=npm run dev -- --port $PORT
```

In the third case only, with nothing listening on the port, `/` serves the
`/~env/` index instead of a bare 502, so an empty workstation explains itself.
The status code stays `502` — the page renders, but nothing is pretending there
is an application when there isn't, so an ingress health check pointed at `/`
still reports the truth. Start your dev server and it takes over `/` and
everything below it immediately; no gateway restart, and the reserved prefix is
untouched. When the container supervises `/` (the first two cases) there is no
fallback: a server that is down surfaces as a real 502.

Caddy falls back only for errors *it* generates — a refused connection. An app
that is up and answering its own 502 shows its own error, which is what you want
while debugging it. A genuinely broken `/~env/` service is likewise never
papered over.

**A component's credential never reaches anything else, because the gateway
never holds one.** If a component's server has a login of its own, the component
puts a small proxy in front of that server and adds the login there; to the
gateway, the healthcheck and everything else it is just a service that needs
none. So `PRIMARY_COMMAND`, and anything you run on the port yourself, can never
be handed it, and the smoke suite asserts the gateway config adds no
`Authorization` header at all.

#### Environment and commands

A component's `[env]` reaches login shells (through the profile snippet),
`ssh box some-command` (through `/etc/environment`, which pam_env reads for every
session), and daemons (the entrypoint puts it in the `user-supervisor` daemon's
own `env` at boot, which the user's daemons inherit — so a component installed
later reaches daemons from the next container start). It is deliberately not in
the system supervisor's `[env]`: there it would reach oauth2-proxy, which reads
`OAUTH2_PROXY_*` as configuration, and Caddy. `env.sh` is for values
that have to be computed, and only login shells source it. A component may not
set the environment's own plumbing (`PATH`, `HOME`, `DISPLAY`, the `MISE_*` and
`PITCHFORK_*` directories and so on). `~/.clankerpod/bin`, where the components'
commands are linked, is first on `PATH` everywhere, so a command there may not
share a name with one of the system's (`sudo`, `pitchfork`, anything in
`/usr/bin` and the like).

### How the OpenCode server itself is protected

The `opencode` component runs two things as one daemon,
`clankerpod-opencode/server` in the user's supervisor: `opencode serve --service`
on `127.0.0.1:4096`, and a small Caddy on `127.0.0.1:4097` in front of it. The
gateway routes `/` to 4097. `--service` registers the server as OpenCode's
shared service, so the `opencode` CLI's default discovery finds it instead of
spawning a second one. The server has its own HTTP basic auth (user `opencode`)
with a password it generates itself and records in
`~/.local/state/opencode/service.json`; the Caddy is given it at start and adds it
to every request. Users authenticate once at the gateway and never see it. The
password belongs to one server process, so if either half dies the daemon does too
and pitchfork starts both again with a fresh one; and the Caddy only starts
listening once the server is up, so 4097 answering means the whole thing is
ready. `PRIMARY_PORT` plays no part in it.

The component's `[env]` sets `OPENCODE_SERVER=http://127.0.0.1:4096` (the server
itself, not the proxy) and `OPENCODE_DISABLE_AUTOUPDATE=1`, and its `env.sh`
reads the password into `OPENCODE_SERVER_PASSWORD` in every login shell. So
`opencode` in the browser terminal or over SSH attaches to the shared server,
`opencode run` uses it too, and `$OPENCODE_SERVER_PASSWORD` is the password
should you need it. Setting `OPENCODE_SERVER_PASSWORD` yourself has no effect.

Only ports **8080** and **22** listen on external interfaces, plus **445** with
the `smb` component. The OpenCode server and its proxy, VNC, websockify, Selkies,
ttyd, dufs and oauth2-proxy are all bound to loopback.

### The SMB share

The `smb` component runs Samba as `dev`, sharing the workspace as `workspace` on
port 445 — no capability needed, since Docker lets unprivileged processes bind
low ports inside a container. Samba cannot sit behind the gateway's sign-in, so
the configurator never publishes 445. On a tailnet or WireGuard tunnel the
sidecar shares the container's network namespace and the tunnel is the boundary,
so the share is reachable over it; anywhere else each Compose project has its
own network, and reaching it is yours to arrange (forward 445 to the container
on a network you trust). Sign in as `dev`, with `SMB_PASSWORD` if it is set, or else a
password generated on first start and kept in
`~/.local/state/clankerpod/smb-password`, so a device that saved it keeps working.
The address and the password are on `/~env/` and in `clankerpod urls`. Samba's
own state, its password database included, is under
`~/.local/state/clankerpod/smb`.

### SSH host keys

The image ships **no** host keys — Debian's `openssh-server` generates them at
package-install time, so leaving them in would give every deployment, and
anyone who pulled the image, the same private key. The entrypoint generates a
set on first start instead, under `/var/lib/clankerpod/ssh`.

**Mount a volume there.** Otherwise the keys live in the container's writable
layer: fine across `restart`, gone the moment you recreate the container to pick
up a new image, and every client then greets you with a changed-host-key
warning. The entrypoint says so loudly if that directory is not a mount.

```yaml
volumes:
  - clankerpod-state:/var/lib/clankerpod
```

With that volume the fingerprint survives both a restart and an image update;
`clankerpod` logs which it did (`generated`/`reusing`) and prints the
fingerprint at every boot.

### Who runs as what

pitchfork is PID 1 and therefore root — it has to be, to reap zombies, run sshd
and drop privileges for everything else. It drops them aggressively:

| Runs as | Processes |
|---|---|
| `root` | pitchfork (PID 1), sshd, the log forwarder, and, when a desktop component is on, the wrapper that starts the system D-Bus (`dbus-daemon` itself drops to `messagebus`) |
| `gateway` (system account, no shell, **no sudo**) | Caddy and oauth2-proxy |
| `dev` (uid 1000, passwordless sudo) | your own pitchfork supervisor, and so every component's daemons — the OpenCode server and its proxy, Xvfb, the whole XFCE desktop, x11vnc, websockify, Selkies, ttyd, dufs, the rootless Docker engine, smbd — plus Chromium, `PRIMARY_COMMAND`, and the startup scripts |

So **the desktop and everything in it runs as `dev`**, never root — open a
terminal on the noVNC desktop and you are `dev`, same as over SSH. That holds
for a component of your own too: it cannot ask to run as root.

The two network-facing proxies get their own throwaway account precisely
*because* `dev` has passwordless sudo: a hole in the edge shouldn't hand over
root. Caddy carries `cap_net_bind_service`, so it can still bind a low
`GATEWAY_PORT` without being root.

The virtual display is protected by an MIT-MAGIC-COOKIE in
`/home/dev/.Xauthority`. Without it, every local account — including `gateway` —
could attach to the desktop and inject keystrokes into whatever `dev` has open,
which would have made that account's lack of sudo worth very little. `dev` owns
the cookie, so GUI applications started over SSH still land on the display with
nothing to configure.

Credentials for the gateway (`GOOGLE_CLIENT_SECRET`, `GITHUB_CLIENT_SECRET`,
`GATEWAY_PASSWORD`, the cookie secret) are unset before the supervisor is
started. oauth2-proxy reads them from root-owned files instead, so they are
absent from the environment of the OpenCode server — the process that runs
whatever the agent was asked to run. Note that a secret passed with `-e` still
sits in the container's *config*, where `docker inspect` and `docker exec` can
see it; the `_FILE` form avoids that entirely.

`dev` has passwordless sudo, so you can install things inside the container
freely — the image prunes apt's package lists, so run `sudo apt-get update`
first:

```bash
sudo apt-get update && sudo apt-get install -y tmux
mise use -g python@3.13     # no sudo needed; mise is owned by dev
```
 That also means anyone who gets past the gateway has root in
the container — which is why the allow list is mandatory and why each person
should get their own container.

---

## Configuration

See [`.env.example`](.env.example) for the annotated list. The essentials:

| Variable | Default | Purpose |
|---|---|---|
| `PUBLIC_URL` | `http://localhost:8080` | External base URL; drives OAuth redirects |
| `AUTH_MODE` | `google` | `google` / `github` / `basic` / `none` |
| `GOOGLE_CLIENT_ID` / `GOOGLE_CLIENT_SECRET` | — | Required for `google` |
| `GITHUB_CLIENT_ID` / `GITHUB_CLIENT_SECRET` | — | Required for `github` |
| `GITHUB_USERS` / `GITHUB_ORG` / `GITHUB_TEAM` | — | The `github` allow list; at least one, or an `ALLOWED_EMAIL*` |
| `ALLOWED_EMAILS`, `ALLOWED_EMAIL_DOMAINS` | — | Who may sign in |
| `OAUTH2_PROXY_COOKIE_SECRET` | generated | Set it to survive restarts cleanly |
| `CLANKERPOD_COMPONENTS` | `desktop,terminal,files` | The built-in components to run; setting it replaces the list (see [Components](#components-and-what-lives-at-)) |
| `PRIMARY_COMMAND` | — | A command to run and supervise at `/`, with the port in `$PORT`; not with `opencode` |
| `WORKSPACE_DIR` | `/workspace` | Where the agent, terminals and file manager start |
| `PRIMARY_PORT` | `3000` | The port `/` proxies to when no component serves it |
| `SSH_AUTHORIZED_KEYS` | — | Newline- or `;`-separated public keys |
| `SSH_PASSWORD` | — | Enables password auth (prefer keys) |
| `DESKTOP_RESOLUTION` | `1920x1080x24` | Virtual display geometry, `WxH` or `WxHxD` |
| `DESKTOP_DPI` | `96` | Text and window scale (`192` is 200%, for a 4K screen); sets Xvfb's DPI, XFCE's `Xft/DPI` and `Xft.dpi` |
| `DESKTOP_BG_COLOR` | `#333333` | Solid desktop background colour, `#RGB` or `#RRGGBB`. No wallpaper |
| `TTYD_WRITABLE` | `true` | Whether the browser terminal accepts input |
| `MISE_TOOLS` | — | Extra global tools, e.g. `python@3.13 go@latest` |
| `USER_SUPERVISOR_ENABLE` | `true` | Run the dev user's own pitchfork at boot — and with it every component |
| `USER_WEB_ENABLE`, `USER_WEB_PATH` | `true`, `pitchfork` | pitchfork's web dashboard |
| `DUFS_ROOT`, `DUFS_ARGS` | `/workspace`, — | What the file manager serves, and extra dufs flags |
| `SMB_PASSWORD` | generated | The `smb` component's password for `dev` |
| `PROVISION_TIMEOUT` | `900` | Seconds each [startup script](#startup-scripts) may take |
| `CLANKERPOD_STATE_DIR` | `/var/lib/clankerpod` | Where the SSH host keys are kept |
| `X_TCP_ENABLE` | `false` | Let the display accept TCP (still cookie-gated) |
| `TZ`, `PUID`, `PGID` | `UTC`, `1000`, `1000` | Timezone and uid/gid remapping |

Every variable also accepts a `<NAME>_FILE` form pointing at a file, for Docker
or Kubernetes secrets:

```yaml
environment:
  GOOGLE_CLIENT_SECRET_FILE: /run/secrets/google_client_secret
```

### Three ways to give it the OAuth client secret

Pick whichever suits your deployment:

```bash
-e GOOGLE_CLIENT_SECRET=GOCSPX-...              # plain environment variable
-e GOOGLE_CLIENT_SECRET_FILE=/run/secrets/gcs   # read from a file at startup
-e OAUTH2_PROXY_CLIENT_SECRET=GOCSPX-...        # oauth2-proxy's own variable
```

With `AUTH_MODE=github` the first two are spelled `GITHUB_CLIENT_SECRET` and
`GITHUB_CLIENT_SECRET_FILE`; the third is the same variable either way.

All three end up the same way: the entrypoint writes the value to a root-owned
file and hands oauth2-proxy `--client-secret-file`, so it appears neither in the
process list nor in the environment of the daemons that run your code.
`OAUTH2_PROXY_COOKIE_SECRET` is treated identically, and any *other*
`OAUTH2_PROXY_*` variable is passed through to the process untouched.

The cookie secret has to decode to 16, 24 or 32 bytes. A wrong length is
rejected at startup, by name, rather than left to oauth2-proxy's rather less
helpful `missing setting: cookie-secret`:

```bash
head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '='
```

`scripts/auth-matrix.sh` boots the image once per combination of these inputs
and checks oauth2-proxy actually starts.

### Provider credentials for OpenCode

Either pass API keys as environment variables (`ANTHROPIC_API_KEY`,
`OPENAI_API_KEY`, …), or sign in interactively with `/connect` in the web UI or
the TUI — that is persisted in the home volume and survives restarts.

You can also drop a config in without rebuilding:

```bash
-e OPENCODE_CONFIG_CONTENT='{"model":"anthropic/claude-opus-5"}'
# or mount one at /home/dev/.config/opencode/opencode.json
```

---

## Operating it

```bash
docker exec -it clankerpod clankerpod status      # state of every service
docker exec -it clankerpod clankerpod urls        # what this container serves
docker exec -it clankerpod clankerpod logs caddy  # follow one service
docker exec -it clankerpod clankerpod logs provision  # what the startup scripts did
docker exec -it clankerpod clankerpod top         # pitchfork's interactive dashboard
docker exec -it clankerpod clankerpod config      # the rendered gateway config
docker exec -it clankerpod clankerpod daemons     # the rendered daemon definitions
docker exec -it clankerpod clankerpod restart primary  # PRIMARY_COMMAND
docker exec -it clankerpod clankerpod component list  # components, and whether they run
```

`clankerpod component install|uninstall|list|check` manages components; see
[`docs/components.md`](docs/components.md). With the `opencode` component,
`opencode` in a login shell (the browser terminal, or SSH) attaches the TUI to
the shared server, and `$OPENCODE_SERVER_PASSWORD` is its password.

### Supervision

[pitchfork](https://pitchfork.jdx.dev) runs as PID 1 in its container mode, so
zombies are reaped and `docker stop` shuts every daemon down in order — a clean
exit takes a few seconds, well inside Docker's grace period.

It is started with `--force`, so it always takes over on boot. Its state lives
in `/var/lib/pitchfork` on the writable layer; a graceful stop clears it, but an
ungraceful end (SIGKILL, OOM, a host crash or reboot) leaves a record naming the
old PID 1. Since PID 1 is alive again on the next `docker start`, without
`--force` pitchfork would decide a supervisor is "already running with pid 1"
and refuse to start — taking `sshd` and everything else down with it. The dev
user's supervisor passes `--force` for the same reason.

There are two supervisors. The system one (PID 1, root) runs only the plumbing:
`sshd`, `dbus` (only when a desktop component is on — the system bus has to be
root's), `oauth2-proxy` (OAuth modes), `caddy`, `user-supervisor` and
`zz-log-forward`. Everything else — every component's daemons and
`PRIMARY_COMMAND` — runs in the dev user's own supervisor, described
[below](#your-own-daemons--including-the-components).

Daemons declare what they need rather than guessing at timing, as in the
`desktop` component's `pitchfork.toml`:

```toml
[daemons.x11vnc]
run = "/opt/clankerpod/bin/run-x11vnc"
depends = ["xvfb"]        # start ordering, resolved topologically
ready_port = 5900         # "up" means the port answers
retry = true
```

`clankerpod` is the way in for system services: it sets the system supervisor's
directories and sudos into it for you. A bare `pitchfork` resolves to the
*invoking user's* supervisor, which is the point — but it means
`docker exec <container> pitchfork list` looks at the dev user's supervisor and
fails on permissions. Use `clankerpod status` there.

pitchfork captures each daemon's output into its own log store, which is what
`clankerpod logs` and `pitchfork logs` read. A small `zz-log-forward` daemon also
streams both supervisors' output to PID 1's stdout, so `docker logs -f clankerpod`
and your log driver still see the lot, prefixed with `[global/<daemon>]` for the
system's and `[clankerpod-<component>/<daemon>]` for the components'. The user's
set of daemons grows after boot (components start once the supervisor is up, and
can be installed at any time), so the forwarder notices new ones and follows them
too.

The container's `HEALTHCHECK` (`/opt/clankerpod/bin/healthcheck`) probes the
gateway; whatever serves `/`, when the container supervises it (a component, or
`PRIMARY_COMMAND`); and the web port of every enabled *built-in* component, so
"healthy" means the desktop, terminal and file manager are actually up rather
than merely routed. Your own components never affect it: one that never comes up
is yours to fix, and must not make an orchestrator restart the container.

Logs are rotated so they cannot fill the disk. pitchfork prunes both supervisors'
stores hourly, keeping the last `LOG_RETENTION_LINES` lines (default `10000`) per
daemon and nothing older than `LOG_RETENTION_DAYS` days (default `7`). The
store is kept in SQLite's auto-vacuum mode, so pruning gives the disk space back, and
pitchfork's own `pitchfork.log` is limited to warnings and emptied on each start. The
compose file the configurator writes also caps Docker's own copy of the output
(`json-file`, 3 × 10 MB per container).

Run `scripts/smoke-test.sh` against a live container to check the whole thing:

```bash
./scripts/smoke-test.sh http://localhost:8080 dev:changeme
```

### Your own daemons — including the components'

The system supervisor is root's and stays that way. You get a **second,
unprivileged pitchfork supervisor of your own** — its own state, socket and
logs — so `pitchfork` as `dev` means *your* daemons and can't touch the
container's.

**Every component's daemons run there**, as `dev`, each under its component's
namespace: `clankerpod-desktop/xvfb`, `clankerpod-desktop/session`,
`clankerpod-desktop/x11vnc`, `clankerpod-desktop/novnc`, `clankerpod-terminal/ttyd`,
`clankerpod-files/dufs`, `clankerpod-opencode/server`, `clankerpod-docker/dockerd`,
`clankerpod-smb/smbd`, and yours alongside. So does `PRIMARY_COMMAND`, as
`primary`. They are the things you are here to use rather than the plumbing, so
you can restart them, read their logs and watch their memory without sudo — from
the terminal, or from pitchfork's web UI at `<PUBLIC_URL>/pitchfork`:

```bash
pitchfork restart clankerpod-opencode/server      # no sudo
pitchfork logs -f clankerpod-opencode/server
```

The supervisor's config, `~/.config/pitchfork/config.toml`, ends in a managed
block rewritten on every start, so an existing config volume picks up changes.
It holds `primary`, when `PRIMARY_COMMAND` is set, and a boot daemon,
`components`, that runs `clankerpod-components start-all` once the supervisor is
up: it starts each component's daemons from that component's own
`pitchfork.toml`, one at a time with dependencies first, and then exits. Anything
you put above that block is yours and is left alone.

Before the supervisor starts, `run-user-supervisor` runs the
[startup scripts](#startup-scripts), so a component one of them installs is in
place by the time `components` runs. The system supervisor waits for it to come
up for 900 s plus `PROVISION_TIMEOUT` per script, so a slow but working set of
scripts never times it out (which would restart it, and run them all again).

Add your own alongside it:

```bash
$ $EDITOR ~/.config/pitchfork/config.toml   # above the managed block
[daemons.api]
run = "npm run dev"
dir = "/workspace/my-app"
ready_port = 3000
boot_start = true      # comes up with the container
retry = true

$ pitchfork start api
$ pitchfork list
global/api                  running
clankerpod-terminal/ttyd     running
clankerpod-files/dufs        running
$ pitchfork logs -f api
$ pitchfork tui                # the same dashboard, in the terminal
```

Set `USER_WEB_ENABLE=false` to drop the web dashboard, or `USER_WEB_PATH` to
serve it somewhere other than `/pitchfork`. It has to stay a single path segment
of `[A-Za-z0-9_-]` — pitchfork rejects anything else, which is why this one
service sits outside `/~env/`. It binds loopback only; the gateway
is what exposes it, behind the same authentication as everything else. Note that
it can edit the config and stop daemons — no more privilege than the TUI already
gives, but worth knowing.

Project daemons are usually better off in a `pitchfork.toml` next to your code —
`/workspace/pitchfork.toml` is on a volume, so it survives a rebuild, and
`pitchfork start -l` starts everything in it.

`clankerpod status` shows both tables at once. The `clankerpod` commands that touch
system services sudo into root for you; `clankerpod mine` lists just yours.

Set `USER_SUPERVISOR_ENABLE=false` if you don't want the user supervisor running
at boot — you can still start one on demand. Nothing then starts the components'
daemons or `PRIMARY_COMMAND`, and the entrypoint says so.

Because the two supervisors cannot see each other, nothing in the system set
`depends` on anything a component runs. Caddy is a proxy and does not need its
upstreams at startup, and the health check tests them as well as the gateway, so
"healthy" still means they are actually up.

Two details worth knowing if you go poking at this:

- `/etc/pitchfork/config.toml` is deliberately left empty. pitchfork reads it as
  the system-wide config layer for *every* supervisor, and a root-only file
  there is fatal for an unprivileged one — so the system supervisor keeps its
  config in `/opt/clankerpod/pitchfork` instead.
- `/tmp/fslock` is pre-created mode 1777. pitchfork locks there, and whichever
  supervisor started first would otherwise own the directory and shut everyone
  else out.

Over SSH, the toolchain is on `PATH` for interactive *and* non-interactive
sessions:

```bash
ssh -p 2222 dev@host
ssh -p 2222 dev@host 'opencode run "summarise this repo"'
```

The default locale is `C.UTF-8`, and PAM hands it to every session. `sshd`
deliberately does not accept `LANG` or `LC_*` from the client — the image
removes Debian's own `AcceptEnv` line and allows only `TERM`, `COLORTERM` and
`NO_COLOR` — so an SSH session always lands on `C.UTF-8`.

mosh can't be gated that way: mosh-client forwards the client's locale to
mosh-server over its own channel, never through `AcceptEnv`. So the image also
generates `en_US.UTF-8` (the locale the common clients send) alongside
`C.UTF-8`. A forwarded `en_US.UTF-8` then resolves instead of making every
shell warn about `setlocale`, and the session keeps the locale the client
asked for. A client that forwards some other absent locale still warns; set it
to `en_US.UTF-8` or `C.UTF-8`, or generate the one you want in your own
`FROM` image.

A browser terminal (ttyd) or a mosh session is remote, but — unlike SSH —
nothing sets `SSH_CONNECTION` in it. `/etc/profile.d/50-clankerpod-remote.sh`
sets a placeholder one when a login shell's ancestor process is `ttyd` or
`mosh-server`, so tools that tell remote from local behave as they would over
SSH. The case that prompted it: Claude Code's TUI copies drag-selected text with
the OSC 52 escape — which a browser terminal or mosh relays to your real
clipboard — only when it sees a remote session; otherwise, because this image
sets `DISPLAY` so GUI tools work, it copies to the container's own X clipboard,
which you never see. Real SSH already exports `SSH_CONNECTION`, and a local
desktop terminal has neither ancestor, so only ttyd and mosh are marked — and
`DISPLAY` stays set, so GUI tools keep working.

### Startup scripts

Executables in `/etc/clankerpod/provision.d/` — supplied through compose
`configs:` — run on every start, before the user's supervisor and so before any
component's daemons: `run-user-supervisor` runs `/opt/clankerpod/bin/provision`
first. They run as `dev` in a login shell, in the workspace, one at a time in
name order, each through `bash` so a config mounted without its executable bit
still runs. Each gets `PROVISION_TIMEOUT` seconds (default 900); a failure or a
timeout is logged and the next one runs, because a flaky network must never keep
the environment from starting. Their output goes to the user-supervisor's log and
to `~/.local/state/clankerpod/provision.log`, which `clankerpod logs provision`
prints. [`docs/components.md`](docs/components.md#setting-things-up-when-the-container-starts)
has the compose snippet and how to write them.

### Docker inside the container

Off by default. Add the `docker` component (`CLANKERPOD_COMPONENTS=desktop,terminal,files,docker`)
and the dev user gets their own **rootless Docker engine**, supervised alongside
their other daemons — so an agent can bring up Postgres, Redis or anything else
in a container without being handed the host's docker socket:

```bash
docker compose up -d          # the plugin is in the image
docker run -d -p 5432:5432 -e POSTGRES_PASSWORD=secret postgres:17
pitchfork logs -f clankerpod-docker/dockerd     # it is your daemon; no sudo
```

`DOCKER_HOST` is set for you, images land on the home volume so they survive a
recreate, and root inside those containers is your unprivileged `dev` uid
outside — a container's own users map into `dev`'s subuid range, which is what
lets stock images like `postgres` drop privileges normally.

**The host has to relax this container's sandbox for it.** A rootless daemon
needs five things a stock container does not get, and all five are required:

| Flag | Why |
|---|---|
| `--cap-add SYS_ADMIN` | `newuidmap` is setuid-root, so its euid stops matching the owner of the user namespace it is mapping. That loses the kernel's "namespace owner holds all capabilities in it" shortcut and falls through to `CAP_SYS_ADMIN`, which docker drops. |
| `--security-opt seccomp=unconfined` | `runc` joins a session keyring per container and `keyctl` is not in the default profile. The daemon starts fine without this; the containers it runs fail with `unable to join session keyring`. |
| `--security-opt apparmor=unconfined` | On an AppArmor host the `docker-default` profile denies `mount`, and rootlesskit's first act is to remount `/` shared inside its own mount namespace. Without this the daemon dies with `[rootlesskit:child] error: failed to share mount point: /: permission denied`. Hosts without AppArmor (most non-Debian/Ubuntu ones) do not need it, and the entrypoint only asks for it where AppArmor is enforcing. |
| `--security-opt systempaths=unconfined` | `dockerd-rootless.sh` sets `net.ipv4.ip_forward` inside its own network namespace, and `/proc/sys` is read-only in a stock container. |
| `--device /dev/net/tun` | slirp4netns builds a tap device to give the daemon its network namespace. |

The entrypoint checks for all five — and for the host kernel restriction below —
at startup. If any is missing it names it, drops `docker` from the enabled
components with a warning and carries on, rather than crash-looping something
that cannot work.

```bash
docker run -d --name clankerpod --shm-size=2g \
  --cap-add SYS_ADMIN \
  --security-opt seccomp=unconfined \
  --security-opt apparmor=unconfined \
  --security-opt systempaths=unconfined \
  --device /dev/net/tun \
  -e CLANKERPOD_COMPONENTS=desktop,terminal,files,docker \
  ...
```

One host prerequisite is not a `docker run` flag. A kernel that restricts
unprivileged user namespaces — `kernel.apparmor_restrict_unprivileged_userns=1`,
the default on Debian 13 and Ubuntu 23.10+ — denies rootlesskit the namespace it
has to create, so the daemon dies before it starts with `[rootlesskit:parent]
error: failed to start the child: fork/exec /proc/self/exe: permission denied`.
`apparmor=unconfined` does not lift it: on a restricted kernel an unconfined task
is exactly what the restriction targets, and the `dockerd-rootless` process runs
as the dev uid with no `CAP_SYS_ADMIN` to exempt it. Fix it on the host, not in
the container:

```bash
sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
echo 'kernel.apparmor_restrict_unprivileged_userns=0' | sudo tee /etc/sysctl.d/99-userns.conf
```

Setting it to `0` is the pre-23.10 default and what most distributions still
ship; the cost is re-widening the unprivileged-userns attack surface host-wide,
which matters only where untrusted users can get a shell on the host. The
entrypoint reads this value — it is the host's, visible from the container — and
if it is `1` it names it and drops `docker` with the same warning rather than
crash-loop.

Weigh that against the isolation the rest of this image is built on: it is a
real widening of what code in the container can do, and this is a container
that runs code an agent was asked to run. It is still well short of
`--privileged` — no blanket device access, and no path from container-root to
host-root. Two limits worth knowing:

- **No cgroup delegation**, so `--memory` and `--cpus` on inner containers are
  ignored. Nothing stops a runaway container from taking the whole workstation's
  memory.
- **Nested storage.** The engine keeps its own overlay tree on the home volume;
  a few large images will show up in that volume's size, not the image's.

If all you want is a database to develop against, installing it as a normal
daemon under your own supervisor needs none of this and no host flags at all:

```toml
[daemons.postgres]
run = "postgres -D /workspace/.pgdata"
ready_port = 5432
boot_start = true
```

### mosh

Better than SSH over a flaky connection — it survives roaming and suspend. The
client picks the UDP port, so pass a range the container publishes:

```bash
mosh -p 60000:60010 --ssh="ssh -p 2222" dev@host
```

The image `EXPOSE`s `60000-60010/udp` and compose publishes the same range
(`HOST_MOSH_PORTS` to change it). One port per concurrent session, so widen the
range if you want more than ten. `clankerpod urls` prints the exact command.

### Volumes

| Path | Holds |
|---|---|
| `/workspace` | your code |
| `/home/dev` | **everything else you accumulate** — see below |
| `/var/lib/clankerpod` | generated SSH host keys |

Three volumes, and you want all three. The home directory is the one that is
easy to under-mount and regret: it holds OpenCode sessions and provider logins,
your own daemon definitions, browser profiles, git config, shell history,
SSH client config, and any tool the agent installs into `~/.local/bin`,
`~/.cargo`, `~/.npm-global` and so on. Without it, everything an agent set up for
itself is gone the moment you recreate the container on a new image. The
entrypoint warns if it or the state directory is not a mount.

Either of the first two can be a host directory instead of a Docker volume — the
configurator and `setup.ts` both offer it for each. The container runs as the owner of
the directory it is given (`PUID`/`PGID`), so with both bind-mounted, `/workspace`'s
owner wins and the home directory should be owned by the same user.

A *named* volume is seeded from the image on first use, so the dotfiles the
image ships arrive as normal. A *bind* mount arrives empty, so the entrypoint
copies in anything missing without touching what is already there.

### Toolchains

mise keeps two sets of installs. The image's own — node and dufs — live in
`/opt/mise`, locked and read as shared, read-only installs. Everything else
lives in the home volume (`~/.local/share/mise`): the agent tools described
below, and anything you add with `mise use -g`. So a pulled image updates the
image's tools, and the volume keeps yours.

#### The agent tools

The agent tools are not in the image. They move faster than it does, so the
reconcile links two kinds of file into `~/.config/mise/conf.d/`, and on every
start the entrypoint installs what they declare and runs `mise upgrade` on each
tool:

- **Every environment:** each file in
  [`rootfs/opt/clankerpod/mise.d`](rootfs/opt/clankerpod/mise.d), as
  `clankerpod--<name>.toml`. Nothing ships there by default; drop a `*.toml` in
  to install a tool for every component regardless of which are enabled.
- **Each enabled component:** its own `mise.toml`, as `clankerpod-<name>.toml` —
  for `opencode`, `"npm:@opencode/cli" = { version = "latest", allow_builds = [...] }`.
  A component of your own gets the same treatment, and its tools are installed
  when you install it.

They are links, not copies, and every `clankerpod-*` file in that directory
belongs to the reconcile: the ones no longer wanted are removed (and so are the
`00-clankerpod-*.toml` copies earlier releases wrote), which is how turning a
component off stops its tools being declared and kept current. It does not
uninstall what it already put in the volume (`mise uninstall npm:@opencode/cli`
does). Files of your own in `conf.d` are left alone — including
`conf.d/clankerpod.toml`, if an earlier release seeded you one; delete it when you
no longer want its tools declared. To pin a version, declare the tool yourself in
`~/.config/mise/config.toml` (`"npm:@opencode/cli" = "2.0.32"`), which takes
precedence and stops the upgrades for that tool.

The first start on a new volume downloads them, which takes a minute or so, and
needs the npm registry. If a later start cannot reach it, the tools already in
the volume are used and the entrypoint logs a warning. If a *first* start cannot,
OpenCode has nothing to run; `pitchfork logs clankerpod-opencode/server` says so,
and it retries.

The image's own tools are declared in [`mise/config.toml`](mise/config.toml) and
pinned in [`mise/mise.lock`](mise/mise.lock), which records an exact version and
a **SHA256 checksum per architecture**. The build installs from the lockfile, so
it gets the same node every time and verifies it — rather than resolving whatever
24.x happens to be newest that day. To move it:

```bash
mise lock --global --bump --platform linux-x64,linux-arm64
```

mise reads that file as its *system* config, so it never collides with what you
declare in `~/.config/mise` on the home volume.

Your own tools persist with the volume, and the entrypoint runs `mise install`
at every start, so a tool that is declared but missing (a new volume, say) is
fetched again:

```bash
$ mise use -g jq@1.7        # declared and installed in the home volume
$ jq --version              # jq-1.7
# ...recreate the container on a new image...
$ jq --version              # jq-1.7, still there
```

`MISE_TOOLS` does the same thing declaratively from your compose file. Heavyweight
toolchains are still better put in the image with a `FROM ghcr.io/dtinth/clankerpod`
of your own, so a fresh volume does not have to download them.

#### Shims, and where they stop

mise runs in **shims mode**, everywhere — there is no `cd` hook in any shell.
A shim resolves the tool version *and* applies the enclosing `mise.toml`'s
`[env]` to the process it starts, so a project's environment reaches a daemon,
`ssh host <command>`, an IDE and anything the agent shells out to, none of which
ever display a prompt for a hook to attach to:

```bash
$ cat /workspace/api/mise.toml
[env]
DATABASE_URL = "postgres://localhost/api"

$ ssh box 'cd /workspace/api && node -e "console.log(process.env.DATABASE_URL)"'
postgres://localhost/api      # no prompt, no hook, still set
```

Three things follow from using shims:

- The vars are set for the process the shim starts, not for the shell around
  it. `echo "$DATABASE_URL"` shows nothing, and a tool that is *not* mise-managed
  (an apt-installed `psql`, say) does not see them. Use `mise x -- psql ...` or
  `mise run` for those, or `eval "$(mise env)"` to pull them into the shell.
- `which node` reports the shim, not the tool. `mise which node` gives the real
  path.
- The shims reach `PATH` before your dotfiles run, so a `~/.bashrc` that
  *assigns* `PATH` rather than prepending to it drops them, and `node` falls
  back to Debian's. Nothing puts the entry back — `PATH` is yours. Prepend
  (`PATH="$HOME/.local/bin:$PATH"`) and mise keeps working.
- If a declared tool is not installed, a shim falls back to the next
  same-named executable on `PATH` rather than failing — so a missing `python`
  can silently become the system one. Auto-install is on, which normally
  prevents that, and the entrypoint pre-installs from your declarations at boot.

#### Untrusted repositories

A `mise.toml` in a repository can set environment variables and define tasks, so
mise does not load one until you trust it:

```
mise WARN /workspace/some-repo/mise.toml is not trusted, run `mise trust` to enable it
```

That is the right default here, where an agent clones code it has never seen —
and it is asserted by the smoke suite. In shims mode the gate matters more, not
less: an untrusted `[env]` would otherwise reach every tool run inside the repo,
not just a shell sitting in it. For the same reason `MISE_YES` is a build-time
`ARG` rather than an image `ENV` — left in the environment it auto-answers the
trust prompt, which would hand a freshly cloned repository exactly what the
prompt is there to withhold. `mise trust` accepts a config once you
have looked at it. Two further knobs if you want more distance from repository
content: `MISE_SAFE=1` blocks template functions, hooks and scripts while still
resolving versions, and the `paranoid` setting requires re-trusting a config
whenever its contents change. Neither is on by default, because an agent that
runs a repository's build is already running its code.

Mounting host directories at `/workspace` or `/home/dev`? Set `PUID`/`PGID` to
match their owner.

### The desktop

Geometry comes from the environment, either as one value or as parts:

```bash
-e DESKTOP_RESOLUTION=2560x1440x24   # WxH or WxHxD (depth 8/15/16/24/30)
-e DESKTOP_RESOLUTION=1600x900       # depth defaults to 24
# or, equivalently
-e DESKTOP_WIDTH=1600 -e DESKTOP_HEIGHT=900 -e DESKTOP_DEPTH=24
```

The configurator asks for the same thing in friendlier terms: a screen size from a menu
(or typed) and a text-and-window size of 100–300%, which it writes as `DESKTOP_RESOLUTION` and
`DESKTOP_DPI` (96 × the percentage). Both are applied in the desktop session itself, so XFCE and
Chromium follow. Choosing the defaults writes nothing, and a value you put in `.env` by hand is
kept unless the configurator is asked for something else.

An unparseable value fails at startup with a message naming the expected form,
rather than leaving you with a dead display.

The desktop is a plain solid colour, no wallpaper — `DESKTOP_BG_COLOR` (`#RGB`
or `#RRGGBB`, default `#333333`) sets it, applied as the xfdesktop backdrop for
every connected monitor. Fonts default to Liberation: `/etc/fonts/local.conf`
aliases the generic `sans-serif` / `serif` / `monospace` families to Liberation
Sans / Serif / Mono, so XFCE's "Sans", the terminal's "Monospace" and Chromium's
defaults all resolve to one metric-compatible set. For Thai, `sans-serif` falls
through to **Noto Sans Thai Looped** (the looped `ตัวอักษรมีหัว` style, more
legible for body text) rather than the loopless Noto Sans Thai — Latin stays
Liberation, only Thai codepoints take the looped font. That looped font is
vendored under `rootfs/usr/local/share/fonts`, not taken from `fonts-noto-core`:
Debian's 2020 build (named "Noto Looped Thai") drops a tone mark when it stacks
above an upper vowel, so `เรื่อง` loses its mai ek. The vendored v2.000 stacks
them correctly.

**Several people can watch and use the same desktop at once.** x11vnc runs with
`-shared -forever`, and websockify forks a process per browser, so viewers join
the session rather than kicking each other off. `scripts/smoke-test.sh` asserts
this by opening four concurrent RFB connections.

Resolution is fixed for the life of the display: Xvfb has no dynamic RandR
resizing, so noVNC's client-side scaling is what adapts to your window. noVNC
opens with that local scaling on by default (`resize=scale`), so the desktop
fits the window out of the box; pick a different scaling mode in noVNC's own
settings panel. For a different geometry, change `DESKTOP_RESOLUTION` and
recreate the container. The
display's daemons are yours, so restarting it needs no sudo:
`pitchfork restart clankerpod-desktop/xvfb`, then `clankerpod-desktop/session` and
`clankerpod-desktop/x11vnc` (under Selkies, the same names under
`clankerpod-desktop-selkies/`, and `selkies`). Set `VNC_PASSWORD` for a second factor in front of the desktop specifically, and
`VNC_VIEW_ONLY=true` for a read-only session.

The VNC server binds loopback only, so a direct VNC client reaches it through
the gateway or an SSH tunnel (`ssh -p 2222 -L 5900:localhost:5900 dev@host`,
then connect to `localhost:5900`). `VNC_LISTEN_ALL=true` drops that and binds
every interface (`0.0.0.0:5900`) instead — for a client that can't tunnel, such
as an iPad VNC app over Tailscale: the container shares the tailscale netns, so
the desktop is then reachable straight at `<tailnet-ip>:5900` with no serve
entry. Set `VNC_PASSWORD` when you do, because the default is no VNC auth at all
— otherwise anyone who can reach the host on 5900 has the desktop. Startup warns
loudly if `VNC_LISTEN_ALL` is on without a password. This only applies to the
noVNC backend; Selkies ignores the `VNC_*` settings.

### Selkies backend

The `desktop-selkies` component, in place of `desktop`, swaps x11vnc + websockify for [Selkies](https://selkies.io),
installed from PyPI into `/opt/selkies` (see the Dockerfile). It attaches to the same
`:1` display, so XFCE and any headed Chromium show up as before. A `pulseaudio` daemon
with a null sink `output` provides audio. Caddy passes `/~env/desktop/*` through
unstripped (Selkies runs with `--subfolder`); its own login is off and it listens on
loopback only, so the gateway is the only way in. Differences from noVNC to know about:
the page needs HTTPS or `localhost` (plain HTTP on another host fails with "requires a
secure connection"); the first page is the one read-write client and later ones join
view-only with `#shared`; resizing is off because Xvfb is fixed at `DESKTOP_RESOLUTION`.
The client UI scaling is pinned with `--scaling-dpi` (`SELKIES_SCALING_DPI`, default `96`
= 100%): a single value locks it, so the client cannot change it and Selkies no longer
auto-picks a device-pixel-ratio scale — which on a phone lands on 300% and breaks its
own layout. The desktop's own `DESKTOP_DPI` still scales XFCE inside the display.
The smoke test reads the backend from the enabled components (`SMOKE_DESKTOP_BACKEND`
overrides it). The defaults stay on noVNC.

### Files

[dufs](https://github.com/sigoden/dufs) serves the workspace at
`<PUBLIC_URL>/~env/files` — browse it, drag files in, download a folder as an
archive, search, rename, delete. Useful when the thing you need to move is not
worth an `scp` invocation, and when you are working from a tablet or a machine
without your keys.

It is the `files` component, so a daemon of *your* supervisor, not the system's:
it runs as `dev`, writes files as `dev`, shows up in `/pitchfork` as
`clankerpod-files/dufs`, and `pitchfork restart clankerpod-files/dufs` needs no
sudo. It binds loopback, so the gateway's
authentication is what stands in front of it.

It runs with `--allow-all` (upload, delete, search, archive and symlinks) and
`--render-try-index`, so a symlink in the workspace is followed and a directory
with an `index.html` serves that instead of a listing. dufs runs as `dev`, so a
symlink reaches nothing `dev` couldn't already read. Add anything else dufs
takes with `DUFS_ARGS`:

```bash
DUFS_ROOT=/srv/shared    # serve something other than /workspace
DUFS_ARGS='--hidden .git'
```

It always lives at `/~env/files`; leave `files` out of `CLANKERPOD_COMPONENTS` to
turn it off.

dufs is installed by mise from `mise/config.toml`, so it is pinned and
checksum-verified in the lockfile like everything else.

### Running a GUI app from your own machine

The desktop is a real X display, and you can point an application on another
machine at it. Forward the display socket over SSH and copy its cookie across:

```bash
# 1. forward the container's X socket to a spare local display number
ssh -p 2222 -N -L /tmp/.X11-unix/X99:/tmp/.X11-unix/X1 dev@host &

# 2. copy the cookie over, registered against that local number
cookie=$(ssh -p 2222 dev@host 'clankerpod x-cookie' | awk '{print $3}')
xauth add :99 MIT-MAGIC-COOKIE-1 "$cookie"

# 3. run something
DISPLAY=:99 xeyes
```

It then appears on `/~env/desktop` alongside everything else. Plain X clients work as
they are; GTK applications generally want a session bus, so run them under
`dbus-run-session` or just start them inside the container.

`clankerpod x-cookie` is there so you do not have to go digging for the cookie.
If you would rather forward a TCP port than a socket, set `X_TCP_ENABLE=true`
and the display listens on `600<N>` — still cookie-protected, but do not publish
that port.

### Chromium, and browser automation

Chromium is installed from Debian and wired to the virtual display:
`CHROME_BIN=/usr/bin/chromium` and `DISPLAY=:1` are set for every session, so a
browser a tool launches runs headed on `:1` — open `/~env/desktop` and you can
*watch* it work.

**No browser-automation tool is installed by default.** Earlier images shipped
`agent-browser` and seeded a `~/.agent-browser/config.json`; both are gone, since
there are good alternatives now (OpenCode Browse, Playwright, Puppeteer,
agent-browser itself) and which one to use is the user's call. Install your own
the way you would any tool — with mise, or from a startup script so it is there
on a fresh volume:

```bash
mise use -g npm:agent-browser          # or: npm:playwright, etc.
```

Point it at the system Chromium (most tools read `CHROME_BIN`, or take an
executable-path flag) rather than letting it download its own, and run it headed
so it shows on the desktop. Chromium's sandbox needs privileges most container
runtimes deny, so pass `--no-sandbox` (and `--disable-dev-shm-usage`) unless your
runtime allows it, in which case add a Chromium seccomp profile instead.

Chromium needs a large `/dev/shm`: keep `--shm-size=2g` (compose already sets it).

---

## Notes and limits

- **OpenCode is installed on first start, not built in.** It comes from
  `@opencode/cli` through mise into the home volume and is upgraded at every
  start (see [The agent tools](#the-agent-tools)); pin a version in
  `~/.config/mise/config.toml` to stop that.
  The component's `[env]` sets `OPENCODE_DISABLE_AUTOUPDATE=1` so OpenCode never
  self-updates in between.
- **Image size is ~3 GB.** Most of it is XFCE, Chromium and a compiler toolchain.
  A deployment without a desktop just leaves `desktop` out of
  `CLANKERPOD_COMPONENTS`; the packages stay in the image.
- **pitchfork's container mode is marked experimental** by its own docs. It has
  behaved correctly here — PID 1, reaping, ordered graceful shutdown — but that
  is the one component whose stability is self-declared as not guaranteed. The
  daemon definitions are plain TOML rendered by the entrypoint, so swapping in
  another supervisor is a contained change if you ever need to.
- **Single-tenant.** You work as `dev`, which has passwordless sudo — so anyone
  past the gate effectively has root in the container. Give each person their
  own container rather than sharing one.
- **Multi-arch.** Builds for `linux/amd64` and `linux/arm64`; all fetched
  binaries resolve per `TARGETARCH`.

### Building for both architectures

```bash
docker buildx build --platform linux/amd64,linux/arm64 -t your-registry/clankerpod:latest --push .
```

CI does this on native runners rather than under QEMU — `.github/workflows/docker.yml`
builds each architecture on its own runner (`ubuntu-latest` and `ubuntu-24.04-arm`),
pushes it to GHCR *by digest and untagged*, runs `scripts/smoke-test.sh` against
the pushed artifact, and only merges the digests into a tagged manifest list once
both pass. A failed test therefore can't leave a broken `:latest` behind. Pull
requests build and test without pushing, and a weekly run catches anything the
base image or the pinned tools have broken.

---

## How it fits together

```
                    ┌─── container (pitchfork = PID 1) ──────────────────────┐
   browser ──8080──►│ Caddy ──forward_auth──► oauth2-proxy ──► IdP           │
                    │   │                                                    │
                    │   ├─ /              ──► proxy :4097 ──► opencode :4096 │
                    │   ├─ /pitchfork     ──► pitchfork web  :4747           │
                    │   ├─ /~env/files    ──► dufs           :5000           │
                    │   ├─ /~env/terminal ──► ttyd :7681 ──► shell           │
                    │   ├─ /~env/desktop  ──► websockify :6080               │
                    │   │                     └─ x11vnc :5900 ──► Xvfb :1 ──► XFCE
                    │   ├─ /~env/         ──► index                          │
                    │   └─ /~env/healthz                                     │
                    │                                                        │
   ssh    ────22───►│ sshd ──► dev                                           │
                    └────────────────────────────────────────────────────────┘
```

That is `opencode,desktop,terminal,files`. Every service Caddy proxies to runs
as `dev`, in dev's own supervisor; Caddy and oauth2-proxy run as `gateway`, sshd
as root. Without a component at `/`, `/` goes to `PRIMARY_PORT` (default
3000) instead: `PRIMARY_COMMAND`, or whatever you run there. With
`desktop-selkies` in place of `desktop`, `selkies` on :6081 replaces websockify
and x11vnc and captures `Xvfb :1` directly. With `smb`, smbd listens on :445 for
SMB clients directly, not through Caddy.

`Xvfb :1` also backs headed Chromium, which is why a browser you drive shows
up on the desktop (over noVNC, or Selkies).

## Layout

```
Dockerfile                          image definition
docker-compose.yml                  ports, volumes, health check
.env.example                        every setting, annotated
docs/components.md                  the user-facing guide to components
rootfs/usr/local/bin/entrypoint.sh  validates config, renders the Caddyfile and
                                    the system daemons, then exec's PID 1
rootfs/usr/local/bin/clankerpod      operator helper
rootfs/opt/clankerpod/components/    the built-in components, one directory each
rootfs/opt/clankerpod/mise.d/        tools every environment gets
rootfs/opt/clankerpod/bin/clankerpod-components
                                    the reconciler: enabled set -> routes, index,
                                    environment, links; also `clankerpod component`
rootfs/opt/clankerpod/bin/provision  runs the startup scripts
rootfs/opt/clankerpod/bin/healthcheck, log-forward
                                    the HEALTHCHECK, and the forwarder behind
                                    `docker logs`
rootfs/opt/clankerpod/bin/run-*      one launcher per service, including the
                                    dev user's own nested supervisor
scripts/smoke-test.sh               end-to-end check of a running container
scripts/smoke-provision.sh          the startup script the smoke test is given
```

A component that is off is simply not in the enabled set: none of its daemons is
started, its route is not rendered, and the index does not list it, so disabling
one means it never starts rather than starting and idling. The system daemons the
entrypoint renders into `/opt/clankerpod/pitchfork/config.toml` follow the same
rule — `dbus` only with a desktop, `oauth2-proxy` only in an OAuth mode.
