#!/usr/bin/env bash
# End-to-end check of a running clankerpod container.
#
#   scripts/smoke-test.sh [base-url] [user:password]
#
# Defaults assume the basic-auth quick start on localhost:8080. With
# AUTH_MODE=google or github every gated route answers 302 to the sign-in page instead of
# 200, which this script reports as OK-redirected.
set -uo pipefail

BASE="${1:-http://localhost:8080}"
AUTH="${2:-dev:changeme}"
CONTAINER="${CONTAINER:-clankerpod}"
# What serves the desktop: novnc (the desktop component) or selkies (the
# desktop-selkies one). Read from the container below; set this to override.
SMOKE_DESKTOP_BACKEND="${SMOKE_DESKTOP_BACKEND:-}"

pass=0; fail=0; skipped=0
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; pass=$((pass+1)); }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$*"; fail=$((fail+1)); }
# A check this run could not make, with the reason. Counted and printed rather
# than dropped: a silently skipped section is indistinguishable from one that
# passed, which is what made the totals approximate.
skip() { printf '  \033[33m–\033[0m %s\n' "$*"; skipped=$((skipped+1)); }
head_() { printf '\n\033[1m%s\033[0m\n' "$*"; }

# assert/refute take the command as arguments, not as a string, so nothing is
# re-parsed and exactly one of ok/bad can run. `cmd && ok "..." || bad "..."`
# reads fine until the assertion is negative — there `&&` marks the *failure*,
# which is a trap for whoever edits it next. Use these wherever one sentence
# describes the desired state; keep an explicit if/else where the failure
# message has to carry a value the reader needs.
assert() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then ok "${what}"; else bad "${what}"; fi; }
refute() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then bad "${what}"; else ok "${what}"; fi; }

# Every section below is guarded by this rather than by an inline `command -v
# docker`, so "no container to look inside" is reported once, as skips.
have_container() { command -v docker >/dev/null && docker inspect "${CONTAINER}" >/dev/null 2>&1; }

code() { curl -s -o /dev/null --max-time 15 -w '%{http_code}' -u "${AUTH}" "$1"; }

# The image deliberately keeps PITCHFORK_* out of its environment so that an
# unprivileged shell gets its own supervisor. `docker exec` therefore inherits
# HOME=/home/dev, and root's pitchfork would resolve to the dev user's state
# directory and fail on permissions. Point it at the system supervisor, the way
# the clankerpod helper does.
sys_pitchfork() {
  docker exec \
    -e PITCHFORK_STATE_DIR=/var/lib/pitchfork \
    -e PITCHFORK_CONFIG_DIR=/opt/clankerpod/pitchfork \
    "${CONTAINER}" pitchfork "$@"
}

# AUTH_MODE=none is a legitimate deployment — behind tailscale serve, say —
# where an unauthenticated 200 is correct rather than a hole. Ask the container
# which mode it is in rather than guessing from the response.
auth_mode=""
if have_container; then
  auth_mode=$(docker exec "${CONTAINER}" sh -c \
    'sed -n "s/^AUTH_MODE=//p" /run/clankerpod/env' 2>/dev/null | tr -d "\r")
fi

# google and github are the same gate — an OAuth sign-in redirect — so the
# checks that need to reach a service with credentials of their own are
# skipped for both, not just for google.
oauth_gate=false
case "${auth_mode}" in google|github) oauth_gate=true ;; esac

# The reserved prefix and the paths under it are a contract the entrypoint
# publishes; read them rather than hardcoding, so this test fails for the right
# reason if one of them moves.
runtime_var() {
  docker exec "${CONTAINER}" sh -c "sed -n 's/^$1=//p' /run/clankerpod/env" 2>/dev/null | tr -d '\r'
}
ENV_PREFIX=""; TTYD_PATH=""; DESKTOP_PATH=""; DUFS_PATH=""; HEALTH_PATH=""; USER_WEB_PATH=""
COMPONENTS=""; PRIMARY_SUPERVISED=""; PRIMARY_PORT=""; PRIMARY_COMMAND_SET=""
COMPONENTS_KNOWN=false
if have_container; then
  COMPONENTS=$(runtime_var CLANKERPOD_COMPONENTS)
  COMPONENTS_KNOWN=true
  PRIMARY_SUPERVISED=$(runtime_var PRIMARY_SUPERVISED)
  PRIMARY_COMMAND_SET=$(runtime_var PRIMARY_COMMAND_SET)
  USER_WEB_ENABLE=$(runtime_var USER_WEB_ENABLE)
  PRIMARY_PORT=$(runtime_var PRIMARY_PORT)
  ENV_PREFIX=$(runtime_var ENV_PREFIX)
  TTYD_PATH=$(runtime_var TTYD_PATH)
  DESKTOP_PATH=$(runtime_var DESKTOP_PATH)
  DUFS_PATH=$(runtime_var DUFS_PATH)
  HEALTH_PATH=$(runtime_var HEALTH_PATH)
  USER_WEB_PATH=$(runtime_var USER_WEB_PATH)
fi
ENV_PREFIX="${ENV_PREFIX:-~env}"
TTYD_PATH="${TTYD_PATH:-${ENV_PREFIX}/terminal}"
DESKTOP_PATH="${DESKTOP_PATH:-${ENV_PREFIX}/desktop}"
DUFS_PATH="${DUFS_PATH:-${ENV_PREFIX}/files}"
HEALTH_PATH="${HEALTH_PATH:-${ENV_PREFIX}/healthz}"
USER_WEB_PATH="${USER_WEB_PATH:-pitchfork}"
USER_WEB_ENABLE="${USER_WEB_ENABLE:-true}"
PRIMARY_SUPERVISED="${PRIMARY_SUPERVISED:-false}"
PRIMARY_COMMAND_SET="${PRIMARY_COMMAND_SET:-false}"
PRIMARY_PORT="${PRIMARY_PORT:-3000}"
# Which built-in components the container runs. Without a container to ask,
# assume the defaults, which is what a plain `docker run` gets.
"${COMPONENTS_KNOWN}" || COMPONENTS="desktop,terminal,files"
has() { [[ ",${COMPONENTS}," == *",$1,"* ]]; }
OPENCODE=false; has opencode && OPENCODE=true
DESKTOP=false; { has desktop || has desktop-selkies; } && DESKTOP=true
# The opencode component's own proxy, in front of its server on 4096.
OPENCODE_PORT=4097
if [[ -z "${SMOKE_DESKTOP_BACKEND}" ]]; then
  if has desktop-selkies; then SMOKE_DESKTOP_BACKEND=selkies; else SMOKE_DESKTOP_BACKEND=novnc; fi
fi
if [[ "${SMOKE_DESKTOP_BACKEND}" == selkies ]]; then
  DESKTOP_PAGE=""; DESKTOP_WS="api/websockets"
else
  DESKTOP_PAGE="vnc.html"; DESKTOP_WS="websockify"
fi

head_ "Gateway routes"
c=$(curl -s -o /dev/null --max-time 15 -w '%{http_code}' "${BASE}/${HEALTH_PATH}")
[[ "$c" == 200 ]] && ok "/${HEALTH_PATH} open without auth (200)" \
                  || bad "/${HEALTH_PATH} returned $c"

c=$(curl -s -o /dev/null --max-time 15 -w '%{http_code}' "${BASE}/")
if [ "${auth_mode}" = none ]; then
  [[ "$c" == 200 ]] && ok "/ serves without credentials, as AUTH_MODE=none asks ($c)" \
                    || bad "/ returned $c with auth disabled — expected 200"
else
  case "$c" in
    401|302) ok "/ rejects unauthenticated requests ($c)" ;;
    *)       bad "/ returned $c without credentials — expected 401 or 302" ;;
  esac
fi

paths=(/ "/${ENV_PREFIX}/")
has terminal && paths+=("/${TTYD_PATH}/")
"${DESKTOP}" && paths+=("/${DESKTOP_PATH}/${DESKTOP_PAGE}")
for path in "${paths[@]}"; do
  c=$(code "${BASE}${path}")
  case "$c" in
    200) ok "${path} serves (200)" ;;
    302) ok "${path} redirects to sign-in (302)" ;;
    502) if [[ "${path}" == / && "${PRIMARY_SUPERVISED}" != true ]]; then
           ok "/ has no upstream yet and falls back to the index (502)"
         else
           bad "${path} returned $c"
         fi ;;
    *)   bad "${path} returned $c" ;;
  esac
