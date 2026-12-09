#!/usr/bin/env bash
# clankerpod entrypoint: validate configuration, render the gateway and daemon
# definitions, then hand over to pitchfork as PID 1.
set -euo pipefail

log()  { printf '\033[1;34m[clankerpod]\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33m[clankerpod] WARN\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[clankerpod] ERROR\033[0m %s\n' "$*" >&2; exit 1; }

USER_NAME="${USER_NAME:-dev}"
USER_HOME="/home/${USER_NAME}"
# mise installs into the home volume; the image's own tools in /opt/mise are
# shared, read-only installs. See the mise section below.
export MISE_DATA_DIR="${USER_HOME}/.local/share/mise"
export MISE_SHARED_INSTALL_DIRS=/opt/mise/installs
# ~/.clankerpod/bin holds the components' commands, so it comes first everywhere.
export PATH="${USER_HOME}/.clankerpod/bin:${MISE_DATA_DIR}/shims:/opt/mise/shims:${PATH}"
# Unprivileged account for caddy and oauth2-proxy.
GATEWAY_USER_NAME="${GATEWAY_USER_NAME:-gateway}"
GATEWAY_GROUP="${GATEWAY_GROUP:-gateway}"
RUN_DIR=/run/clankerpod

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Any FOO_FILE variable is read into FOO, so secrets can come from files or
# Docker/Kubernetes secret mounts instead of the environment.
#
# The pattern is deliberately generic, which means it also matches variables
# that were never meant as secrets — SSL_CERT_FILE is the obvious one, and it
# usually points at a CA bundle a couple of hundred kilobytes long. Exporting
# one of those puts a single variable past the kernel's per-string limit
# (MAX_ARG_STRLEN, 128KiB), and from then on every exec in this script dies
# with "Argument list too long", naming whichever command happened to run next
# rather than the variable that caused it. So bound it here, where the name is
# still known. Nothing this image legitimately reads from a file comes close:
# passwords, cookie secrets, OAuth client secrets and authkeys are all well
# under a kilobyte.
FILE_SECRET_MAX_BYTES="${FILE_SECRET_MAX_BYTES:-65536}"

expand_file_secrets() {
  local name value target size
  while IFS='=' read -r name value; do
    [[ "${name}" == *_FILE ]] || continue
    target="${name%_FILE}"
    [[ -n "${target}" ]] || continue
    [[ -r "${value}" ]] || { warn "${name}=${value} is not readable, ignoring"; continue; }
    size=$(stat -Lc %s "${value}" 2>/dev/null) || size=0
    if (( size > FILE_SECRET_MAX_BYTES )); then
      # Skipped rather than fatal, matching the unreadable case just above: a
      # value this size was never a usable secret, and refusing to boot would
      # take out a container whose SSL_CERT_FILE is set for its real purpose.
      warn "${name}=${value} is ${size} bytes, over the ${FILE_SECRET_MAX_BYTES}-byte limit for a file secret; not exporting ${target}"
      continue
    fi
    export "${target}=$(< "${value}")"
    log "loaded ${target} from ${value}"
  done < <(env)
}

is_true() {
  case "${1,,}" in
    1|true|yes|on|enable|enabled) return 0 ;;
    *) return 1 ;;
  esac
}

# /run/clankerpod/env is read by programs that cannot reasonably reimplement
# is_true — the healthcheck, the `clankerpod` helper, the test suite. Publishing
# the raw value silently desynchronises them from what the entrypoint actually
# decided: a flag of 1 starts a service while a reader comparing against "true"
# concludes it is off and stops probing it.
# Write what the flag resolved to, never what was typed.
canon() { if is_true "${1:-}"; then echo true; else echo false; fi; }

rand_secret() { head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=\n'; }

url_host() { sed -E 's#^[a-zA-Z]+://##; s#/.*$##' <<<"$1"; }

# A comma-separated allow list, with the whitespace and the empty entries taken
# out: `a, ,b,` becomes `a,b` and `,` becomes nothing at all. Allow lists are
# counted before they are rendered, and a value that renders no restriction has
# to read as empty at the point it is counted — see the auth gate below.
clean_list() {
  local item out=""
  local -a items=()
  IFS=',' read -ra items <<<"${1:-}"
  for item in "${items[@]}"; do
    item="$(tr -d '[:space:]' <<<"${item}")"
    [[ -n "${item}" ]] || continue
    out+="${out:+,}${item}"
  done
  printf '%s' "${out}"
}

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
expand_file_secrets

export TZ="${TZ:-UTC}"
if [[ -e "/usr/share/zoneinfo/${TZ}" ]]; then
  ln -snf "/usr/share/zoneinfo/${TZ}" /etc/localtime
  echo "${TZ}" > /etc/timezone
fi

GATEWAY_PORT="${GATEWAY_PORT:-8080}"
# Optional interface restriction. Left empty, the gateway listens on every
# interface and serves any Host header.
GATEWAY_BIND="${GATEWAY_BIND:-}"
AUTH_MODE="${AUTH_MODE:-google}"
PUBLIC_URL="${PUBLIC_URL:-http://localhost:${GATEWAY_PORT}}"
PUBLIC_URL="${PUBLIC_URL%/}"

# Components decide what this environment runs: the desktop, the terminal,
# OpenCode, anything else. Each is a folder with an clankerpod-component.toml; the
# built-in ones are in /opt/clankerpod/components and chosen here, and the user's
# own, in ~/.clankerpod/components, are on while present. clankerpod-components
# turns the enabled set into routes, the index, environment and links; see
# docs/components.md.
COMPONENTS_TOOL=/opt/clankerpod/bin/clankerpod-components
DEFAULT_COMPONENTS="desktop,terminal,files"

# These were replaced by CLANKERPOD_COMPONENTS. Silently ignoring one would turn
# off something the operator asked for (OpenCode, say), so refuse to start and
# say what to write instead.
removed=()
suggest="${DEFAULT_COMPONENTS}"
for v in CLANKERPOD_PRESET DESKTOP_ENABLE DESKTOP_BACKEND TTYD_ENABLE DUFS_ENABLE DOCKER_ROOTLESS_ENABLE; do
  [[ -n "${!v+x}" ]] || continue
  removed+=("${v}=${!v}")
  case "${v}" in
    CLANKERPOD_PRESET) [[ "${!v,,}" == opencode ]] && suggest="opencode,${suggest}" ;;
    DESKTOP_ENABLE) is_true "${!v}" || suggest="$(sed -E 's/(^|,)desktop(-selkies)?(,|$)/\1/; s/,,/,/; s/^,|,$//g' <<<"${suggest}")" ;;
    DESKTOP_BACKEND) [[ "${!v,,}" == selkies ]] && suggest="${suggest/desktop/desktop-selkies}" ;;
    TTYD_ENABLE) is_true "${!v}" || suggest="$(sed -E 's/(^|,)terminal(,|$)/\1/; s/,,/,/; s/^,|,$//g' <<<"${suggest}")" ;;
    DUFS_ENABLE) is_true "${!v}" || suggest="$(sed -E 's/(^|,)files(,|$)/\1/; s/,,/,/; s/^,|,$//g' <<<"${suggest}")" ;;
    DOCKER_ROOTLESS_ENABLE) is_true "${!v}" && suggest="${suggest:+${suggest},}docker" ;;
  esac