done

head_ "Reserved prefix"
# The point of /${ENV_PREFIX}/: the environment answers for everything under it
# and for nothing above it, so whatever is at / owns its whole path space.

c=$(code "${BASE}/${ENV_PREFIX}/no-such-service")
case "$c" in
  404) ok "an unknown path under /${ENV_PREFIX}/ is answered here, not proxied (404)" ;;
  302) ok "an unknown path under /${ENV_PREFIX}/ hits the sign-in gate first (302)" ;;
  *)   bad "/${ENV_PREFIX}/no-such-service returned $c — it fell through to the primary service" ;;
esac

# Old squatted paths must now belong to whatever answers at /. Comparing bodies
# rather than status codes keeps this honest in every auth mode: under google
# both are the same 302, under basic both are the same app shell.
root_body=$(curl -s --max-time 15 -u "${AUTH}" "${BASE}/" | md5sum | cut -d' ' -f1)
# This compares against an app that answers every path alike, as the preset
# servers and the stand-in below do. A command the operator supplied decides its
# own paths, and a file server answering 404 for a path it lacks is correct.
if [ "${PRIMARY_SUPERVISED}" = true ] && [ "${OPENCODE}" != true ]; then
  skip "that old paths reach the primary service (a supplied command decides its own paths)"
else
  for path in /terminal /desktop /files /img/logo.png; do
    body=$(curl -s --max-time 15 -u "${AUTH}" "${BASE}${path}" | md5sum | cut -d' ' -f1)
    [[ "${body}" == "${root_body}" ]] \
      && ok "${path} reaches the primary service, no longer squatted" \
      || bad "${path} does not match / — something still owns it"
  done
fi

# The daemons UI cannot be nested (pitchfork validates its web path as one
# segment), so the prefix redirects to it instead. That redirect is the only
# reason /${ENV_PREFIX}/ is a complete index of the environment.
if [ "${USER_WEB_ENABLE}" = true ]; then
  if [ "${oauth_gate}" != true ]; then
    loc=$(curl -s -o /dev/null --max-time 15 -u "${AUTH}" -w '%{redirect_url}' \
          "${BASE}/${ENV_PREFIX}/daemons")
    [[ "${loc}" == *"/${USER_WEB_PATH}" ]] \
      && ok "/${ENV_PREFIX}/daemons redirects to /${USER_WEB_PATH}" \
      || bad "/${ENV_PREFIX}/daemons redirected to '${loc}', expected /${USER_WEB_PATH}"
  else
    skip "the /${ENV_PREFIX}/daemons redirect (the OAuth gate redirects to sign-in first)"
  fi
fi

# /img/logo.png is hardcoded absolute in pitchfork's bundle. It is scoped by
# Referer so it cannot shadow the same path in a user's own app — the loop above
# proves the fallthrough, this proves the UI still gets its logo.
if [ "${USER_WEB_ENABLE}" = true ]; then
  if [ "${oauth_gate}" != true ]; then
    ctype=$(curl -s -o /dev/null --max-time 15 -u "${AUTH}" -w '%{content_type}' \
            -H "Referer: ${BASE}/${USER_WEB_PATH}" "${BASE}/img/logo.png")
    [[ "${ctype}" == image/* ]] \
      && ok "/img/logo.png serves pitchfork's logo when the daemons UI asks (${ctype})" \
      || bad "/img/logo.png returned ${ctype:-nothing} for the daemons UI"
  else
    skip "the daemons UI logo (the OAuth gate answers before pitchfork does)"
  fi
fi

if [ "${auth_mode}" != none ]; then
  c=$(curl -s -o /dev/null --max-time 15 -w '%{http_code}' "${BASE}/${ENV_PREFIX}/")
  [[ "$c" == 401 || "$c" == 302 ]] \
    && ok "the environment index is behind the gateway auth ($c)" \
    || bad "/${ENV_PREFIX}/ answered $c without credentials"
else
  skip "that the environment index is gated (AUTH_MODE=none asks for no gate)"
fi

head_ "Primary service at /"
if have_container; then
  # A preset's server may have its own login. The preset adds it in front of that
  # server, so the gateway is plain: nothing in its config may add an
  # Authorization header on the way to whatever answers at /, or a command the
  # operator supplied would be handed a credential meant for something else.
  inj=$(docker exec "${CONTAINER}" grep -c 'header_up Authorization' /etc/caddy/Caddyfile 2>/dev/null | head -1)
  [[ "${inj:-0}" -eq 0 ]] \
    && ok "the gateway adds no Authorization header on the way to /" \
    || bad "${inj} Authorization header_up line(s) in the gateway config would leak a credential into another app"

  if [ "${OPENCODE}" = true ]; then
    # ...and the component's own proxy does the injecting, in front of a server
    # that on its own refuses an anonymous request.
    pc=$(docker exec "${CONTAINER}" curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:${OPENCODE_PORT}/api/session" 2>/dev/null)
    sc=$(docker exec "${CONTAINER}" curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:4096/api/session" 2>/dev/null)
    [[ "${pc}" == 200 && "${sc}" == 401 ]] \
      && ok "the opencode component's proxy on ${OPENCODE_PORT} adds the login its server on 4096 insists on (${pc} vs ${sc})" \
      || bad "the proxy answered ${pc:-nothing}, the server answered ${sc:-nothing}; expected 200 and 401"
  fi

  # The healthcheck has to follow the configuration: an unconditional probe of
  # the primary port marks a container with nothing supervised unhealthy forever.
  assert "the healthcheck passes with PRIMARY_SUPERVISED=${PRIMARY_SUPERVISED}" \
    docker exec "${CONTAINER}" /opt/clankerpod/bin/healthcheck
else
  skip "credential injection at / and the healthcheck (no container to look inside)"
fi

# A primary the operator supplied with PRIMARY_COMMAND: it must be the thing that
# answers at /, with the whole path space, and be handed the port it is meant to
# listen on. CI passes SMOKE_PRIMARY_EXPECT, text its command is known to serve.
if have_container && [ "${PRIMARY_SUPERVISED}" = true ] && [ "${OPENCODE}" != true ]; then
  expect=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "${CONTAINER}" 2>/dev/null \
    | sed -n 's/^SMOKE_PRIMARY_EXPECT=//p' | head -1 | tr -d '\r')
  if [ "${oauth_gate}" = true ]; then
    skip "the supplied primary at / (the OAuth gate answers before it does)"
  elif [ -n "${expect}" ]; then
    body=$(curl -s --max-time 15 -u "${AUTH}" "${BASE}/")
    grep -q -- "${expect}" <<<"${body}" \
      && ok "the command given as PRIMARY_COMMAND answers at /" \
      || bad "/ did not serve what PRIMARY_COMMAND should (wanted '${expect}'): ${body:0:80}"
    c=$(curl -s -o /dev/null --max-time 15 -w '%{http_code}' -u "${AUTH}" "${BASE}/${ENV_PREFIX}/")
    [[ "$c" == 200 ]] && ok "the reserved prefix is still the environment's, not the command's ($c)" \
                      || bad "/${ENV_PREFIX}/ returned $c with a supplied primary"
  else
    skip "the supplied primary at / (pass SMOKE_PRIMARY_EXPECT to the container to check it)"
  fi
fi

# Behind an OAuth gate every one of these bounces to sign-in before it can reach a
# service, so they would be testing the gate rather than the routing.
if [ "${PRIMARY_SUPERVISED}" != true ] && [ "${oauth_gate}" = true ]; then
  skip "the primary service at / (the OAuth gate answers before it does)"
fi
if [ "${PRIMARY_SUPERVISED}" != true ] && [ "${oauth_gate}" != true ]; then
  # Nothing is listening on PRIMARY_PORT yet, so / should explain itself rather
  # than show a bare 502. Caddy keeps the error status, which is honest — the
  # body is what matters here.
  body=$(curl -s --max-time 15 -u "${AUTH}" "${BASE}/")
  grep -q 'proxies to port' <<<"${body}" \
    && ok "/ falls back to the environment index while nothing is on ${PRIMARY_PORT}" \
    || bad "/ did not fall back to the index: ${body:0:80}"

  if have_container; then
    # And a real server on that port takes / over, without touching the prefix.
    docker exec -u dev "${CONTAINER}" sh -c 'cat > /tmp/smoke-primary.py <<PY
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        b=b"SMOKE-PRIMARY "+self.path.encode()
        self.send_response(200); self.send_header("Content-Length",str(len(b)))
        self.end_headers(); self.wfile.write(b)
    def log_message(self,*a): pass
http.server.HTTPServer(("127.0.0.1",'"${PRIMARY_PORT}"'),H).serve_forever()
PY' 2>/dev/null
    docker exec -u dev -d "${CONTAINER}" python3 /tmp/smoke-primary.py 2>/dev/null
    for _ in $(seq 1 15); do
      curl -s --max-time 5 -u "${AUTH}" "${BASE}/" | grep -q SMOKE-PRIMARY && break
      sleep 1
    done

    grep -q 'SMOKE-PRIMARY /' <<<"$(curl -s --max-time 15 -u "${AUTH}" "${BASE}/")" \
      && ok "a server on ${PRIMARY_PORT} takes over /" \
      || bad "a server on ${PRIMARY_PORT} did not take over /"

    grep -q 'SMOKE-PRIMARY /deep/app/route' <<<"$(curl -s --max-time 15 -u "${AUTH}" "${BASE}/deep/app/route")" \
      && ok "it owns the whole path space below /" \
      || bad "a nested app route did not reach the primary service"

    # The point of the reserved prefix: an app at / cannot take it.
    grep -q 'clankerpod' <<<"$(curl -s --max-time 15 -u "${AUTH}" "${BASE}/${ENV_PREFIX}/")" \
      && ok "/${ENV_PREFIX}/ still belongs to the environment with an app at /" \
      || bad "/${ENV_PREFIX}/ was captured by the primary service"

    docker exec "${CONTAINER}" sh -c 'pkill -f "[s]moke-primary.py"; rm -f /tmp/smoke-primary.py' 2>/dev/null || true

    # /${USER_WEB_PATH} is reserved only while the daemons dashboard is actually
    # rendered. With it off that path is the primary service's like any other,
    # so it has to fall back the same way instead of showing a bare 502.
    if [ "${USER_WEB_ENABLE}" != true ]; then
      grep -q 'proxies to port' <<<"$(curl -s --max-time 15 -u "${AUTH}" "${BASE}/${USER_WEB_PATH}")" \
        && ok "/${USER_WEB_PATH} falls back like any primary path while the dashboard is off" \
        || bad "/${USER_WEB_PATH} is still excluded from the fallback though nothing routes it"
    fi
  fi
fi

# The browser terminal is a login shell whatever else is configured. Read from
# the running process rather than over HTTP, so it holds in every auth mode.
if have_container; then
  ttyd_args=$(docker exec "${CONTAINER}" pgrep -a -x ttyd 2>/dev/null | tr -d '\r')
  [[ "${ttyd_args}" == *"/opt/clankerpod/bin/terminal" ]] \
    && ok "the browser terminal runs a login shell" \
    || bad "ttyd is not running the terminal wrapper: ${ttyd_args:-no ttyd process}"
else
  skip "what the browser terminal runs (no container to look inside)"
fi

head_ "Published configuration"
# Everything downstream of /run/clankerpod/env compares against literal true or
# false: the healthcheck, the `clankerpod` helper, this suite. The entrypoint
# accepts 1/yes/on/enabled as well, so publishing the raw value desynchronises
# every reader from what it actually decided — a flag of 1 starts the
# server and injects its credential while a reader concludes it is off and
# stops probing it.
if have_container; then
  noncanon=$(docker exec "${CONTAINER}" sh -c \
    "grep -E '^[A-Z_]+_ENABLE=' /run/clankerpod/env | grep -vE '=(true|false)$'" 2>/dev/null || true)
  [[ -z "${noncanon}" ]] \
    && ok "every published *_ENABLE flag is a literal true or false" \
    || bad "non-canonical flags would desync the healthcheck and helper: ${noncanon//$'\n'/, }"
else
  skip "the published configuration (no container to look inside)"
fi

# An oversized *_FILE variable used to take the container out entirely: the
# entrypoint exported the whole file, which pushed one variable past the
# kernel's per-string limit and made every later exec fail with "Argument list
# too long" — pointing at whichever command ran next rather than at the
# variable. Only asserted when the caller actually passed one, so a plain local
# run skips it; CI sets it on the OpenCode-off container, which costs nothing
# extra. Reaching this point at all means the container came up.
#
# Both greps read from a variable rather than a pipe on purpose: this script
# runs under `set -o pipefail`, and `grep -q` exits at the first match, so
# `docker logs | grep -q` SIGPIPEs the producer and the pipeline reports
# failure even when the pattern matched.
if have_container; then
  cfg_env=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "${CONTAINER}" 2>/dev/null || true)
  if grep -q '^SMOKE_OVERSIZE_FILE=' <<<"${cfg_env}"; then
    container_logs=$(docker logs "${CONTAINER}" 2>&1 || true)
    grep -q 'over the .*-byte limit for a file secret' <<<"${container_logs}" \
      && ok "an oversized *_FILE is refused by name instead of bricking the container" \
      || bad "no size-limit warning for SMOKE_OVERSIZE_FILE — the guard did not run"
  else
    skip "the oversized *_FILE guard (pass SMOKE_OVERSIZE_FILE to the container to check it)"
  fi
else
  skip "the oversized *_FILE guard (no container to look inside)"
fi

head_ "Readiness probes"
# A ready_http that never passes is invisible for one probe window and then
# restarts the daemon forever. Moving /healthz under the reserved prefix broke
# exactly this once already, so check every probe on its own terms: the URL the
# supervisor will actually fetch, with no credentials, since it has none.
if have_container; then
  probes=$(docker exec "${CONTAINER}" sh -c \
    "grep -o 'ready_http = { url = \"[^\"]*\"' /opt/clankerpod/pitchfork/config.toml \
     | sed 's/.*url = \"//; s/\"$//'" 2>/dev/null | tr -d '\r')
  if [[ -z "${probes}" ]]; then
    bad "no ready_http probes found in the generated config — did the format change?"
  else
    while read -r url; do
      [[ -n "${url}" ]] || continue
      c=$(docker exec "${CONTAINER}" curl -s -o /dev/null --max-time 10 -w '%{http_code}' "${url}")
      [[ "$c" == 200 ]] \
        && ok "readiness probe ${url} passes unauthenticated (200)" \
        || bad "readiness probe ${url} answered $c — that daemon will restart-loop"
    done <<<"${probes}"
  fi

  # And prove it stayed up: a daemon caught in the loop shows as errored or
  # flips back to running a moment later.
  state=$(docker exec -e PITCHFORK_STATE_DIR=/var/lib/pitchfork \
            -e PITCHFORK_CONFIG_DIR=/opt/clankerpod/pitchfork \
            "${CONTAINER}" pitchfork list 2>/dev/null | grep -E '^global/caddy' || true)
  grep -q running <<<"${state}" \
    && ok "caddy is running, not cycling (${state//  */})" \
    || bad "caddy is not running: ${state:-not listed}"
else
  skip "the daemons' readiness probes (no container to look inside)"
fi