done
if (( ${#removed[@]} )); then
  if [[ -n "${CLANKERPOD_COMPONENTS+x}" ]]; then
    die "remove ${removed[*]} from the configuration: CLANKERPOD_COMPONENTS replaces them"
  fi
  die "${removed[*]}: these settings were replaced by CLANKERPOD_COMPONENTS.
       Remove them and set:  CLANKERPOD_COMPONENTS=${suggest}"
fi

# Unset means the defaults; set but empty means none at all. Normalised to a
# plain comma list, each name once, in the order given.
CLANKERPOD_COMPONENTS="${CLANKERPOD_COMPONENTS-${DEFAULT_COMPONENTS}}"
CLANKERPOD_COMPONENTS="$(tr -d '[:space:]' <<<"${CLANKERPOD_COMPONENTS,,}" \
  | tr ',' '\n' | awk 'NF && !seen[$0]++' | paste -sd, -)"
has_component() { [[ ",${CLANKERPOD_COMPONENTS}," == *",$1,"* ]]; }
drop_component() {
  CLANKERPOD_COMPONENTS="$(tr ',' '\n' <<<"${CLANKERPOD_COMPONENTS}" | grep -vx "$1" | paste -sd, - || true)"
}
DESKTOP_ENABLE=false
if has_component desktop || has_component desktop-selkies; then DESKTOP_ENABLE=true; fi

# Any command, supervised at / on PRIMARY_PORT, when no component serves /.
PRIMARY_COMMAND="${PRIMARY_COMMAND:-}"
if [[ -n "${PRIMARY_COMMAND}" ]] && has_component opencode; then
  die "PRIMARY_COMMAND cannot be used with the opencode component, which serves / itself"
fi
# The primary command is a daemon of the dev user's own supervisor. Without that
# supervisor nothing would start it, and a healthcheck probing for it would
# leave the container unhealthy for good, so say what will actually happen.
if [[ -n "${PRIMARY_COMMAND}" ]] && ! is_true "${USER_SUPERVISOR_ENABLE:-true}"; then
  warn "USER_SUPERVISOR_ENABLE is off, so nothing starts PRIMARY_COMMAND; run it yourself on PRIMARY_PORT"
  PRIMARY_COMMAND=""
fi
if [[ -n "${CLANKERPOD_COMPONENTS}" ]] && ! is_true "${USER_SUPERVISOR_ENABLE:-true}"; then
  warn "USER_SUPERVISOR_ENABLE is off, so no component's daemons will start"
fi

# Where everything starts: the agent, the terminals, the file manager, the
# user's own daemons.
WORKSPACE_DIR="${WORKSPACE_DIR:-/workspace}"

# Where / points when no component serves it: PRIMARY_COMMAND is told to listen
# here, and otherwise whatever the workspace runs there takes its place. 3000 is
# what Next, Rails, Vite preview and most `npm start` templates pick.
PRIMARY_PORT="${PRIMARY_PORT:-3000}"

SSH_ENABLE="${SSH_ENABLE:-true}"
SSH_PORT="${SSH_PORT:-22}"

# Everything this image serves for itself lives under one reserved prefix, so
# whatever answers at / keeps its entire path space. Not configurable on
# purpose: it is a documented contract, and a knob here would only make the
# docs wrong. The `~` keeps it clear of any path a real application routes.
ENV_PREFIX='~env'

DESKTOP_RESOLUTION="${DESKTOP_RESOLUTION:-1920x1080x24}"
DESKTOP_DISPLAY="${DESKTOP_DISPLAY:-:1}"

TTYD_WRITABLE="${TTYD_WRITABLE:-true}"
# Where the built-in components live, as their clankerpod-component.toml says.
# ttyd, dufs and Selkies are told their own prefix so their UIs work under one;
# noVNC is not, because the gateway strips the prefix before proxying to it.
TTYD_PATH="${ENV_PREFIX}/terminal"
DESKTOP_PATH="${ENV_PREFIX}/desktop"
DUFS_PATH="${ENV_PREFIX}/files"
HEALTH_PATH="${ENV_PREFIX}/healthz"

USER_SUPERVISOR_ENABLE="${USER_SUPERVISOR_ENABLE:-true}"
# pitchfork's own web UI, served by the user's supervisor. It can start, stop
# and restart daemons, stream their logs and edit the config, so it sits behind
# the gateway's auth like everything else.
#
# This is the one part of the environment that cannot move under ENV_PREFIX:
# pitchfork validates PITCHFORK_WEB_PATH as a single [A-Za-z0-9_-] segment and
# bakes it into a <base href>, so a nested prefix is rejected outright. It keeps
# a top-level path, and ${ENV_PREFIX}/daemons redirects to it so the reserved
# prefix stays the one address worth documenting.
USER_WEB_ENABLE="${USER_WEB_ENABLE:-true}"
USER_WEB_PORT="${USER_WEB_PORT:-4747}"
USER_WEB_PATH="${USER_WEB_PATH:-pitchfork}"

# The files component serves this.
DUFS_ROOT="${DUFS_ROOT:-${WORKSPACE_DIR}}"

# The docker component: a rootless Docker engine for the dev user, so an agent
# can bring up a database or any other container without the host's docker
# socket. Not a default: it only works if the host relaxed this container's
# sandbox, and doing that weakens the isolation the rest of this image is built on.
DOCKER_ROOTLESS_DATA_ROOT="${DOCKER_ROOTLESS_DATA_ROOT:-${USER_HOME}/.local/share/docker}"
DOCKER_ROOTLESS_HOST="unix://${XDG_RUNTIME_DIR:-/run/user/${USER_UID:-1000}}/docker.sock"

# Generated identity that must outlive the container: SSH host keys today.
CLANKERPOD_STATE_DIR="${CLANKERPOD_STATE_DIR:-/var/lib/clankerpod}"
# The X display's access cookie. Without it, every local account — including
# the shell-less `gateway` one that fronts the internet — can drive the desktop
# and inject keystrokes into the dev user's terminal.
XAUTHORITY_FILE="${XAUTHORITY_FILE:-${USER_HOME}/.Xauthority}"

OAUTH2_PROXY_PORT="${OAUTH2_PROXY_PORT:-4180}"

# The system supervisor keeps its config outside /etc/pitchfork. pitchfork
# always reads /etc/pitchfork/config.toml as the system-wide layer, and a
# root-only file there is fatal for an unprivileged supervisor — leaving that
# path empty is what lets the dev user run a nested supervisor of their own.
export PITCHFORK_STATE_DIR=/var/lib/pitchfork
export PITCHFORK_CONFIG_DIR=/opt/clankerpod/pitchfork

mkdir -p "${RUN_DIR}" "${PITCHFORK_CONFIG_DIR}" "${PITCHFORK_STATE_DIR}"
chmod 755 "${RUN_DIR}"

# pitchfork takes a lock under /tmp/fslock. Whoever starts first would
# otherwise create it root-owned and 0755, locking every other user out of
# running their own supervisor.
install -d -m 1777 /tmp/fslock

# ---------------------------------------------------------------------------
# User / uid remapping and home directory seeding
# ---------------------------------------------------------------------------
CURRENT_UID="$(id -u "${USER_NAME}")"
CURRENT_GID="$(id -g "${USER_NAME}")"
PUID="${PUID:-${CURRENT_UID}}"
PGID="${PGID:-${CURRENT_GID}}"

if [[ "${PGID}" != "${CURRENT_GID}" ]]; then
  log "remapping group ${USER_NAME}: ${CURRENT_GID} -> ${PGID}"
  groupmod -o -g "${PGID}" "${USER_NAME}"
fi
if [[ "${PUID}" != "${CURRENT_UID}" ]]; then
  log "remapping user ${USER_NAME}: ${CURRENT_UID} -> ${PUID}"
  usermod -o -u "${PUID}" "${USER_NAME}"
fi

export XDG_RUNTIME_DIR="/run/user/${PUID}"
mkdir -p "${XDG_RUNTIME_DIR}"
chown "${PUID}:${PGID}" "${XDG_RUNTIME_DIR}"
chmod 700 "${XDG_RUNTIME_DIR}"

# The home directory is expected to be a volume, so that a tool the agent
# installs into it is still there after the container is recreated. Docker seeds
# a *named* volume from the image, but a bind mount arrives empty — so copy in
# anything missing, without touching what is already there.
if [[ -d /opt/clankerpod/skel ]]; then
  shopt -s dotglob nullglob
  for src in /opt/clankerpod/skel/*; do
    dst="${USER_HOME}/$(basename "${src}")"
    [[ -e "${dst}" ]] && continue
    cp -a "${src}" "${dst}" 2>/dev/null || true
  done
  shopt -u dotglob nullglob
fi

# ~/.local/bin among them: Debian's ~/.profile puts it on PATH only if it exists
# at login, so a tool installed there (Claude Code, say) would otherwise need a
# fresh login shell before it could be found.
mkdir -p "${WORKSPACE_DIR}" \
         "${USER_HOME}/.ssh" \
         "${USER_HOME}/.config/opencode" \
         "${USER_HOME}/.local/share/opencode" \
         "${USER_HOME}/.local/state" \
         "${USER_HOME}/.local/bin" \
         "${USER_HOME}/.cache"
chmod 700 "${USER_HOME}/.ssh"

# mise's per-user state and cache. HOME is /home/dev for root too, so a root
# process that runs mise (a login shell sourcing `mise activate`, say) resolves
# the same paths the dev user does — and whoever runs mise first creates them,
# owner and all. Pre-create them here, before anything runs mise, so the chown
# below hands them to the dev user; otherwise a root-first run leaves them
# root-owned and `mise install` as dev dies with "Permission denied".
mkdir -p "${USER_HOME}/.local/state/mise" "${USER_HOME}/.cache/mise"

# Reconciling ownership of a large mounted workspace can be slow, so it is
# opt-out via CHOWN_WORKSPACE=false.
chown "${PUID}:${PGID}" "${USER_HOME}" || true
for d in .ssh .config .local .cache Desktop; do
  [[ -e "${USER_HOME}/${d}" ]] && chown -R "${PUID}:${PGID}" "${USER_HOME}/${d}" || true
done
if is_true "${CHOWN_WORKSPACE:-true}"; then
  chown "${PUID}:${PGID}" "${WORKSPACE_DIR}" || true
fi

# The image's locked mise system config (/etc/mise) is owned by the build uid.
# mise rewrites the lockfile beside it whenever it upgrades a tool (lockfile =
# true in config.toml), which already happens at every start — so a PUID-remapped
# dev user has to own it too, or that upgrade dies with EACCES on /etc/mise.
# Reconcile it like the home dirs above; a rebuild resets it either way.
chown -R "${PUID}:${PGID}" /etc/mise 2>/dev/null || true

# Anything the agent installs into the home directory — a tool in ~/.local/bin,
# a dotfile, a provider login — is only as durable as this directory.
if ! mountpoint -q "${USER_HOME}" 2>/dev/null; then
  warn "${USER_HOME} is not a mount, so installed tools, dotfiles and provider"
  warn "logins are lost when this container is recreated on a new image."
  warn "Mount a volume there to keep them:  -v clankerpod-home:${USER_HOME}"
fi

# The OpenCode server is the thing you are here to use, not part of the
# plumbing, so it belongs to you rather than to root: your own supervisor runs
# it, and you can restart it, read its logs and drive it from the pitchfork web
# UI without sudo.
#
# Its definition lives in a managed block that is rewritten on every start, so
# an existing config volume picks up changes to it. Everything outside the block
# is yours and is left alone.
user_pf_config="${USER_HOME}/.config/pitchfork/config.toml"
mkdir -p "$(dirname "${user_pf_config}")"

if [[ ! -e "${user_pf_config}" ]]; then
  cat > "${user_pf_config}" <<'SEED'
# Your own daemons, run by your own pitchfork supervisor.
#
#   pitchfork start <name>       start one of the daemons defined here
#   pitchfork list               what you have running
#   pitchfork logs -f <name>     follow its output
#   pitchfork tui                a dashboard in the terminal
#
# These are separate from the container's system services — run
# `clankerpod status` for those. Daemons with boot_start = true come up when the
# container does.
#
# Add yours above the managed block at the end of this file. Project daemons are
# often better off in a pitchfork.toml next to your code; /workspace/pitchfork.toml
# is on a volume, so it survives a rebuild.
#
# [daemons.api]
# run = "npm run dev"
# dir = "/workspace/my-app"
# ready_port = 3000
# boot_start = true
# retry = true
SEED
fi

rm -rf "${USER_HOME}/.local/state/pitchfork"

# ---------------------------------------------------------------------------
# Rootless Docker preflight.
#
# A rootless daemon needs things a default container does not get. Each of
# these failed for us with an error that named none of them — a bare "exit
# status 127", or newuidmap reporting EPERM — so check up front and say
# exactly which docker run flag is missing rather than crash-looping a daemon.
# ---------------------------------------------------------------------------
docker_rootless_preflight() {
  local missing=()

  if ! grep -q "^${USER_NAME}:" /etc/subuid 2>/dev/null; then
    warn "no /etc/subuid range for ${USER_NAME}; containers could not map their own users"
    return 1
  fi

  # newuidmap is setuid-root, so its euid stops matching the owner of the user
  # namespace it is mapping. That loses the kernel's "namespace owner holds all
  # capabilities in it" shortcut, and the check falls through to CAP_SYS_ADMIN
  # in the initial user namespace, which docker drops by default.
  local capbnd
  capbnd="$(sed -n 's/^CapBnd:\s*//p' /proc/self/status)"
  (( (0x${capbnd:-0} >> 21) & 1 )) || missing+=("--cap-add SYS_ADMIN")

  # runc joins a session keyring for every container it starts, and keyctl is
  # not in docker's default seccomp allow list. The daemon comes up fine
  # without this; it is the containers it runs that fail, with "unable to join
  # session keyring", so it is worth catching here rather than at first use.
  [[ "$(sed -n 's/^Seccomp:\s*//p' /proc/self/status)" == 0 ]] \
    || missing+=("--security-opt seccomp=unconfined")

  # AppArmor's docker-default profile denies the mount syscall outright, and
  # the first thing rootlesskit's child does inside its new mount namespace is
  # remount / shared. Without this the daemon never gets past:
  #   [rootlesskit:child] error: failed to share mount point: /: permission denied
  # Nothing above catches it: seccomp, capabilities and /proc/sys are all fine
  # by then, which is why it reads as a kernel-level refusal rather than a
  # missing flag. Only ask for it where AppArmor is actually enforcing --
  # /proc/self/attr/current carries other LSMs' labels on hosts without it.
  if [[ "$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null)" == "Y" ]]; then
    local aa_label=""
    if [[ -r /proc/self/attr/apparmor/current ]]; then
      aa_label="$(tr -d '\0' < /proc/self/attr/apparmor/current 2>/dev/null || true)"
    elif [[ -r /proc/self/attr/current ]]; then
      aa_label="$(tr -d '\0' < /proc/self/attr/current 2>/dev/null || true)"
    fi
    [[ -z "${aa_label}" || "${aa_label}" == unconfined* ]] \
      || missing+=("--security-opt apparmor=unconfined")
  fi

  # slirp4netns gives the daemon its own network namespace, and builds a tap
  # device to do it.
  [[ -c /dev/net/tun ]] || missing+=("--device /dev/net/tun")

  # dockerd-rootless.sh turns on IP forwarding inside its network namespace.
  # /proc/sys is read-only in a stock container, so that write fails.
  [[ -w /proc/sys/net/ipv4/ip_forward ]] || missing+=("--security-opt systempaths=unconfined")

  # Even with every flag above present, a host kernel that restricts
  # unprivileged user namespaces refuses the one rootlesskit must create.
  # Debian 13 and Ubuntu 23.10+ ship
  # kernel.apparmor_restrict_unprivileged_userns=1, which denies a userns to any
  # task that is unconfined and lacks CAP_SYS_ADMIN -- and dockerd-rootless is
  # both: it runs as the dev uid (no effective caps) and the container is
  # apparmor=unconfined. rootlesskit then dies before the daemon starts, with
  #   [rootlesskit:parent] error: failed to start the child:
  #   fork/exec /proc/self/exe: permission denied
  # This one is not a docker run flag -- apparmor=unconfined cannot grant a
  # permission a restricted kernel withholds -- so it has to be fixed on the
  # host. /proc/sys/kernel is the host's, and readable here even unprivileged.
  local userns_restricted=false
  [[ "$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null)" == 1 ]] \
    && userns_restricted=true

  if (( ${#missing[@]} )) || [[ "${userns_restricted}" == true ]]; then
    if (( ${#missing[@]} )); then
      warn "The docker component is listed, but this container was not started with:"
      local flag
      for flag in "${missing[@]}"; do warn "    ${flag}"; done
      warn "Add those to your docker run / compose service and recreate the container."
    fi
    if [[ "${userns_restricted}" == true ]]; then
      warn "The docker component is listed, but the host kernel restricts unprivileged"
      warn "user namespaces (apparmor_restrict_unprivileged_userns=1), which rootlesskit"
      warn "needs. This is a host setting, not a container flag; on the host, run:"
      warn "    sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0"
      warn "and persist it in /etc/sysctl.d/ (e.g. 99-userns.conf), then recreate."
    fi
    warn "The docker component is off. See 'Docker inside the container' in AGENTS.md."
    return 1
  fi
  return 0
}

DOCKER_ROOTLESS_ENABLE=false
if has_component docker; then
  if docker_rootless_preflight; then
    DOCKER_ROOTLESS_ENABLE=true
    log "rootless Docker enabled for ${USER_NAME} (data root ${DOCKER_ROOTLESS_DATA_ROOT})"
  else
    drop_component docker
  fi
fi

# The smb component's password: SMB_PASSWORD if given, otherwise generated once
# and kept in the home volume, so a device that saved it keeps working. Written
# here, before anything renders, because the /~env/ index shows it.
if has_component smb; then
  smb_state="${USER_HOME}/.local/state/clankerpod"
  install -d -m 700 -o "${PUID}" -g "${PGID}" "${smb_state}"
  if [[ -n "${SMB_PASSWORD:-}" ]]; then
    printf '%s' "${SMB_PASSWORD}" > "${smb_state}/smb-password"
  elif [[ ! -s "${smb_state}/smb-password" ]]; then
    smb_pw="$(rand_secret)"
    printf '%s' "${smb_pw:0:20}" > "${smb_state}/smb-password"
    log "generated an SMB password for ${USER_NAME} (shown on /${ENV_PREFIX}/)"
  fi
  chown "${PUID}:${PGID}" "${smb_state}/smb-password"
  chmod 600 "${smb_state}/smb-password"
fi

# Every component's daemons are started by this one, from each component's own
# pitchfork.toml, once the user's supervisor is up. It exits when they have.
pf_components="
[daemons.components]
run = \"${COMPONENTS_TOOL} start-all\"
dir = \"${USER_HOME}\"
boot_start = true
"

# Daemon logs are kept on disk, and a chatty daemon fills it. Pitchfork prunes
# both supervisors' logs hourly: whichever of the two limits is hit first wins.
# The user's supervisor is told through the [env] it inherits (below) rather than
# a [settings.logs] table in its own config, which the person may already have.
LOG_RETENTION_LINES="${LOG_RETENTION_LINES:-10000}"
LOG_RETENTION_DAYS="${LOG_RETENTION_DAYS:-7}"
[[ "${LOG_RETENTION_LINES}" =~ ^[0-9]+$ && "${LOG_RETENTION_DAYS}" =~ ^[0-9]+$ ]] \
  || die "LOG_RETENTION_LINES and LOG_RETENTION_DAYS must be whole numbers"
pf_retention="line_retention = ${LOG_RETENTION_LINES}
time_retention = \"${LOG_RETENTION_DAYS}d\"
"

pf_begin="# >>> clankerpod managed — rewritten on every start, edits here are lost >>>"
pf_end="# <<< clankerpod managed <<<"
# Before this project was renamed from agent-env to clankerpod the block was
# fenced with these markers. We never write them, but we still strip a block
# fenced with them, so a config.toml carried over on a home volume from the old
# name upgrades cleanly instead of leaving its stale block behind to collide
# with the new one (a duplicate [daemons.components], and the old block's
# /opt/agent-env paths no longer exist).
pf_legacy_begin="# >>> agent-env managed — rewritten on every start, edits here are lost >>>"
pf_legacy_end="# <<< agent-env managed <<<"
pf_block="${RUN_DIR}/primary-daemon.toml"
pf_primary=""
if [[ -n "${PRIMARY_COMMAND}" ]]; then
  pf_primary="
[daemons.primary]
run = \"/opt/clankerpod/bin/run-primary\"
dir = \"${WORKSPACE_DIR}\"
ready_port = { port = ${PRIMARY_PORT}, timeout = \"120s\" }
retry = true
boot_start = true
"
fi

cat > "${pf_block}" <<BLOCK
${pf_begin}
# Keep your own daemons above this block: in TOML, anything following a table
# header belongs to that table.
${pf_primary}${pf_components}${pf_end}
BLOCK

python3 - "${user_pf_config}" "${pf_block}" "${pf_begin}" "${pf_end}" \
  "${pf_legacy_begin}" "${pf_legacy_end}" <<'MERGE'
import pathlib, sys

cfg, blk, begin, end, legacy_begin, legacy_end = sys.argv[1:7]
path = pathlib.Path(cfg)
block = pathlib.Path(blk).read_text().rstrip("\n") + "\n"

# A managed block is fenced by the current markers, or by the legacy agent-env
# ones a pre-rename config.toml still carries; strip either so the fresh block
# below replaces it rather than being appended beside a stale one.
begins = {begin, legacy_begin}
ends = {end, legacy_end}
kept, inside = [], False
for line in (path.read_text().splitlines(keepends=True) if path.exists() else []):
    stripped = line.strip()
    if stripped in begins:
        inside = True
        continue
    if stripped in ends:
        inside = False
        continue
    if not inside:
        kept.append(line)

body = "".join(kept).rstrip("\n")
path.write_text(f"{body}\n\n{block}" if body else block)
MERGE

chown -R "${PUID}:${PGID}" "$(dirname "${user_pf_config}")"

# What run-primary runs for PRIMARY_COMMAND. Not in the env file below: `clankerpod`
# sources that as shell, and a command line is the one value that must not be.
if [[ -n "${PRIMARY_COMMAND}" ]]; then
  printf '%s' "${PRIMARY_COMMAND}" > "${RUN_DIR}/primary-command"
  chmod 644 "${RUN_DIR}/primary-command"
else
  rm -f "${RUN_DIR}/primary-command"
fi

# Make the runtime configuration discoverable to shells and to `clankerpod`.
{
  echo "GATEWAY_PORT=${GATEWAY_PORT}"
  echo "PUBLIC_URL=${PUBLIC_URL}"
  echo "AUTH_MODE=${AUTH_MODE}"
  echo "ENV_PREFIX=${ENV_PREFIX}"
  echo "TTYD_PATH=${TTYD_PATH}"
  echo "DESKTOP_PATH=${DESKTOP_PATH}"
  echo "DUFS_PATH=${DUFS_PATH}"
  echo "HEALTH_PATH=${HEALTH_PATH}"
  echo "USER_WEB_PATH=${USER_WEB_PATH}"
  # The dashboard only exists while the supervisor serving it does.
  if is_true "${USER_SUPERVISOR_ENABLE}" && is_true "${USER_WEB_ENABLE}"; then
    echo "USER_WEB_ENABLE=true"
  else
    echo "USER_WEB_ENABLE=false"
  fi
  echo "USER_SUPERVISOR_ENABLE=$(canon "${USER_SUPERVISOR_ENABLE}")"
  # The built-in components actually enabled: what was asked for, less any the
  # checks above turned off.
  echo "CLANKERPOD_COMPONENTS=${CLANKERPOD_COMPONENTS}"
  echo "PRIMARY_COMMAND_SET=$([[ -n "${PRIMARY_COMMAND}" ]] && echo true || echo false)"
  echo "PRIMARY_PORT=${PRIMARY_PORT}"
  echo "WORKSPACE_DIR=${WORKSPACE_DIR}"
  echo "SSH_PORT=${SSH_PORT}"
  echo "DESKTOP_DISPLAY=${DESKTOP_DISPLAY}"
  echo "DESKTOP_ENABLE=$(canon "${DESKTOP_ENABLE}")"
  echo "SSH_ENABLE=$(canon "${SSH_ENABLE}")"
  echo "USER_NAME=${USER_NAME}"
  echo "GATEWAY_GROUP=${GATEWAY_GROUP}"
  echo "DOCKER_ROOTLESS_ENABLE=$(canon "${DOCKER_ROOTLESS_ENABLE}")"
} > "${RUN_DIR}/env"

cat > /etc/profile.d/99-clankerpod.sh <<EOF
export PRIMARY_PORT='${PRIMARY_PORT}'
# Components' commands. Debian's /etc/profile resets PATH for login shells, so
# put it back here, ahead of everything, as /etc/environment has it.
case ":\${PATH}:" in
  *":${USER_HOME}/.clankerpod/bin:"*) ;;
  *) export PATH="${USER_HOME}/.clankerpod/bin:\${PATH}" ;;
esac
export DISPLAY='${DESKTOP_DISPLAY}'
export XAUTHORITY='${XAUTHORITY_FILE}'
export XDG_RUNTIME_DIR='${XDG_RUNTIME_DIR}'
EOF
if is_true "${DOCKER_ROOTLESS_ENABLE}"; then
  # Point the CLI at the user's own daemon. Without this `docker` looks for
  # /var/run/docker.sock, which is root's and is not there.
  echo "export DOCKER_HOST='${DOCKER_ROOTLESS_HOST}'" >> /etc/profile.d/99-clankerpod.sh
fi
chmod 644 /etc/profile.d/99-clankerpod.sh

# /etc/profile is only read by login shells, and Debian's ~/.bashrc bails out
# early when non-interactive — so `ssh host <command>` would see none of this.
# pam_env reads /etc/environment for every PAM session, including that one.
# LANG/LC_ALL are the locale the image actually has. The Dockerfile sets them
# for everything the entrypoint starts; an SSH session is given its environment
# by PAM instead, and without them it lands in the C locale. Keep this file free
# of comments — pam_env reads it as bare KEY=VALUE lines. This is the base:
# clankerpod-components appends each component's [env] to it as /etc/environment.
cat > "${RUN_DIR}/environment.base" <<EOF
PATH=${USER_HOME}/.clankerpod/bin:${MISE_DATA_DIR}/shims:/opt/mise/shims:/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin
LANG=C.UTF-8
LC_ALL=C.UTF-8
MISE_DATA_DIR=${MISE_DATA_DIR}
MISE_SHARED_INSTALL_DIRS=/opt/mise/installs
MISE_CONFIG_DIR=${USER_HOME}/.config/mise
MISE_STATE_DIR=${USER_HOME}/.local/state/mise
MISE_CACHE_DIR=${USER_HOME}/.cache/mise
DISPLAY=${DESKTOP_DISPLAY}
XAUTHORITY=${XAUTHORITY_FILE}
XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR}
EOF
if is_true "${DOCKER_ROOTLESS_ENABLE}"; then
  echo "DOCKER_HOST=${DOCKER_ROOTLESS_HOST}" >> "${RUN_DIR}/environment.base"
fi
chmod 644 "${RUN_DIR}/environment.base"

# Root shells manage the system supervisor; everyone else gets their own, so
# `pitchfork` as dev means "my daemons" and never touches the system ones.
cat > /etc/profile.d/20-pitchfork.sh <<EOF
if [ "\$(id -u)" = 0 ]; then
  export PITCHFORK_STATE_DIR=/var/lib/pitchfork
  export PITCHFORK_CONFIG_DIR=/opt/clankerpod/pitchfork
else
  # Your own supervisor. Its config is on the home volume; its runtime state is
  # not, so that recreating the container cannot resurrect stale PIDs.
  export PITCHFORK_STATE_DIR="\${XDG_RUNTIME_DIR:-/run/user/\$(id -u)}/pitchfork"
  unset PITCHFORK_CONFIG_DIR
fi
EOF
chmod 644 /etc/profile.d/20-pitchfork.sh

# ---------------------------------------------------------------------------
# X display access
#
# Xvfb with no -auth accepts every local account, so the shell-less `gateway`
# account fronting the internet could attach to the desktop and type into the
# dev user's terminal. A cookie limits the display to whoever can read the file:
# the dev user, and anyone they hand it to.
# ---------------------------------------------------------------------------
setup_xauth() {
  rm -f "${XAUTHORITY_FILE}" "${XAUTHORITY_FILE}-c" "${XAUTHORITY_FILE}-l"

  # Run as the owning user: xauth writes lock files beside the target, and
  # root-owned locks in the user's home would stop them managing it later —
  # which they need to do to read the cookie out for a remote display.
  # xauth normalises ":1" to "<host>/unix:1", the form a local client resolves
  # the display to, so one entry covers both spellings.
  setpriv --reuid "${PUID}" --regid "${PGID}" --init-groups --inh-caps=-all \
    env HOME="${USER_HOME}" \
    xauth -f "${XAUTHORITY_FILE}" add "${DESKTOP_DISPLAY}" MIT-MAGIC-COOKIE-1 "$(mcookie)"
  chmod 600 "${XAUTHORITY_FILE}"
  # Inherited by PID 1 and therefore by every daemon that draws on the display.
  export XAUTHORITY="${XAUTHORITY_FILE}"
  log "display ${DESKTOP_DISPLAY} is cookie-protected (${XAUTHORITY_FILE})"
}

if has_component desktop-selkies && [[ ! -x /opt/selkies/bin/selkies ]]; then
  die "the desktop-selkies component needs Selkies, and this image has no install at /opt/selkies"
fi

if is_true "${DESKTOP_ENABLE}"; then
  setup_xauth
fi

# ---------------------------------------------------------------------------
# SSH
# ---------------------------------------------------------------------------
setup_ssh() {
  # Host keys live outside the image so that pulling a new one does not change
  # this deployment's identity, and so that no two deployments share a key.
  local key_dir="${CLANKERPOD_STATE_DIR}/ssh"
  install -d -m 0700 -o root -g root "${key_dir}"

  local generated=0 type key
  for type in ed25519 rsa; do
    key="${key_dir}/ssh_host_${type}_key"
    if [[ ! -s "${key}" ]]; then
      ssh-keygen -q -t "${type}" -f "${key}" -N '' -C "clankerpod host key" </dev/null
      generated=1
    fi
  done
  chmod 600 "${key_dir}"/ssh_host_*_key
  chmod 644 "${key_dir}"/ssh_host_*_key.pub

  if (( generated )); then
    log "generated SSH host keys in ${key_dir}"
    if ! mountpoint -q "${CLANKERPOD_STATE_DIR}" 2>/dev/null; then
      warn "${CLANKERPOD_STATE_DIR} is not a mount, so these host keys die with this"
      warn "container and clients will see a changed-key warning after any update."
      warn "Mount a volume there to keep them:  -v clankerpod-state:${CLANKERPOD_STATE_DIR}"
    fi
  else
    log "reusing the SSH host keys in ${key_dir}"
  fi
  log "host key fingerprint: $(ssh-keygen -lf "${key_dir}/ssh_host_ed25519_key.pub" | awk '{print $2}')"

  local keys="${SSH_AUTHORIZED_KEYS:-}"
  if [[ -n "${keys}" ]]; then
    # Accept keys separated by newlines or semicolons.
    printf '%s\n' "${keys}" | tr ';' '\n' | sed '/^[[:space:]]*$/d' \
      > "${USER_HOME}/.ssh/authorized_keys"
    chown "${PUID}:${PGID}" "${USER_HOME}/.ssh/authorized_keys"
    chmod 600 "${USER_HOME}/.ssh/authorized_keys"
    log "installed $(wc -l < "${USER_HOME}/.ssh/authorized_keys") SSH authorized key(s)"
  fi

  local password_auth=no
  if [[ -n "${SSH_PASSWORD:-}" ]]; then
    echo "${USER_NAME}:${SSH_PASSWORD}" | chpasswd
    password_auth=yes
    warn "SSH password authentication is enabled for user '${USER_NAME}'"
  fi

  cat > /etc/ssh/sshd_config.d/00-clankerpod.conf <<EOF
Port ${SSH_PORT}
HostKey ${key_dir}/ssh_host_ed25519_key
HostKey ${key_dir}/ssh_host_rsa_key
PermitRootLogin no
PasswordAuthentication ${password_auth}
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AllowUsers ${USER_NAME}
X11Forwarding yes
PrintMotd no
# Deliberately not LANG or LC_*: the image carries C.UTF-8 and nothing else, so
# accepting a client's en_US.UTF-8 only produces a setlocale warning from every
# shell it starts. TERM and COLORTERM are honoured because they always are.
AcceptEnv TERM COLORTERM NO_COLOR
ClientAliveInterval 30
ClientAliveCountMax 4
EOF

  if [[ ! -s "${USER_HOME}/.ssh/authorized_keys" && "${password_auth}" == "no" ]]; then
    warn "SSH is enabled but has no credentials: set SSH_AUTHORIZED_KEYS or SSH_PASSWORD"
  fi
}

if is_true "${SSH_ENABLE}"; then
  setup_ssh
fi

# ---------------------------------------------------------------------------
# Auth gate
# ---------------------------------------------------------------------------
GATEWAY_BASIC_HASH=""
declare -a OAUTH2_ARGS=()

case "${AUTH_MODE,,}" in
  google|github)
    # Both modes are the same gate — oauth2-proxy in front of Caddy — differing
    # only in the provider, the credentials it reads and what an allow list can
    # be written against. Everything below the provider switch is shared.
    AUTH_PROVIDER="${AUTH_MODE,,}"

    case "${AUTH_PROVIDER}" in
      google) client_id_var=GOOGLE_CLIENT_ID; client_secret_var=GOOGLE_CLIENT_SECRET ;;
      github) client_id_var=GITHUB_CLIENT_ID; client_secret_var=GITHUB_CLIENT_SECRET ;;
    esac

    # oauth2-proxy reads its own OAUTH2_PROXY_* variables directly, so accept
    # either those or the friendlier per-provider names.
    client_id="${!client_id_var:-${OAUTH2_PROXY_CLIENT_ID:-}}"
    # Whichever spelling carries it, the secret goes to oauth2-proxy by file —
    # so it is out of the process list and out of every daemon's environment,
    # and there is only one path to get wrong.
    client_secret="${!client_secret_var:-${OAUTH2_PROXY_CLIENT_SECRET:-}}"
    [[ -n "${client_id}" ]] \
      || die "AUTH_MODE=${AUTH_PROVIDER} requires ${client_id_var} (or OAUTH2_PROXY_CLIENT_ID)"
    [[ -n "${client_secret}" ]] \
      || die "AUTH_MODE=${AUTH_PROVIDER} requires ${client_secret_var} (or OAUTH2_PROXY_CLIENT_SECRET)"

    # Every allow list is normalised before it is counted, because these are
    # the values that decide whether there is a gate at all. `GITHUB_USERS=,`
    # is non-empty as a string and renders no restriction whatsoever, so
    # counting the raw value would accept it as an allow list and then, with
    # --email-domain=* below, hand the container to any GitHub account there
    # is. Count what will actually be rendered, not what was typed.
    allowed_emails="$(clean_list "${ALLOWED_EMAILS:-}")"
    allowed_email_domains="$(clean_list "${ALLOWED_EMAIL_DOMAINS:-}")"
    github_users="$(clean_list "${GITHUB_USERS:-}")"
    github_org="$(clean_list "${GITHUB_ORG:-}")"
    github_team="$(clean_list "${GITHUB_TEAM:-}")"

    # Refuse an open door before doing any other work.
    case "${AUTH_PROVIDER}" in
      google)
        if [[ -z "${allowed_emails}" && -z "${allowed_email_domains}" ]]; then
          die "AUTH_MODE=google requires ALLOWED_EMAILS and/or ALLOWED_EMAIL_DOMAINS, otherwise any Google account on the internet could sign in"
        fi
        ;;
      github)
        # GitHub's allow list is normally written against accounts rather than
        # addresses, so any of five things counts as one.
        if [[ -z "${github_users}" && -z "${github_org}" && -z "${github_team}" \
              && -z "${allowed_emails}" && -z "${allowed_email_domains}" ]]; then
          die "AUTH_MODE=github requires GITHUB_USERS, GITHUB_ORG, GITHUB_TEAM, ALLOWED_EMAILS or ALLOWED_EMAIL_DOMAINS, otherwise any GitHub account on the internet could sign in"
        fi
        ;;
    esac

    cookie_secret="${OAUTH2_PROXY_COOKIE_SECRET:-}"
    if [[ -z "${cookie_secret}" ]]; then
      # Reused across restarts so existing sessions survive.
      secret_dir="${USER_HOME}/.local/state/clankerpod"
      secret_file="${secret_dir}/cookie-secret"
      install -d -m 700 -o "${PUID}" -g "${PGID}" "${secret_dir}"
      if [[ -s "${secret_file}" ]]; then
        cookie_secret="$(< "${secret_file}")"
      else
        cookie_secret="$(rand_secret)"
        printf '%s' "${cookie_secret}" > "${secret_file}"
        chown "${PUID}:${PGID}" "${secret_file}"; chmod 600 "${secret_file}"
        log "generated an OAuth cookie secret (persisted in ${secret_file})"
      fi
    fi

    # oauth2-proxy accepts only 16, 24 or 32 bytes, and says so in a way that
    # sends people looking in the wrong place. Check it here instead.
    cookie_bytes="$(printf '%s' "${cookie_secret}" | python3 -c '
import base64, sys
raw = sys.stdin.buffer.read().strip()
for decode in (base64.urlsafe_b64decode, base64.b64decode):
    try:
        pad = raw + b"=" * (-len(raw) % 4)
        print(len(decode(pad)))
        break
    except Exception:
        continue
else:
    print(len(raw))' 2>/dev/null || printf '%s' "${#cookie_secret}")"
    case "${cookie_bytes}" in
      16|24|32) ;;
      *) die "the OAuth cookie secret decodes to ${cookie_bytes} bytes; oauth2-proxy needs 16, 24 or 32.
       Generate one with:  head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '='" ;;
    esac

    cookie_secure=false
    [[ "${PUBLIC_URL}" == https://* ]] && cookie_secure=true
    if [[ "${cookie_secure}" == "false" && "${PUBLIC_URL}" != http://localhost* && "${PUBLIC_URL}" != http://127.0.0.1* ]]; then
      warn "PUBLIC_URL is not https, so session cookies will be sent in cleartext"
    fi

    OAUTH2_ARGS=(
      --provider="${AUTH_PROVIDER}"
      --http-address="127.0.0.1:${OAUTH2_PROXY_PORT}"
      --reverse-proxy=true
      --client-id="${client_id}"
      --redirect-url="${PUBLIC_URL}/oauth2/callback"
      --upstream="static://202"
      --set-xauthrequest=true
      --skip-provider-button=true
      --cookie-secure="${cookie_secure}"
      --cookie-expire="${AUTH_SESSION_TTL:-168h}"
      --cookie-refresh="${AUTH_SESSION_REFRESH:-1h}"
      --whitelist-domain="$(url_host "${PUBLIC_URL}")"
      --silence-ping-logging=true
      # Only Caddy talks to oauth2-proxy, so only loopback may supply
      # X-Forwarded-* headers.
      --trusted-proxy-ip="127.0.0.1/32"
      --trusted-proxy-ip="::1/128"
    )

    # A cleaned list to one repeated flag.
    add_list_args() {
      local flag="$1" item
      local -a _items=()
      IFS=',' read -ra _items <<<"$2"
      for item in "${_items[@]}"; do
        [[ -n "${item}" ]] && OAUTH2_ARGS+=("${flag}=${item}")
      done
      return 0
    }

    if [[ -n "${allowed_email_domains}" ]]; then
      add_list_args --email-domain "${allowed_email_domains}"
    fi

    if [[ -n "${allowed_emails}" ]]; then
      emails_file="${RUN_DIR}/authenticated-emails"
      tr ',' '\n' <<<"${allowed_emails}" > "${emails_file}"
      chmod 644 "${emails_file}"
      OAUTH2_ARGS+=(--authenticated-emails-file="${emails_file}")
    fi

    case "${AUTH_PROVIDER}" in
      google)
        OAUTH2_ARGS+=(--scope="openid email profile")

        # Optional Google Workspace group restriction.
        if [[ -n "${GOOGLE_GROUPS:-}" ]]; then
          [[ -n "${GOOGLE_ADMIN_EMAIL:-}" ]] || die "GOOGLE_GROUPS requires GOOGLE_ADMIN_EMAIL"
          [[ -n "${GOOGLE_SERVICE_ACCOUNT_JSON:-}" ]] || die "GOOGLE_GROUPS requires GOOGLE_SERVICE_ACCOUNT_JSON (path to the key file)"
          add_list_args --google-group "$(clean_list "${GOOGLE_GROUPS}")"
          OAUTH2_ARGS+=(
            --google-admin-email="${GOOGLE_ADMIN_EMAIL}"
            --google-service-account-json="${GOOGLE_SERVICE_ACCOUNT_JSON}"
          )
        fi
        ;;

      github)
        [[ -n "${github_org}" ]] && OAUTH2_ARGS+=(--github-org="${github_org}")
        # One flag, comma-separated, and it is the whole list. With no
        # GITHUB_ORG the entries have to be spelled `org:team`: oauth2-proxy's
        # hasTeam rejects an unqualified slug outright rather than falling back
        # to matching it, so such a container starts and then turns everyone
        # away. Refuse it here, where the reason is still visible.
        # The two forms are mutually exclusive, and oauth2-proxy matches either
        # literally: with GITHUB_ORG set, hasOrgAndTeam compares each entry
        # against the bare team slug, so a qualified name never matches; with
        # no GITHUB_ORG, hasTeam compares against `org:team` and rejects
        # anything else outright. Either way a wrong shape is a container that
        # starts and turns everyone away, so the shape is checked here.
        if [[ -n "${github_team}" ]]; then
          IFS=',' read -ra _teams <<<"${github_team}"
          for _t in "${_teams[@]}"; do
            if [[ -z "${github_org}" ]]; then
              [[ "${_t}" =~ ^[^:]+:[^:]+$ ]] || die "GITHUB_TEAM=${_t} is not a fully qualified team name.
       With no GITHUB_ORG every entry must be exactly org:team — oauth2-proxy matches that pair
       literally, so anything else lets no one sign in. Set GITHUB_ORG, or spell it acme:${_t#*:}"
            else
              [[ "${_t}" != *:* ]] || die "GITHUB_TEAM=${_t} must be a plain team slug when GITHUB_ORG is set.
       oauth2-proxy compares it against the team name on its own there, so a qualified name never
       matches and no one can sign in. Use GITHUB_TEAM=${_t##*:}, or unset GITHUB_ORG."
            fi
          done
          OAUTH2_ARGS+=(--github-team="${github_team}")
        fi
        [[ -n "${github_users}" ]] && add_list_args --github-user "${github_users}"

        # oauth2-proxy validates the account's email regardless of which
        # GitHub check let it in, and with no email rule of our own that
        # validation would reject everybody. The account restrictions above
        # are the boundary in that case — the check that refused to start
        # guarantees there is one — so say every address is acceptable.
        if [[ -z "${allowed_emails}" && -z "${allowed_email_domains}" ]]; then
          OAUTH2_ARGS+=(--email-domain='*')
        fi

        # The provider's own default, and it has to be: EnrichSession reads
        # /user/orgs and /user/teams on every sign-in, before it looks at any
        # restriction and whether or not one is configured, and both need
        # read:org. Narrowing this to user:email breaks the callback for every
        # deployment — including one restricted only by username or by email.
        OAUTH2_ARGS+=(--scope="user:email read:org")
        ;;
    esac

    # Both by file, always — see where they were resolved above.
    write_gateway_secret() {
      local path="${RUN_DIR}/$1"
      printf '%s' "$2" > "${path}"
      chmod 640 "${path}"
      chown root:"${GATEWAY_GROUP}" "${path}"
    }
    write_gateway_secret client-secret "${client_secret}"
    write_gateway_secret cookie-secret "${cookie_secret}"
    OAUTH2_ARGS+=(
      --client-secret-file="${RUN_DIR}/client-secret"
      --cookie-secret-file="${RUN_DIR}/cookie-secret"
    )
    log "gateway secrets passed by file, so they stay out of the process list"

    # Written one argument per line rather than interpolated into a shell
    # string, so values containing shell metacharacters cannot break quoting.
    printf '%s\n' "${OAUTH2_ARGS[@]}" > "${RUN_DIR}/oauth2-proxy.args"
    chmod 640 "${RUN_DIR}/oauth2-proxy.args"
    chown root:"${GATEWAY_GROUP}" "${RUN_DIR}/oauth2-proxy.args"
    ;;

  basic)
    GATEWAY_USER="${GATEWAY_USER:-dev}"
    if [[ -z "${GATEWAY_PASSWORD:-}" ]]; then
      GATEWAY_PASSWORD="$(rand_secret)"
      log "AUTH_MODE=basic with no GATEWAY_PASSWORD set; generated one for this boot:"
      log "    username: ${GATEWAY_USER}"
      log "    password: ${GATEWAY_PASSWORD}"
    fi
    GATEWAY_BASIC_HASH="$(caddy hash-password --plaintext "${GATEWAY_PASSWORD}")"
    # One `user hash` line per account, indented for the basic_auth block.
    GATEWAY_BASIC_ACCOUNTS="${GATEWAY_USER} ${GATEWAY_BASIC_HASH}"
    ;;

  none)
    warn "AUTH_MODE=none — the gateway on port ${GATEWAY_PORT} is UNAUTHENTICATED."
    warn "Only use this behind your own authenticating proxy, or on a private network."
    ;;

  *)
    die "unknown AUTH_MODE='${AUTH_MODE}' (expected: google, github, basic or none)"
    ;;
esac

# ---------------------------------------------------------------------------
# Caddyfile
# ---------------------------------------------------------------------------
# The environment's own index at /${ENV_PREFIX}/, and the routes to each
# component, are written by clankerpod-components from the same enabled set, so
# the index can only ever list what is actually routed. They are imported below.

render_caddyfile() {
  local f=/etc/caddy/Caddyfile
  mkdir -p /etc/caddy

  local BIND_DIRECTIVE=""
  [[ -n "${GATEWAY_BIND}" ]] && BIND_DIRECTIVE="	bind ${GATEWAY_BIND}
"

  # When GATEWAY_TLS_DOMAIN is set, the gateway Caddy terminates TLS itself —
  # there is no proxy in front — and keeps the certificate on the state volume,
  # so it survives a recreate rather than being re-issued every time. The
  # directory is the gateway's to write; the rest of the state volume is not.
  local TLS_DOMAIN="${GATEWAY_TLS_DOMAIN:-}"
  if [[ -n "${TLS_DOMAIN}" ]]; then
    # The state directory is 0700 root (it holds the SSH host keys), and a
    # named volume keeps whatever mode it was seeded with. The gateway has to
    # pass through it to reach its store, so grant search only: it still
    # cannot list the directory, and ssh/ stays 0700 on its own. Without this
    # Caddy gets EACCES rather than ENOENT on its first read, so it neither
    # loads a certificate nor obtains one ("caching certificate: ...
    # permission denied") and the gateway serves no TLS at all.
    chmod o+x /var/lib/clankerpod
    install -d -m 0700 -o "${GATEWAY_USER_NAME}" -g "${GATEWAY_GROUP}" /var/lib/clankerpod/caddy
  fi

  # Emits the authentication gate for one site block. $1 is the origin that
  # unauthenticated visitors are sent back to after signing in.
  emit_auth_gate() {
    local origin="$1"
    case "${AUTH_MODE,,}" in
      google|github)
        cat <<EOF
			forward_auth 127.0.0.1:${OAUTH2_PROXY_PORT} {
				uri /oauth2/auth
				copy_headers X-Auth-Request-User X-Auth-Request-Email X-Auth-Request-Preferred-Username

				@unauthorized status 401 403
				handle_response @unauthorized {
					redir * ${PUBLIC_URL}/oauth2/start?rd=${origin}{http.request.orig_uri}
				}
			}
EOF
        ;;
      basic)
        cat <<EOF
			basic_auth {
				${GATEWAY_BASIC_ACCOUNTS}
			}
EOF
        ;;
    esac
  }

  emit_oauth_endpoints() {
    case "${AUTH_MODE,,}" in google|github) ;; *) return 0 ;; esac
    cat <<EOF

		# oauth2-proxy owns the sign-in endpoints. Deliberately NOT under
		# /${ENV_PREFIX}/: this is the path the registered redirect URI already
		# points at, and moving it would invalidate every existing OAuth client
		# configuration for no gain.
		handle /oauth2/* {
			reverse_proxy 127.0.0.1:${OAUTH2_PROXY_PORT} {
				header_up X-Real-IP {remote_host}
			}
		}
EOF
  }

  {
    echo "{"
    echo "	admin unix//var/lib/caddy/admin.sock|0600"
    if [[ -n "${TLS_DOMAIN}" ]]; then
      # Automatic HTTPS stays on so Caddy provisions and renews the certificate;
      # the ACME account email and the persistent store go alongside it.
      [[ -n "${ACME_EMAIL:-}" ]] && printf '\temail %s\n' "${ACME_EMAIL}"
      printf '\tstorage file_system {\n\t\troot /var/lib/clankerpod/caddy\n\t}\n'
    else
      # A proxy in front terminates TLS, or there is none; either way the
      # listener is plain HTTP, so keep Caddy from trying to certify it.
      echo "	auto_https off"
    fi
    cat <<EOF
	log {
		output stderr
		format console
		level ${GATEWAY_LOG_LEVEL:-INFO}
	}
}

# ---------------------------------------------------------------------------
# The gateway itself, written once as a snippet and imported by whichever site
# blocks are live below. Everything this image serves for itself is under
# /${ENV_PREFIX}/, so the handler at / owns its whole path space and can be
# given away to whatever the workspace is running. Two things sit outside the
# prefix, both deliberately: /oauth2/* (see below) and /${USER_WEB_PATH}*
# (pitchfork validates its web path as a single path segment, so it cannot be
# nested).
# ---------------------------------------------------------------------------
(gateway) {
	route {
		handle /${HEALTH_PATH} {
			respond "ok" 200
		}
EOF

    emit_oauth_endpoints

    echo
    echo "		route {"
    emit_auth_gate "${PUBLIC_URL}"

    cat <<EOF

			# The environment's index: what is running and where to find it.
			redir /${ENV_PREFIX} /${ENV_PREFIX}/
			handle /${ENV_PREFIX}/ {
				root * /opt/clankerpod/web
				rewrite * /index.html
				file_server
			}

			# Each component's own route, from its clankerpod-component.toml.
			# Rewritten whenever a component is installed, and reloaded live.
			import ${RUN_DIR}/caddy/routes.caddy
EOF

    if is_true "${USER_SUPERVISOR_ENABLE}" && is_true "${USER_WEB_ENABLE}"; then
      cat <<EOF

			# pitchfork's web UI for the user's own daemons. It cannot live
			# under /${ENV_PREFIX}/ — PITCHFORK_WEB_PATH is validated as a
			# single [A-Za-z0-9_-] segment and baked into a <base href> — so it
			# keeps a top-level path and the prefix redirects to it. Its
			# document is at /${USER_WEB_PATH} with no trailing slash, so a
			# stray slash goes back to it.
			redir /${ENV_PREFIX}/daemons /${USER_WEB_PATH}
			redir /${ENV_PREFIX}/daemons/ /${USER_WEB_PATH}
			redir /${USER_WEB_PATH}/ /${USER_WEB_PATH}
			handle /${USER_WEB_PATH}* {
				reverse_proxy 127.0.0.1:${USER_WEB_PORT}
			}

			# Its logo is a hard-coded absolute /img/logo.png in the JS bundle,
			# which ignores the <base href> and escapes the prefix. That is a
			# path a real application may well want, so it is matched only when
			# the request came from the daemons UI; everything else asking for
			# /img/logo.png falls through to whatever is at /. If a referrer
			# policy strips the path, the daemons UI loses its logo and nothing
			# else — the right way for this to fail.
			@${USER_WEB_PATH}_logo {
				path /img/logo.png
				expression {http.request.header.Referer}.contains("/${USER_WEB_PATH}")
			}
			handle @${USER_WEB_PATH}_logo {
				rewrite * /${USER_WEB_PATH}/img/logo.png
				reverse_proxy 127.0.0.1:${USER_WEB_PORT}
			}
EOF
    fi

    cat <<EOF

			# Nothing else under the reserved prefix exists. Answer for it here
			# rather than letting it fall through, so / never sees a request
			# that was addressed to the environment.
			handle /${ENV_PREFIX}/* {
				respond "no such service — see /${ENV_PREFIX}/ for what this environment serves" 404
			}
EOF
    # Everything else is /: a component that serves it, PRIMARY_COMMAND, or
    # whatever the workspace runs on PRIMARY_PORT. When nothing is supervised
    # there, errors.caddy shows the index in place of a bare 502.
    cat <<EOF

			import ${RUN_DIR}/caddy/root.caddy
		}
	}

	import ${RUN_DIR}/caddy/errors.caddy
}
EOF

    # The live site blocks, each importing the gateway snippet above. In TLS
    # mode the public name serves 443 (and 80, for the ACME challenge and the
    # http->https redirect), while a loopback listener on ${GATEWAY_PORT}
    # answers the container's own health probe and anything else inside the
    # container. Otherwise one listener on ${GATEWAY_PORT}, bound as
    # GATEWAY_BIND asks, is the whole of it.
    if [[ -n "${TLS_DOMAIN}" ]]; then
      echo
      echo "${TLS_DOMAIN} {"
      if [[ "${TLS_DOMAIN}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        cat <<EOF
	# Let's Encrypt certifies an IP address only on its six-day profile;
	# Caddy renews it well before then.
	tls {
		issuer acme {
			profile shortlived
		}
	}
EOF
      fi
      echo "	import gateway"
      echo "}"
      echo
      echo "http://127.0.0.1:${GATEWAY_PORT} {"
      echo "	import gateway"
      echo "}"
    else
      echo
      echo ":${GATEWAY_PORT} {"
      printf '%s' "${BIND_DIRECTIVE}"
      echo "	import gateway"
      echo "}"
    fi
  } > "${f}"

  chmod 640 "${f}"
  chown root:"${GATEWAY_GROUP}" "${f}"
  caddy fmt --overwrite "${f}" >/dev/null 2>&1 || true
}

render_caddyfile

# The components: everything above that depends on which are enabled. Writes the
# imports, the index, /etc/environment, the profile snippet and the links into
# the home volume. A built-in that is missing or broken is fatal; one of the
# user's own that is broken is skipped with a warning.
"${COMPONENTS_TOOL}" reconcile --boot || die "the components could not be set up (see above)"
caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1 \
  || { caddy validate --config /etc/caddy/Caddyfile; die "generated Caddyfile is invalid (see above)"; }
log "gateway configuration written to /etc/caddy/Caddyfile"
# Whether / is supervised, now that it is known what serves it.
PRIMARY_SUPERVISED="$(jq -r 'if .root.kind == "none" then "false" else "true" end' "${RUN_DIR}/components.json")"
echo "PRIMARY_SUPERVISED=${PRIMARY_SUPERVISED}" >> "${RUN_DIR}/env"

# ---------------------------------------------------------------------------
# mise: the agent tools, and any extra global tools
# ---------------------------------------------------------------------------
# The image's own node and dufs are locked in /opt/mise and read as shared
# installs. Everything else mise installs — the agent tools below, and anything
# declared with `mise use -g` — goes into the home volume, so it persists, and
# only has to be fetched again when the volume is new.
gosu_run() { setpriv --reuid "${PUID}" --regid "${PGID}" --init-groups --inh-caps=-all "$@"; }
mise_user() {
  gosu_run env HOME="${USER_HOME}" MISE_DATA_DIR="${MISE_DATA_DIR}" \
    MISE_SHARED_INSTALL_DIRS=/opt/mise/installs \
    MISE_CONFIG_DIR="${USER_HOME}/.config/mise" "$@"
}

# What to install was linked into ~/.config/mise/conf.d by the reconcile above:
# the tools every environment gets (mise.d, as clankerpod--<name>.toml), and each
# enabled component's mise.toml (as clankerpod-<name>.toml). Those links are the
# image's, not yours, and are rewritten every start, so disabling a component
# stops its tools being kept current. To pin a version, declare the tool in
# ~/.config/mise/config.toml, which takes precedence over anything in conf.d.

# Install what the volume declares, then move each tool to the newest version it
# allows. Tools the image itself declares (/etc/mise/config.toml) are left to the
# image: they are locked on purpose, and a rebuild is how they move. Each tool is handled on its own, so
# one that cannot be fetched blocks neither the others nor their upgrades.
log "installing and upgrading mise tools (${USER_HOME}/.config/mise)"
# Without a network mise retries for minutes before giving up, and the gateway
# would wait on it. Ask the npm registry once, briefly: if it does not answer, the
# npm-backed tools are skipped and whatever is already in the volume is used.
npm_registry="${npm_config_registry:-${NPM_CONFIG_REGISTRY:-https://registry.npmjs.org/}}"
npm_up=true
if ! curl -fsS --max-time 8 -o /dev/null "${npm_registry}" 2>/dev/null; then
  npm_up=false
  warn "the npm registry (${npm_registry}) is unreachable; skipping npm-backed mise tools and using what is installed"
fi
# One "<tool> <installed>" line per tool declared outside the image's own config.
mapfile -t declared < <(mise_user mise ls --json 2>/dev/null \
  | jq -r 'to_entries[] | select(any(.value[]; (.source.path // "") != "/etc/mise/config.toml")) | "\(.key) \(all(.value[]; .installed))"' 2>/dev/null)
for entry in "${declared[@]}"; do
  tool="${entry% *}"; present="${entry##* }"
  [[ "${tool}" == npm:* ]] && ! "${npm_up}" && continue
  if [[ "${present}" != true ]]; then
    # A registry or CDN hiccup fails an install that works a moment later, and a
    # tool that is missing at start stays missing until the next restart. So try
    # a few times, and keep the last error for the log instead of discarding it.
    # Only quick failures are retried: an attempt that hangs to its timeout is
    # not tried again, which keeps the added wait small.
    installed=false
    started=${SECONDS}
    for attempt in 1 2 3; do
      if install_err=$(mise_user timeout 300 mise install --yes "${tool}" 2>&1); then
        installed=true
        break
      fi
      (( attempt < 3 && SECONDS - started < 20 )) || break
      { warn "installing mise tool ${tool} failed (attempt ${attempt}/3); retrying"; sleep $(( attempt * 5 )); }
    done
    "${installed}" || { warn "could not install mise tool ${tool}: $(tail -n 5 <<<"${install_err}")"; continue; }
  fi
  mise_user timeout 300 mise upgrade --yes "${tool}" >/dev/null 2>&1 \
    || warn "could not upgrade mise tool ${tool}; using what is installed"
done
mise_user mise reshim >/dev/null 2>&1 || true

if [[ -n "${MISE_TOOLS:-}" ]]; then
  log "installing mise tools: ${MISE_TOOLS}"
  # --yes explicitly: MISE_YES is a build-time ARG and is deliberately not in
  # the image's environment, so nothing here inherits a blanket "trust it".
  # shellcheck disable=SC2086
  mise_user mise use -g --yes ${MISE_TOOLS} \
    || warn "mise failed to install one or more of: ${MISE_TOOLS}"
  mise_user mise reshim || true
fi

# ---------------------------------------------------------------------------
# Daemon definitions for pitchfork
#
# pitchfork runs as PID 1 in container mode. `depends` + `ready_*` replace the
# hand-rolled wait loops a flat supervisor needs, so each service only starts
# once the things it needs are actually accepting connections.
# ---------------------------------------------------------------------------
render_pitchfork() {
  local f="${PITCHFORK_CONFIG_DIR}/config.toml"

  # One daemon block. $1 name, $2 run command, rest = extra TOML lines.
  emit_daemon() {
    local name="$1" run="$2"; shift 2
    printf '\n[daemons.%s]\n' "${name}"
    printf 'run = "%s"\n' "${run}"
    printf 'boot_start = true\n'
    local line
    for line in "$@"; do printf '%s\n' "${line}"; done
  }

  {
    cat <<EOF
# Generated by /usr/local/bin/entrypoint.sh — edits here are lost on restart.

[settings.supervisor]
container = true

[settings.general]
log_level = "${PITCHFORK_LOG_LEVEL:-info}"
# Pitchfork's own pitchfork.log is append-only and never pruned; keep it to the
# things worth reading.
log_file_level = "warn"

[settings.logs]
# The container's log driver stamps its own timestamps.
timestamp = false
${pf_retention}
# Inherited by every daemon below.
[env]
PITCHFORK_LOG_LINE_RETENTION = "${LOG_RETENTION_LINES}"
PITCHFORK_LOG_TIME_RETENTION = "${LOG_RETENTION_DAYS}d"
PITCHFORK_LOG_FILE_LEVEL = "warn"
HOME = "${USER_HOME}"
USER = "${USER_NAME}"
DISPLAY = "${DESKTOP_DISPLAY}"
XAUTHORITY = "${XAUTHORITY_FILE}"
XDG_RUNTIME_DIR = "${XDG_RUNTIME_DIR}"
TZ = "${TZ}"
WORKSPACE_DIR = "${WORKSPACE_DIR}"
DESKTOP_DISPLAY = "${DESKTOP_DISPLAY}"
DESKTOP_RESOLUTION = "${DESKTOP_RESOLUTION}"
SELKIES_SUBFOLDER = "/${DESKTOP_PATH}"
TTYD_WRITABLE = "${TTYD_WRITABLE}"
TTYD_PATH = "${TTYD_PATH}"
DUFS_PATH = "${DUFS_PATH}"
DUFS_ROOT = "${DUFS_ROOT}"
EOF

    # Must stay directly under [env]: in TOML everything after a table header
    # belongs to that table, and emit_daemon opens [daemons.*] below.
    if is_true "${DOCKER_ROOTLESS_ENABLE}"; then
      printf 'DOCKER_HOST = "%s"\n' "${DOCKER_ROOTLESS_HOST}"
      printf 'DOCKER_ROOTLESS_DATA_ROOT = "%s"\n' "${DOCKER_ROOTLESS_DATA_ROOT}"
      if [[ -n "${DOCKER_ROOTLESS_ARGS:-}" ]]; then
        printf 'DOCKER_ROOTLESS_ARGS = "%s"\n' "${DOCKER_ROOTLESS_ARGS}"
      fi
    fi

    if is_true "${SSH_ENABLE}"; then
      emit_daemon sshd "/usr/sbin/sshd -D -e" \
        'retry = true' \
        "ready_port = ${SSH_PORT}"
    fi

    # The desktop itself is the user's (the desktop component's daemons), but
    # the system bus it talks to has to be root's.
    if is_true "${DESKTOP_ENABLE}"; then
      emit_daemon dbus "/opt/clankerpod/bin/run-dbus" \
        'retry = true' \
        'ready_cmd = "test -S /run/dbus/system_bus_socket"'
    fi

    # Caddy is a proxy: it does not need its upstreams to exist at startup, and
    # the primary service lives in another supervisor entirely.
    local caddy_deps=''
    case "${AUTH_MODE,,}" in google|github)
      emit_daemon oauth2-proxy "/opt/clankerpod/bin/run-oauth2-proxy" \
        "user = \"${GATEWAY_USER_NAME}\"" \
        'retry = true' \
        "ready_http = { url = \"http://127.0.0.1:${OAUTH2_PROXY_PORT}/ping\", timeout = \"60s\" }"
      caddy_deps='depends = ["oauth2-proxy"]'
      ;;
    esac

    emit_daemon caddy "/usr/local/bin/caddy run --config /etc/caddy/Caddyfile" \
      "user = \"${GATEWAY_USER_NAME}\"" \
      "${caddy_deps}" \
      'retry = true' \
      'env = { HOME = "/var/lib/caddy", XDG_CONFIG_HOME = "/var/lib/caddy", XDG_DATA_HOME = "/var/lib/caddy" }' \
      "ready_http = { url = \"http://127.0.0.1:${GATEWAY_PORT}/${HEALTH_PATH}\", timeout = \"60s\" }"

    if is_true "${USER_SUPERVISOR_ENABLE}"; then
      # It runs the provision scripts before it starts, and those may clone
      # repositories, so give it time: every script its whole allowance, and
      # the supervisor itself the old 900s on top. Running out would restart it
      # and run the scripts all over again.
      [[ "${PROVISION_TIMEOUT:-900}" =~ ^[0-9]+$ ]] \
        || die "PROVISION_TIMEOUT=${PROVISION_TIMEOUT} must be a whole number of seconds"
      local scripts=(/etc/clankerpod/provision.d/*) n_scripts=0 script
      for script in "${scripts[@]}"; do [[ -f "${script}" ]] && n_scripts=$((n_scripts + 1)); done
      local user_sup_wait=$(( 900 + n_scripts * ${PROVISION_TIMEOUT:-900} ))
      local user_sup_ready="ready_cmd = { run = \"true\", timeout = \"5s\" }"
      if is_true "${USER_WEB_ENABLE}"; then
        user_sup_ready="ready_port = { port = ${USER_WEB_PORT}, timeout = \"${user_sup_wait}s\" }"
      fi
      # Each component's [env] goes here, on the user's supervisor alone, so
      # its daemons inherit it and the system's never see it: a component must
      # not be able to reconfigure oauth2-proxy or Caddy.
      local comp_env
      comp_env="$("${COMPONENTS_TOOL}" env-toml)"
      emit_daemon user-supervisor "/opt/clankerpod/bin/run-user-supervisor" \
        "user = \"${USER_NAME}\"" \
        "dir = \"${WORKSPACE_DIR}\"" \
        'retry = true' \
        "${user_sup_ready}" \
        "env = { PITCHFORK_STATE_DIR = \"${XDG_RUNTIME_DIR}/pitchfork\"${comp_env:+, ${comp_env}} }"
    fi

    # pitchfork captures each daemon's output into its own log store rather than
    # the container's stdout. This forwards both supervisors' to PID 1's stdout
    # so `docker logs` and the container log driver still see everything.
    emit_daemon zz-log-forward "/opt/clankerpod/bin/log-forward" \
      'retry = true'
  } > "${f}"

  chmod 600 "${f}"
  log "daemon definitions written to ${f}"
}

render_pitchfork

# SQLite never hands deleted pages back, so pruning alone leaves logs.db at its
# peak size. Make the store shrink as it is pruned, before pitchfork opens it.
/opt/clankerpod/bin/compact-pf-logs "${PITCHFORK_STATE_DIR}/logs" \
  || warn "could not compact the pitchfork log store; its disk use is unbounded"

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
log "----------------------------------------------------------------"
log " components  : $(jq -r '[.components[].name] | join(", ") | if . == "" then "none" else . end' "${RUN_DIR}/components.json")"
log " gateway     : ${PUBLIC_URL}  (listening on ${GATEWAY_BIND:-0.0.0.0}:${GATEWAY_PORT})"
log " auth mode   : ${AUTH_MODE}"
"${COMPONENTS_TOOL}" urls 2>/dev/null | sed 's/^/ /' | while IFS= read -r line; do log "${line}"; done
log " workspace   : ${WORKSPACE_DIR}"
log "----------------------------------------------------------------"

# The gateway's credentials are in root-owned files by now, and oauth2-proxy
# reads them from there. Leaving them in the environment would hand them to every
# daemon — including the OpenCode server, whose whole job is running code the
# agent was asked to run. A prompt injection or a hostile postinstall could then
# read them straight out of /proc/self/environ.
unset GOOGLE_CLIENT_SECRET GOOGLE_CLIENT_SECRET_FILE \
      GITHUB_CLIENT_SECRET GITHUB_CLIENT_SECRET_FILE \
      GATEWAY_PASSWORD GATEWAY_PASSWORD_FILE \
      OAUTH2_PROXY_COOKIE_SECRET OAUTH2_PROXY_CLIENT_SECRET \
      SMB_PASSWORD SMB_PASSWORD_FILE

# exec keeps PID 1, which is what pitchfork's container mode needs.
exec "$@"