head_ "Desktop websocket (browser path)"
# --http1.1 matters over TLS: curl would otherwise negotiate HTTP/2, where
# `Connection: Upgrade` is not a thing, and the request would arrive upstream as
# a plain GET and 404. Browsers open wss:// over HTTP/1.1, which is what this
# imitates.
if [ "${oauth_gate}" != true ]; then
  c=$(curl -s -o /dev/null --max-time 6 --http1.1 -w '%{http_code}' -u "${AUTH}" \
        -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
        -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' \
        "${BASE}/${DESKTOP_PATH}/${DESKTOP_WS}")
  [[ "$c" == 101 ]] && ok "${DESKTOP_WS} upgrade (101 Switching Protocols)" \
                    || bad "${DESKTOP_WS} upgrade returned $c"
else
  skip "the websockify upgrade (the OAuth gate answers before websockify does)"
fi

if have_container; then
  head_ "Inside the container (${CONTAINER})"

  p1=$(docker exec "${CONTAINER}" ps -p 1 -o args= 2>/dev/null)
  [[ "$p1" == *pitchfork* ]] && ok "pitchfork is PID 1 (${p1})" \
                             || bad "PID 1 is not pitchfork: ${p1}"

  daemons=$(sys_pitchfork list 2>/dev/null || true)
  if [[ -z "${daemons}" ]]; then
    bad "could not list the system daemons at all"
  else
    down=$(grep -vc running <<<"${daemons}")
    [[ "$down" == 0 ]] && ok "all $(grep -c . <<<"${daemons}") system daemons are running" \
                       || { bad "$down daemon(s) not running"; printf '%s\n' "${daemons}"; }
  fi

  geom=$(docker exec "${CONTAINER}" bash -lc 'xdpyinfo -display :1 2>/dev/null | grep -m1 dimensions')
  [[ -n "$geom" ]] && ok "X display up (${geom## })" || bad "no X display on :1"

  # Several viewers must be able to share the desktop at once.
  if [[ "${SMOKE_DESKTOP_BACKEND}" == selkies ]]; then
    skip "4 simultaneous VNC clients (Selkies has one read-write page and view-only links)"
  elif docker exec "${CONTAINER}" python3 - <<'PY'; then
import socket, sys, threading, time
res = {}
def c(n):
    try:
        s = socket.create_connection(("127.0.0.1", 5900), timeout=10)
        assert s.recv(12).startswith(b"RFB ")
        s.sendall(b"RFB 003.008\n")
        t = s.recv(s.recv(1)[0])
        assert 1 in t
        s.sendall(b"\x01")
        assert s.recv(4) == b"\x00\x00\x00\x00"
        s.sendall(b"\x01")                    # ClientInit, shared
        assert len(s.recv(24)) == 24
        res[n] = True
        time.sleep(4)
        s.close()
    except Exception:
        res[n] = False
ts = [threading.Thread(target=c, args=(i,)) for i in range(4)]
for t in ts: t.start(); time.sleep(0.3)
time.sleep(2)
sys.exit(0 if sum(res.values()) == 4 else 1)
PY
    ok "4 simultaneous VNC clients accepted"
  else
    bad "VNC does not accept concurrent clients"
  fi

  head_ "Users and privileges"

  desktop_user=$(docker exec "${CONTAINER}" ps -eo user=,args= | awk '/xfce4-session/ {print $1; exit}')
  [[ "${desktop_user:-}" == "dev" ]] && ok "desktop session runs as dev, not root" \
                                     || bad "desktop session user is '${desktop_user:-none}'"

  caddy_user=$(docker exec "${CONTAINER}" ps -eo user=,args= | awk '/caddy run/ {print $1; exit}')
  [[ "${caddy_user:-}" == "gateway" ]] && ok "caddy runs as the unprivileged gateway user" \
                                       || bad "caddy runs as '${caddy_user:-none}'"

  assert "dev has passwordless sudo" \
    docker exec -u dev "${CONTAINER}" sudo -n true

  refute "gateway has no sudo" \
    docker exec -u gateway "${CONTAINER}" sudo -n true

  head_ "Nested user supervisor"

  sup=$(docker exec "${CONTAINER}" ps -eo user=,args= | grep -c 'supervisor run')
  [[ "$sup" -ge 2 ]] && ok "two supervisors: system (root) and user (dev)" \
                     || bad "expected 2 supervisors, found ${sup}"

  # The dev supervisor must be reachable as dev, and must not expose system daemons.
  if docker exec -u dev "${CONTAINER}" bash -lc 'pitchfork list >/dev/null 2>&1'; then
    ok "dev can reach their own supervisor"
  else
    bad "dev cannot reach their own supervisor"
  fi

  isolation=$(docker exec -u dev "${CONTAINER}" bash -lc 'pitchfork stop caddy 2>&1' || true)
  if grep -q "not found" <<<"${isolation}"; then
    ok "dev's supervisor cannot see system daemons"
  else
    bad "dev's supervisor can reach system daemons: ${isolation}"
  fi

  # Runtime state must not live on the home volume: a state file describing a
  # previous container's PIDs stops the supervisor starting at all.
  usd=$(docker exec -u dev "${CONTAINER}" bash -lc 'echo "$PITCHFORK_STATE_DIR"' 2>/dev/null | tr -d '\r')
  case "${usd}" in
    /home/*) bad "the user supervisor keeps runtime state on the home volume (${usd})" ;;
    "")      bad "PITCHFORK_STATE_DIR is unset for dev" ;;
    *)       ok "user supervisor state is outside the home volume (${usd})" ;;
  esac

  assert "/tmp/fslock is shared, so any user can run a supervisor" \
    docker exec "${CONTAINER}" test -w /tmp/fslock

  # The primary service belongs to the user, not to root. Checked against a
  # listing we know is real, so an error cannot masquerade as absence.
  sys_daemons=$(sys_pitchfork list 2>/dev/null || true)
  if [[ -z "${sys_daemons}" ]]; then
    bad "could not read the root supervisor's daemons"
  elif grep -qE "(^|[^-])primary( |$)" <<<"${sys_daemons}"; then
    bad "the primary service is a system daemon"
  else
    ok "the primary service is not in the root supervisor"
  fi

  # What serves /, when the container supervises it: the opencode component's
  # server, or PRIMARY_COMMAND's `primary` daemon. Found by a process that is the
  # same however it was started (the opencode Caddy is not traceable: its file
  # capabilities make it non-dumpable).
  user_daemons=$(docker exec -u dev "${CONTAINER}" bash -lc 'pitchfork list' 2>/dev/null || true)
  if [ "${OPENCODE}" = true ]; then
    root_daemon="clankerpod-opencode/server"; root_proc="[o]pencode(\.exe)? serve --service"
  else
    root_daemon="primary"; root_proc="^sh -c /opt/clankerpod/bin/run-primary"
  fi
  if [ "${PRIMARY_SUPERVISED}" = true ]; then
    grep -qE "${root_daemon} +running" <<<"${user_daemons}" \
      && ok "what serves / (${root_daemon}) runs in the dev user's own supervisor" \
      || bad "${root_daemon} is not running under dev: ${user_daemons:-none}"

    # ...and its parent really is that supervisor, not PID 1.
    parent=$(docker exec -u dev "${CONTAINER}" bash -c '
      pid=$(pgrep -f "$1" | head -1)
      while [ -n "$pid" ] && [ "$pid" != 1 ]; do
        args=$(ps -o args= -p "$pid")
        case "$args" in *"supervisor run"*) echo "$args"; exit 0 ;; esac
        pid=$(ps -o ppid= -p "$pid" | tr -d " ")
      done' sh "${root_proc}" 2>/dev/null || true)
    case "${parent}" in
      *--container*) bad "the primary service hangs off the root supervisor (${parent})" ;;
      *supervisor\ run*) ok "the primary service's supervisor is the unprivileged one" ;;
      *) bad "could not trace the primary service to a supervisor: ${parent:-none}" ;;
    esac
  fi
  if [ "${PRIMARY_COMMAND_SET}" != true ]; then
    if grep -qE "(^|/)primary " <<<"${user_daemons}"; then
      bad "a primary daemon is defined though there is no PRIMARY_COMMAND: ${user_daemons}"
    else
      ok "no primary daemon is defined without a PRIMARY_COMMAND"
    fi
  fi


  head_ "X display access"

  # The gateway account fronts the internet; if it can drive the display it can
  # type into the dev user's terminal and inherit their sudo.
  gw=$(docker exec -u gateway "${CONTAINER}" sh -c 'xdpyinfo -display :1 2>&1' || true)
  grep -qiE "authorization required|unable to open display" <<<"${gw}" \
    && ok "the gateway account cannot reach the display" \
    || bad "gateway reached the X display: ${gw:0:60}"

  dv=$(docker exec -u dev "${CONTAINER}" sh -c 'unset XAUTHORITY; xdpyinfo -display :1 2>&1' || true)
  grep -q "name of display" <<<"${dv}" \
    && ok "dev reaches it with no XAUTHORITY set (cookie is in \$HOME)" \
    || bad "dev cannot reach the display: ${dv:0:60}"

  docker exec -u dev "${CONTAINER}" bash -lc 'clankerpod x-cookie' 2>/dev/null | grep -q MIT-MAGIC-COOKIE \
    && ok "the cookie can be read out for a forwarded display" \
    || bad "clankerpod x-cookie produced no cookie"

  # The dev user touches a project pitchfork.toml first (taking ownership of its
  # lockfile in /tmp/fslock); root's `clankerpod status` must not trip over it.
  docker exec -u dev "${CONTAINER}" bash -lc '
    d=$(mktemp -d); : > "$d/pitchfork.toml"; cd "$d"
    pitchfork list >/dev/null 2>&1
    out=$(clankerpod status 2>&1); rc=$?
    rm -rf "$d"
    [ $rc -eq 0 ] && ! grep -q "fslock" <<<"$out"' \
    && ok "clankerpod status works from a directory with the dev user's pitchfork.toml" \
    || bad "clankerpod status fails in a directory with a dev-owned pitchfork.toml"

  head_ "Credentials"

  if [ "${PRIMARY_SUPERVISED}" != true ]; then
    skip "gateway credentials in the agent's process (no primary service to inspect)"
  fi
  if [ "${PRIMARY_SUPERVISED}" = true ]; then

  # A secret passed with -e stays in the container config, but it must not
  # reach the daemons — the primary service runs code the agent was asked to run.
  # Read from the shell pitchfork starts for it, which every primary inherits its
  # environment from.
  leak=$(docker exec -u dev "${CONTAINER}" sh -c '
    p=$(pgrep -f "$1" | head -1)
    if [ -z "$p" ]; then echo no-process; exit 0; fi
    tr "\0" "\n" < /proc/$p/environ |
      grep -cE "^(GOOGLE_CLIENT_SECRET|GITHUB_CLIENT_SECRET|GATEWAY_PASSWORD|OAUTH2_PROXY_COOKIE_SECRET|SMB_PASSWORD)=" || true
  ' sh "${root_proc}" 2>/dev/null || true)
  case "${leak}" in
    0)  ok "gateway credentials are absent from the primary service's environment" ;;
    no-process) bad "no primary daemon process to inspect, so nothing was checked" ;;
    "") bad "could not read the primary service's environment" ;;
    *)  bad "${leak} gateway credential(s) visible to the agent's own process" ;;
  esac
  fi

  head_ "Persistence"

  # Tools the agent declares must outlive the container, so the declarations
  # have to sit in the home directory rather than the image.
  mcd=$(docker exec -u dev "${CONTAINER}" bash -lc 'echo "$MISE_CONFIG_DIR"' 2>/dev/null | tr -d '\r')
  case "${mcd}" in
    /home/dev/*) ok "mise declarations go to the home directory (${mcd})" ;;
    *)           bad "MISE_CONFIG_DIR is '${mcd:-unset}', so 'mise use -g' would not persist" ;;
  esac

  # Debian's ~/.profile puts ~/.local/bin on PATH only if it already exists, so
  # it has to be there from the first start, or a tool installed into it needs a
  # fresh login before it can be found.
  lpath=$(docker exec -u dev "${CONTAINER}" bash -lc 'echo ":$PATH:"' 2>/dev/null | tr -d '\r')
  [[ "${lpath}" == *":/home/dev/.local/bin:"* ]] \
    && ok "~/.local/bin is on a login shell's PATH from the first start" \
    || bad "~/.local/bin is not on a login shell's PATH, so a tool installed there needs a re-login"

  # ...while the image keeps owning its own toolchain, so updates land.
  assert "the image still declares its own toolchain in /etc/mise" \
    docker exec "${CONTAINER}" grep -q node /etc/mise/config.toml

  head_ "Toolchain"

  locked=$(docker exec "${CONTAINER}" python3 -c '
import tomllib
with open("/etc/mise/mise.lock", "rb") as fh:
    print(tomllib.load(fh)["tools"]["node"][0]["version"])' 2>/dev/null || true)
  running=$(docker exec -u dev "${CONTAINER}" bash -lc 'node --version' 2>/dev/null | tr -d 'v\r')
  if [[ -z "${locked}" ]]; then
    bad "no /etc/mise/mise.lock, so the build is not pinned or checksum-verified"
  elif [[ "${locked}" == "${running}" ]]; then
    ok "node matches the lockfile (${running})"
  else
    bad "node is ${running:-unknown} but the lockfile says ${locked}"
  fi

  # Shims are the whole mechanism, so they have to be on PATH with or without a
  # prompt -- and the hook must be gone, or an interactive shell would resolve
  # tools by a second, different route.
  ishim=$(docker exec -u dev "${CONTAINER}" bash -ic 'command -v node' 2>/dev/null | tr -d '\r')
  nshim=$(docker exec -u dev "${CONTAINER}" bash -c 'command -v node' 2>/dev/null | tr -d '\r')
  [[ "${ishim}" == */shims/node && "${ishim}" == "${nshim}" ]] \
    && ok "interactive and non-interactive shells both resolve tools by shim" \
    || bad "node resolves to '${ishim:-unset}' interactively, '${nshim:-unset}' otherwise"
  act=$(docker exec -u dev "${CONTAINER}" bash -ic 'echo "${MISE_SHELL:-no}"' 2>/dev/null | tr -d '\r')
  [[ "${act}" == no ]] && ok "no chpwd hook: mise is in shims mode everywhere" \
                       || bad "an interactive shell hook-activated mise: '${act}'"

  # A shim carries the enclosing mise.toml's [env] into the process it starts --
  # that is what a prompt-less caller gets instead of the hook -- but only once
  # the config is trusted, so an untrusted repo cannot inject anything.
  docker exec -u dev "${CONTAINER}" bash -c '
    mkdir -p /tmp/untrusted && printf "[env]\nSMOKE_INJECTED = \"yes\"\n" > /tmp/untrusted/mise.toml' 2>/dev/null
  inj=$(docker exec -u dev -w /tmp/untrusted "${CONTAINER}" bash -c \
    'node -e "console.log(process.env.SMOKE_INJECTED || \"no\")" 2>/dev/null || echo no' | tr -d '\r')
  trusted=$(docker exec -u dev -w /tmp/untrusted "${CONTAINER}" bash -c \
    'mise trust >/dev/null 2>&1; node -e "console.log(process.env.SMOKE_INJECTED || \"no\")" 2>/dev/null || echo no' | tr -d '\r')
  if [[ "${inj}" == no && "${trusted}" == yes ]]; then
    ok "a shim applies mise.toml [env], and only once the config is trusted"
  elif [[ "${inj}" != no ]]; then
    bad "untrusted mise.toml injected env through a shim: '${inj}'"
  else
    bad "a trusted mise.toml did not reach a shim-run process: '${trusted}'"
  fi

  head_ "SSH host keys"

  keydir=$(docker exec "${CONTAINER}" sh -c 'ls /var/lib/clankerpod/ssh/ 2>/dev/null | tr "\n" " "' || true)
  grep -q "ssh_host_ed25519_key" <<<"${keydir}" \
    && ok "host keys live in the state directory, not the image" \
    || bad "no host keys in /var/lib/clankerpod/ssh: ${keydir:-none}"

  refute "/etc/ssh has no baked-in host keys" \
    docker exec "${CONTAINER}" sh -c 'ls /etc/ssh/ssh_host_*'

  # C.UTF-8 is the only locale in the image, so a forwarded en_US.UTF-8 would
  # make every shell an SSH session starts warn about setlocale. The pair below
  # is what keeps that quiet: nothing locale-shaped is accepted from the client,
  # and PAM hands each session the locale that does exist.
  # The effective config, not just our drop-in: Debian's own sshd_config
  # carries an AcceptEnv of its own, and the lines add up.
  refute "sshd accepts no locale variables from the client" \
    sh -c "docker exec ${CONTAINER} sshd -T | grep -E '^acceptenv .*(lang|lc_)'"

  assert "sshd still accepts TERM from the client" \
    sh -c "docker exec ${CONTAINER} sshd -T | grep -qiE '^acceptenv term$'"

  assert "PAM gives every session the locale the image has" \
    docker exec "${CONTAINER}" grep -q '^LANG=C.UTF-8' /etc/environment

  head_ "File manager"

  grep -qE "clankerpod-files/dufs +running" <<<"${user_daemons}" \
    && ok "dufs runs in the dev user's supervisor" \
    || bad "dufs is not running under dev: ${user_daemons:-none}"

  c=$(code "${BASE}/${DUFS_PATH}/")
  case "$c" in
    200) ok "/${DUFS_PATH}/ lists the workspace (200)" ;;
    302) ok "/${DUFS_PATH}/ redirects to sign-in (302)" ;;
    *)   bad "/${DUFS_PATH}/ returned $c" ;;
  esac

  if [ "${auth_mode}" != none ]; then
    c=$(curl -s -o /dev/null --max-time 15 -w '%{http_code}' "${BASE}/${DUFS_PATH}/")
    [[ "$c" == 401 || "$c" == 302 ]] && ok "the file manager is behind the gateway auth ($c)" \
                                     || bad "/${DUFS_PATH}/ answered $c without credentials"
  else
    skip "that the file manager is gated (AUTH_MODE=none asks for no gate)"
  fi

  # Upload and delete are the point of it; check the file really lands as dev.
  if [ "${oauth_gate}" = true ]; then
    skip "the upload/delete round trip (the OAuth gate answers before dufs does)"
  fi
  if [ "${oauth_gate}" != true ]; then
  probe="smoke-upload-$$.txt"
  put=$(curl -s -o /dev/null --max-time 20 -w '%{http_code}' -u "${AUTH}" \
        --data-binary 'smoke' -X PUT "${BASE}/${DUFS_PATH}/${probe}")
  owner=$(docker exec "${CONTAINER}" stat -c '%U' "/workspace/${probe}" 2>/dev/null || echo none)
  del=$(curl -s -o /dev/null --max-time 20 -w '%{http_code}' -u "${AUTH}" -X DELETE "${BASE}/${DUFS_PATH}/${probe}")
  docker exec "${CONTAINER}" rm -f "/workspace/${probe}" 2>/dev/null || true
  if [[ "${put}" =~ ^20 ]] && [[ "${owner}" == dev ]] && [[ "${del}" =~ ^2 ]]; then
    ok "upload and delete work, and files are written as dev"
  else
    bad "file round trip failed (PUT ${put}, owner ${owner}, DELETE ${del})"
  fi
  fi

  # --allow-all, so a symlink in the workspace is followed.
  if [ "${oauth_gate}" = true ]; then
    skip "the symlink and index.html checks (the OAuth gate answers before dufs does)"
  else
    docker exec -u dev "${CONTAINER}" sh -c 'ln -sfn /etc /workspace/smoke-link' 2>/dev/null || true
    link=$(code "${BASE}/${DUFS_PATH}/smoke-link/passwd")
    docker exec -u dev "${CONTAINER}" rm -f /workspace/smoke-link 2>/dev/null || true
    [[ "${link}" == 200 ]] \
      && ok "a symlink in the workspace is followed (${link})" \
      || bad "a symlink was not followed: ${link}"

    # --render-try-index: a directory with an index.html serves it, not a listing.
    # A name of its own, created with mkdir (no -p) so an existing directory is
    # never written to, and removed with rm -f/rmdir so only what we made goes.
    site="smoke-site-$$"
    docker exec -u dev "${CONTAINER}" sh -c \
      "mkdir /workspace/${site} && echo smoke-index-page > /workspace/${site}/index.html" 2>/dev/null || true
    idx=$(curl -s --max-time 15 -u "${AUTH}" "${BASE}/${DUFS_PATH}/${site}/")
    docker exec -u dev "${CONTAINER}" sh -c \
      "rm -f /workspace/${site}/index.html; rmdir /workspace/${site}" 2>/dev/null || true
    grep -q smoke-index-page <<<"${idx}" \
      && ok "a directory's index.html is served in place of its listing" \
      || bad "index.html was not rendered for a directory"
  fi

  head_ "pitchfork web UI"
  if [ "${USER_WEB_ENABLE}" != true ]; then
    c=$(code "${BASE}/${USER_WEB_PATH}")
    # Not routed, so the path is the primary service's — 200/502 both mean it
    # fell through, which is the point. It must not be serving a dashboard.
    if grep -q 'pitchfork' <<<"$(curl -s --max-time 15 -u "${AUTH}" "${BASE}/${USER_WEB_PATH}")"; then
      bad "/${USER_WEB_PATH} still serves a dashboard though USER_WEB_ENABLE=false"
    else
      ok "/${USER_WEB_PATH} is not routed while the dashboard is off ($c)"
    fi
  else
  c=$(code "${BASE}/${USER_WEB_PATH}")
  case "$c" in
    200) ok "/${USER_WEB_PATH} serves the daemon dashboard (200)" ;;
    302) ok "/${USER_WEB_PATH} redirects to sign-in (302)" ;;
    *)   bad "/${USER_WEB_PATH} returned $c" ;;
  esac
  # The Referer is load-bearing: without it this path belongs to whatever is at
  # /, which answers 200 for anything and would make this pass for free.
  c=$(curl -s -o /dev/null --max-time 15 -u "${AUTH}" -w '%{http_code}' \
      -H "Referer: ${BASE}/${USER_WEB_PATH}" "${BASE}/img/logo.png")
  [[ "$c" == 200 || "$c" == 302 ]] && ok "its logo resolves through the gateway ($c)" \
                                   || bad "logo returned $c"
  if [ "${auth_mode}" != none ]; then
    c=$(curl -s -o /dev/null --max-time 15 -w '%{http_code}' "${BASE}/${USER_WEB_PATH}")
    [[ "$c" == 401 || "$c" == 302 ]] && ok "the dashboard is behind the gateway auth ($c)" \
                                     || bad "/${USER_WEB_PATH} answered $c without credentials"
  else
    skip "that the dashboard is gated (AUTH_MODE=none asks for no gate)"
  fi
  fi

  head_ "agent-browser"

  cfg=$(docker exec -u dev "${CONTAINER}" cat /home/dev/.agent-browser/config.json 2>/dev/null)
  grep -q '"headed": true' <<<"${cfg}" \
    && ok "headed is a user-level default in ~/.agent-browser/config.json" \
    || bad "headed default missing from agent-browser config: ${cfg}"

  # A default, not an override: env vars sit above project configs, so they
  # must not be pre-set for us.
  envset=$(docker exec -u dev "${CONTAINER}" bash -lc 'echo "${AGENT_BROWSER_HEADED:-unset}"')
  [[ "${envset}" == "unset" ]] && ok "AGENT_BROWSER_HEADED not forced in the environment" \
                               || bad "AGENT_BROWSER_HEADED is pre-set to '${envset}'"

  # And prove it: a plain `open` must launch a visible browser, not a headless one.
  docker exec -u dev "${CONTAINER}" bash -lc \
    'agent-browser close --all >/dev/null 2>&1; agent-browser open about:blank >/dev/null 2>&1' || true
  chrome_args=$(docker exec "${CONTAINER}" ps -eo args= | grep -m1 "[c]hromium" || true)
  if [[ -n "${chrome_args}" ]] && ! grep -q -- "--headless" <<<"${chrome_args}"; then
    ok "plain \`agent-browser open\` launched a headed Chromium"
  else
    bad "Chromium did not launch headed (args: ${chrome_args:-none})"
  fi

  for tool in fastfetch btop ncdu; do
    assert "${tool} installed" docker exec "${CONTAINER}" sh -c "command -v ${tool}"
  done

  head_ "Rootless Docker"

  # Opt-in, and the checks differ completely between the two states: enabled it
  # must actually work, disabled it must be genuinely absent rather than
  # half-started.
  docker_rootless=$(docker exec "${CONTAINER}" sh -c \
    'sed -n "s/^DOCKER_ROOTLESS_ENABLE=//p" /run/clankerpod/env' 2>/dev/null | tr -d "\r")

  # The binaries ship either way; only the daemon is conditional.
  for bin in dockerd rootlesskit dockerd-rootless.sh; do
    assert "${bin} present in the image" docker exec "${CONTAINER}" sh -c "command -v ${bin}"
  done
  docker exec -u dev "${CONTAINER}" bash -lc 'docker compose version' >/dev/null 2>&1 \
    && ok "the compose plugin resolves ($(docker exec -u dev "${CONTAINER}" bash -lc 'docker compose version --short' 2>/dev/null | tr -d '\r'))" \
    || bad "docker compose is not available"

  if [ "${docker_rootless}" = true ]; then
    grep -qE "clankerpod-docker/dockerd +running" <<<"${user_daemons}" \
      && ok "dockerd runs in the dev user's supervisor" \
      || bad "dockerd is not running under dev: ${user_daemons:-none}"

    # It must be the user's daemon, not a second root one.
    if grep -q "dockerd" <<<"${sys_daemons}"; then
      bad "dockerd is a system daemon — it should belong to dev"
    else
      ok "dockerd is not in the root supervisor"
    fi

    info=$(docker exec -u dev "${CONTAINER}" bash -lc 'docker info 2>/dev/null')
    grep -q "rootless" <<<"${info}" \
      && ok "the daemon reports itself rootless" \
      || bad "docker info does not report rootless mode"

    # The whole point of the subuid range: a container's own users must map to
    # distinct host uids, or images like postgres cannot drop privileges.
    dockerd_pid=$(docker exec "${CONTAINER}" pgrep -f "dockerd --data-root" | head -1)
    if [[ -n "${dockerd_pid}" ]]; then
      ranges=$(docker exec "${CONTAINER}" sh -c "wc -l < /proc/${dockerd_pid}/uid_map" 2>/dev/null | tr -d '\r')
      [[ "${ranges:-0}" -ge 2 ]] \
        && ok "the daemon's userns maps a subuid range (${ranges} ranges)" \
        || bad "the daemon's userns has only ${ranges:-0} uid range — newuidmap did not run"
    else
      bad "could not find the rootless dockerd process"
    fi

    # Image data belongs on the home volume, not the container filesystem.
    root=$(docker exec -u dev "${CONTAINER}" bash -lc \
      'docker info --format "{{.DockerRootDir}}" 2>/dev/null' | tr -d '\r')
    case "${root}" in
      /home/dev/*) ok "image storage is on the home volume (${root})" ;;
      *)           bad "docker root dir is '${root:-unknown}', so pulled images are lost on recreate" ;;
    esac

    # The daemon's own readiness probe must be satisfiable from a bare
    # environment. It is not if it leans on DOCKER_HOST: the CLI does not fall
    # back to $XDG_RUNTIME_DIR/docker.sock, so the probe would never pass and
    # pitchfork would restart the daemon every couple of minutes, stopping
    # whatever it was running. That failure looks exactly like "my database
    # keeps dying", so check the probe rather than the symptom.
    sock=$(docker exec -u dev "${CONTAINER}" bash -lc 'echo "${DOCKER_HOST}"' | tr -d '\r')
    # A failure here means pitchfork restarts the daemon every probe window,
    # stopping whatever it was running.
    assert "the readiness probe passes with no environment to lean on" \
      docker exec -u dev "${CONTAINER}" env -i PATH=/usr/local/bin:/usr/bin:/bin HOME=/home/dev \
      sh -c "docker -H ${sock} version"

    # A shell must find the daemon without being told where it is.
    dh=$(docker exec -u dev "${CONTAINER}" bash -lc 'echo "${DOCKER_HOST:-unset}"' | tr -d '\r')
    [[ "${dh}" == unix://* ]] && ok "DOCKER_HOST points at the user's socket (${dh})" \
                              || bad "DOCKER_HOST is '${dh}'"
  else
    ok "rootless Docker is off by default (DOCKER_ROOTLESS_ENABLE=${docker_rootless:-unset})"
    if grep -qE "dockerd" <<<"${user_daemons}"; then
      bad "dockerd is defined even though the feature is disabled"
    else
      ok "no dockerd daemon is defined while disabled"
    fi
  fi

  head_ "Components"

  # Every built-in that is on runs its daemons in the user's supervisor, under
  # its own namespace, and none of them is a system daemon any more.
  for name in $(tr ',' ' ' <<<"${COMPONENTS}"); do
    ns="clankerpod-${name}"
    defined=$(docker exec "${CONTAINER}" sh -c \
      "test -f /opt/clankerpod/components/${name}/pitchfork.toml && echo yes" 2>/dev/null | tr -d '\r')
    [[ "${defined}" == yes ]] || continue
    down=$(grep -E "^${ns}/" <<<"${user_daemons}" | grep -vc running || true)
    total=$(grep -cE "^${ns}/" <<<"${user_daemons}" || true)
    if [[ "${total}" -gt 0 && "${down}" == 0 ]]; then
      ok "${name}: all ${total} daemon(s) running as dev"
    else
      bad "${name}: ${down}/${total} daemon(s) not running: $(grep -E "^${ns}/" <<<"${user_daemons}" | tr '\n' ';')"
    fi
  done
  if grep -qE "(xvfb|ttyd|novnc|x11vnc|selkies)( |$)" <<<"${sys_daemons}"; then
    bad "a component's daemon is still in the root supervisor: ${sys_daemons}"
  else
    ok "no component daemon is in the root supervisor"
  fi

  listing=$(docker exec -u dev "${CONTAINER}" bash -lc 'clankerpod component list' 2>&1 || true)
  missing=""
  for name in $(tr ',' ' ' <<<"${COMPONENTS}"); do
    grep -qE "^${name} " <<<"${listing}" || missing+=" ${name}"
  done
  [[ -z "${missing}" ]] \
    && ok "clankerpod component list shows every enabled built-in" \
    || bad "clankerpod component list is missing:${missing}"

  # The settings components replaced are refused, with what to write instead,
  # rather than silently turning something off.
  image=$(docker inspect -f '{{.Config.Image}}' "${CONTAINER}" 2>/dev/null)
  refusal=$(timeout 60 docker run --rm -e TTYD_ENABLE=false "${image}" true 2>&1 || true)
  grep -q 'CLANKERPOD_COMPONENTS=desktop,files' <<<"${refusal}" \
    && ok "a removed setting (TTYD_ENABLE) is refused, naming its replacement" \
    || bad "TTYD_ENABLE=false was not refused with a replacement: $(tail -n 2 <<<"${refusal}")"

  # A component installed at runtime: a web page under the prefix, a command on
  # PATH, an [env] value in new shells, and gone again after uninstall.
  docker exec -u dev "${CONTAINER}" bash -c '
    d=/tmp/smoke-comp; rm -rf "$d"; mkdir -p "$d/bin"
    cat > "$d/clankerpod-component.toml" <<TOML
name = "smoke-comp"
title = "Smoke component"
summary = "Installed by the smoke test"
[http]
port = 18765
[env]
SMOKE_COMPONENT_ENV = "from-component"
TOML
    cat > "$d/pitchfork.toml" <<TOML
namespace = "clankerpod-smoke-comp"
[daemons.web]
run = "echo smoke-component-page > index.html && exec python3 -m http.server 18765 --bind 127.0.0.1"
ready_port = 18765
retry = true
[daemons.worker]
run = "exec sleep 86400"
retry = true
TOML
    printf "#!/bin/sh\necho smoke-component-command\n" > "$d/bin/smoke-comp-hello"
    chmod +x "$d/bin/smoke-comp-hello"' 2>/dev/null
  assert "clankerpod component check accepts a well-formed component" \
    docker exec -u dev "${CONTAINER}" bash -lc 'clankerpod component check /tmp/smoke-comp'
  inst=$(docker exec -u dev "${CONTAINER}" bash -lc 'clankerpod component install /tmp/smoke-comp' 2>&1)
  if grep -q 'smoke-comp: installed' <<<"${inst}"; then
    ok "a component installs at runtime"
  else
    bad "component install failed: ${inst}"
  fi
  if [ "${oauth_gate}" != true ]; then
    page=""
    for _ in $(seq 1 10); do
      page=$(curl -s --max-time 5 -u "${AUTH}" "${BASE}/${ENV_PREFIX}/smoke-comp/")
      grep -q smoke-component-page <<<"${page}" && break
      sleep 1
    done
    grep -q smoke-component-page <<<"${page}" \
      && ok "its page is served at /${ENV_PREFIX}/smoke-comp/ with no restart" \
      || bad "/${ENV_PREFIX}/smoke-comp/ did not serve the component: ${page:0:80}"
    grep -q 'Smoke component' <<<"$(curl -s --max-time 5 -u "${AUTH}" "${BASE}/${ENV_PREFIX}/")" \
      && ok "it is listed on the /${ENV_PREFIX}/ index" \
      || bad "the index does not list the installed component"
  else
    skip "the installed component's page (the OAuth gate answers before it does)"
  fi
  out=$(docker exec -u dev "${CONTAINER}" bash -lc 'smoke-comp-hello; echo "env=${SMOKE_COMPONENT_ENV:-unset}"' 2>&1 | tr -d '\r')
  grep -q smoke-component-command <<<"${out}" \
    && ok "its bin/ command is on PATH in a login shell" \
    || bad "its command is not on PATH: ${out}"
  grep -q 'env=from-component' <<<"${out}" \
    && ok "its [env] reaches a new login shell" \
    || bad "its [env] did not reach a login shell: ${out}"
  again=$(docker exec -u dev "${CONTAINER}" bash -lc 'clankerpod component install /tmp/smoke-comp' 2>&1)
  grep -q 'smoke-comp: installed' <<<"${again}" \
    && ok "installing the same folder again is harmless" \
    || bad "a repeated install failed: ${again}"
  # A daemon taken out of pitchfork.toml stops when the component is reinstalled.
  docker exec -u dev "${CONTAINER}" bash -c \
    'sed -i "/^\[daemons.worker\]/,\$d" /tmp/smoke-comp/pitchfork.toml' 2>/dev/null
  docker exec -u dev "${CONTAINER}" bash -lc 'clankerpod component install /tmp/smoke-comp' >/dev/null 2>&1 || true
  after=$(docker exec -u dev "${CONTAINER}" bash -lc 'pitchfork list' 2>&1 | tr -d '\r')
  if grep -qE 'clankerpod-smoke-comp/web +running' <<<"${after}" \
      && ! grep -qE 'clankerpod-smoke-comp/worker +running' <<<"${after}"; then
    ok "a daemon removed from pitchfork.toml stops on reinstall"
  else
    bad "after removing worker and reinstalling: $(grep smoke-comp <<<"${after}" | tr '\n' ';')"
  fi
  # A command may not replace one of the system's: ~/.clankerpod/bin is first on PATH.
  docker exec -u dev "${CONTAINER}" bash -c '
    d=/tmp/smoke-comp3; rm -rf "$d"; mkdir -p "$d/bin"
    printf "name = \"smoke-comp3\"\n" > "$d/clankerpod-component.toml"
    printf "#!/bin/sh\n" > "$d/bin/sudo"; chmod +x "$d/bin/sudo"' 2>/dev/null
  shadow=$(docker exec -u dev "${CONTAINER}" bash -lc 'clankerpod component check /tmp/smoke-comp3' 2>&1 || true)
  grep -q 'would replace' <<<"${shadow}" \
    && ok "a bin/ command named like a system one (sudo) is refused" \
    || bad "bin/sudo was not refused: ${shadow}"
  docker exec -u dev "${CONTAINER}" bash -c \
    'rm -rf /tmp/smoke-comp2 && cp -r /tmp/smoke-comp /tmp/smoke-comp2' 2>/dev/null
  other=$(docker exec -u dev "${CONTAINER}" bash -lc 'clankerpod component install /tmp/smoke-comp2' 2>&1 || true)
  grep -q -- '--force' <<<"${other}" \
    && ok "another folder under a taken name is refused without --force" \
    || bad "a second folder took over the name: ${other}"
  un=$(docker exec -u dev "${CONTAINER}" bash -lc 'clankerpod component uninstall smoke-comp' 2>&1)
  gone=$(docker exec -u dev "${CONTAINER}" bash -lc 'command -v smoke-comp-hello || echo gone; pitchfork list' 2>&1 | tr -d '\r')
  if grep -q 'uninstalled' <<<"${un}" && grep -q '^gone' <<<"${gone}" \
      && ! grep -qE 'clankerpod-smoke-comp/web +running' <<<"${gone}"; then
    ok "uninstall stops it and takes its command away"
  else
    bad "uninstall left something behind: ${un} / ${gone}"
  fi
  if [ "${oauth_gate}" != true ]; then
    c=$(code "${BASE}/${ENV_PREFIX}/smoke-comp/")
    [[ "$c" == 404 ]] && ok "its page is gone after uninstall (404)" \
                      || bad "/${ENV_PREFIX}/smoke-comp/ answered $c after uninstall"
  fi
  docker exec -u dev "${CONTAINER}" bash -c 'rm -rf /tmp/smoke-comp /tmp/smoke-comp2 /tmp/smoke-comp3' 2>/dev/null || true

  # A component's [env] is given to the user's supervisor alone: the gateway
  # (oauth2-proxy, Caddy) must never see it.
  if [ "${OPENCODE}" = true ]; then
    leaked=$(docker exec "${CONTAINER}" sh -c \
      'grep OPENCODE_SERVER /opt/clankerpod/pitchfork/config.toml | grep -vc PITCHFORK_STATE_DIR' 2>/dev/null | tr -d '\r' || true)
    reached=$(docker exec -u dev "${CONTAINER}" sh -c \
      'cat /proc/$(pgrep -u dev -f "[o]pencode(\.exe)? serve --service" | head -1)/environ | tr "\0" "\n" | grep -c "^OPENCODE_SERVER="' 2>/dev/null | tr -d '\r' || true)
    [[ "${leaked}" == 0 && "${reached}" == 1 ]] \
      && ok "a component's [env] reaches its daemons, and only the user's supervisor" \
      || bad "component [env] placement: ${leaked:-?} line(s) outside the user supervisor, reached the server: ${reached:-?}"
  else
    skip "component [env] placement (needs the opencode component)"
  fi

  # Startup scripts, when CI gives the container one (it installs a component
  # named smoke-provisioned, which must be running by the time we look).
  prov=$(docker exec -u dev "${CONTAINER}" bash -lc 'clankerpod logs provision' 2>&1 | tr -d '\r')
  if grep -q '\[provision\]' <<<"${prov}"; then
    grep -q ': done' <<<"${prov}" && ! grep -q FAILED <<<"${prov}" \
      && ok "the startup scripts ran and succeeded" \
      || bad "a startup script failed: $(tail -n 3 <<<"${prov}")"
    # Started after the built-ins, which are what "healthy" waits for.
    for _ in $(seq 1 30); do
      user_daemons=$(docker exec -u dev "${CONTAINER}" bash -lc 'pitchfork list' 2>/dev/null || true)
      grep -qE 'clankerpod-smoke-provisioned/web +running' <<<"${user_daemons}" && break
      sleep 1
    done
    grep -qE 'clankerpod-smoke-provisioned/web +running' <<<"${user_daemons}" \
      && ok "a component a startup script installed is running on the same start" \
      || bad "the provisioned component is not running: ${user_daemons}"
  else
    skip "startup scripts (none were given to this container)"
  fi

  head_ "mosh"
  docker exec "${CONTAINER}" sh -c 'command -v mosh-server >/dev/null' \
    && ok "mosh-server present ($(docker exec "${CONTAINER}" sh -c 'mosh-server --version 2>&1 | head -1'))" \
    || bad "mosh-server missing"

  head_ "Logging"
  logs=$(docker logs "${CONTAINER}" 2>&1 | grep -c '^\[global/')
  [[ "$logs" -gt 0 ]] && ok "daemon output reaches docker logs (${logs} lines)" \
                      || bad "no daemon output in docker logs"
  # The components' daemons are the user's supervisor's, and their output has
  # to arrive too. The terminal and file manager are on in every CI run, and both
  # say something when they start.
  ulogs=$(docker logs "${CONTAINER}" 2>&1 | grep -c '^\[clankerpod-')
  [[ "$ulogs" -gt 0 ]] && ok "the components' daemon output reaches docker logs (${ulogs} lines)" \
                       || bad "no output from the components' daemons in docker logs"
  # The user's follower is restarted whenever their daemons change (the
  # install above did); the old ones must go, or every line arrives N times.
  followers=$(docker exec "${CONTAINER}" pgrep -u dev -fc '^pitchfork logs --follow' 2>/dev/null | tr -d '\r')
  [[ "${followers:-0}" -le 1 ]] && ok "one follower for the user's daemons (${followers:-0})" \
                                || bad "${followers} followers of the user's logs: old ones are not stopped"
else
  skip "everything inside the container: set CONTAINER=<name> and run where its docker daemon is"
fi

head_ "Result"
if [[ "${skipped}" -gt 0 ]]; then
  printf '  %d passed, %d failed, %d skipped\n\n' "$pass" "$fail" "$skipped"
else
  printf '  %d passed, %d failed\n\n' "$pass" "$fail"
fi
[[ "$fail" == 0 ]]
