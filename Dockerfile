# syntax=docker/dockerfile:1.7
#
# clankerpod — a ready-to-use, browser-reachable agent workstation image.
#
#   * a preset (CLANKERPOD_PRESET): OpenCode v2 by default, or none (vanilla)
#   * SSH server
#   * XFCE desktop on a virtual display, reachable over noVNC
#   * ttyd, serving a login shell in the browser
#   * Google or GitHub sign-in (oauth2-proxy) in front of all of it, via Caddy
#   * mise as the language/tool manager; each component's agent tools are
#     installed through it into the home volume at start, not baked in
#   * system Chromium, wired to the virtual display (bring your own browser
#     automation tool — nothing is installed by default)
#
FROM debian:trixie-slim

ARG TARGETARCH

# Pinned versions for the components we fetch outside apt.
ARG TTYD_VERSION=1.7.7
ARG PITCHFORK_VERSION=2.22.0
ARG OAUTH2_PROXY_VERSION=7.15.4
ARG CADDY_VERSION=2.11.4
# Engine + rootless helpers + the compose plugin, for the docker component.
ARG DOCKER_VERSION=29.7.2
ARG DOCKER_COMPOSE_VERSION=5.5.0

ARG USER_NAME=dev
ARG USER_UID=1000
ARG USER_GID=1000

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

# ---------------------------------------------------------------------------
# Base system: dev tooling, SSH, X11 + XFCE, noVNC, Chromium.
# ---------------------------------------------------------------------------
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update && apt-get install -y --no-install-recommends \
      # core
      ca-certificates curl wget gnupg git git-lfs jq unzip zip xz-utils bzip2 \
      sudo procps psmisc iproute2 iputils-ping net-tools \
      less nano vim-tiny ripgrep fd-find bash-completion locales tzdata libcap2-bin \
      fastfetch btop ncdu \
      build-essential pkg-config libssl-dev zlib1g-dev \
      # ssh
      openssh-server openssh-client mosh \
      # x11 / desktop
      xvfb x11vnc x11-utils x11-xserver-utils xauth \
      dbus dbus-x11 dbus-daemon dbus-system-bus-common dbus-user-session \
      xfce4-session xfwm4 xfdesktop4 xfce4-panel xfce4-terminal xfce4-appfinder \
      xfce4-settings thunar mousepad \
      # web vnc
      novnc websockify \
      # fonts — Liberation is the desktop's default family (see /etc/fonts/local.conf).
      # fonts-noto-core covers broad Unicode incl. the loopless Noto Sans Thai;
      # the looped Thai (Noto Sans Thai Looped) is vendored via rootfs instead,
      # because Debian's 2020 build drops stacked tone marks — see local.conf.
      fonts-liberation fonts-noto-core fonts-noto-color-emoji fonts-dejavu-core \
      # browser on the desktop, and for whatever browser tool you install
      chromium chromium-sandbox \
      # rootless docker: subuid mapping, its network and storage helpers.
      # Inert unless the docker component is listed.
      uidmap slirp4netns fuse-overlayfs iptables nftables \
    # Generate en_US.UTF-8 as well as the default C.UTF-8. mosh-client forwards
    # the client's locale to the session, and en_US.UTF-8 is what the common
    # clients send; with it generated a mosh session is quiet and keeps the
    # locale the client asked for, instead of warning that it does not exist.
    && sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen \
    && locale-gen \
    && rm -rf /var/lib/apt/lists/*

# ---------------------------------------------------------------------------
# Third-party static binaries (pitchfork, ttyd, oauth2-proxy, caddy).
# ---------------------------------------------------------------------------
RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) TTYD_ARCH=x86_64; GO_ARCH=amd64; RUST_ARCH=x86_64 ;; \
      arm64) TTYD_ARCH=aarch64; GO_ARCH=arm64; RUST_ARCH=aarch64 ;; \
      *) echo "unsupported TARGETARCH=${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    \
    curl -fsSL "https://github.com/jdx/pitchfork/releases/download/v${PITCHFORK_VERSION}/pitchfork-${RUST_ARCH}-unknown-linux-gnu.tar.gz" \
      | tar -xz -C /usr/local/bin pitchfork; \
    chmod +x /usr/local/bin/pitchfork; \
    \
    curl -fsSL -o /usr/local/bin/ttyd \
      "https://github.com/tsl0922/ttyd/releases/download/${TTYD_VERSION}/ttyd.${TTYD_ARCH}"; \
    chmod +x /usr/local/bin/ttyd; \
    \
    curl -fsSL -o /tmp/oauth2-proxy.tar.gz \
      "https://github.com/oauth2-proxy/oauth2-proxy/releases/download/v${OAUTH2_PROXY_VERSION}/oauth2-proxy-v${OAUTH2_PROXY_VERSION}.linux-${GO_ARCH}.tar.gz"; \
    tar -xzf /tmp/oauth2-proxy.tar.gz -C /tmp; \
    mv /tmp/oauth2-proxy-v${OAUTH2_PROXY_VERSION}.linux-${GO_ARCH}/oauth2-proxy /usr/local/bin/oauth2-proxy; \
    chmod +x /usr/local/bin/oauth2-proxy; \
    \
    curl -fsSL -o /tmp/caddy.tar.gz \
      "https://github.com/caddyserver/caddy/releases/download/v${CADDY_VERSION}/caddy_${CADDY_VERSION}_linux_${GO_ARCH}.tar.gz"; \
    tar -xzf /tmp/caddy.tar.gz -C /tmp caddy; \
    mv /tmp/caddy /usr/local/bin/caddy; \
    chmod +x /usr/local/bin/caddy; \
    \
    rm -rf /tmp/oauth2-proxy* /tmp/caddy*; \
    pitchfork --version; ttyd --version; oauth2-proxy --version; caddy version

# ---------------------------------------------------------------------------
# Docker engine, rootless helpers and the compose plugin.
#
# Present in the image but never started unless the docker component is listed,
# because a rootless daemon needs the host to relax the container's sandbox —
# see AGENTS.md. The engine runs as the dev user, under their own supervisor.
# ---------------------------------------------------------------------------
RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) DOCKER_ARCH=x86_64 ;; \
      arm64) DOCKER_ARCH=aarch64 ;; \
      *) echo "unsupported TARGETARCH=${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    \
    # dockerd, containerd, runc, the CLI and docker-proxy.
    curl -fsSL -o /tmp/docker.tgz \
      "https://download.docker.com/linux/static/stable/${DOCKER_ARCH}/docker-${DOCKER_VERSION}.tgz"; \
    # rootlesskit and the dockerd-rootless.sh wrapper.
    curl -fsSL -o /tmp/docker-rootless.tgz \
      "https://download.docker.com/linux/static/stable/${DOCKER_ARCH}/docker-rootless-extras-${DOCKER_VERSION}.tgz"; \
    tar -xzf /tmp/docker.tgz -C /tmp; \
    tar -xzf /tmp/docker-rootless.tgz -C /tmp; \
    install -m0755 /tmp/docker/* /usr/local/bin/; \
    install -m0755 /tmp/docker-rootless-extras/* /usr/local/bin/; \
    \
    # The compose plugin. `docker compose` is how most people will actually
    # bring a database up, so it ships alongside the engine.
    install -d /usr/local/lib/docker/cli-plugins; \
    curl -fsSL -o /usr/local/lib/docker/cli-plugins/docker-compose \
      "https://github.com/docker/compose/releases/download/v${DOCKER_COMPOSE_VERSION}/docker-compose-linux-${DOCKER_ARCH}"; \
    chmod +x /usr/local/lib/docker/cli-plugins/docker-compose; \
    \
    rm -rf /tmp/docker.tgz /tmp/docker-rootless.tgz /tmp/docker /tmp/docker-rootless-extras; \
    dockerd --version; rootlesskit --version; docker compose version

# ---------------------------------------------------------------------------
# Selkies, the alternative web desktop (DESKTOP_BACKEND=selkies).
#
# From PyPI rather than the project's .deb: the wheels are published for amd64
# and arm64 (pixelflux and pcmflux, the native capture and encode halves, are
# manylinux_2_28 wheels), and they install into a venv of their own that
# nothing else on the system depends on. Inert unless desktop-selkies is listed.
# ---------------------------------------------------------------------------
ARG SELKIES_VERSION=2.0.0
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    set -eux; \
    apt-get update && apt-get install -y --no-install-recommends \
      python3 python3-venv pulseaudio pulseaudio-utils x11-xserver-utils libxcb-shm0 \
    && python3 -m venv /opt/selkies \
    && /opt/selkies/bin/pip install --no-cache-dir "selkies==${SELKIES_VERSION}" \
    && /opt/selkies/bin/selkies --help >/dev/null \
    && rm -rf /var/lib/apt/lists/*

# ---------------------------------------------------------------------------
# Samba, for the smb component: the workspace as an SMB share. Run by the dev
# user with a config of its own, so Debian's service setup is never used.
# Inert unless the component is listed.
# ---------------------------------------------------------------------------
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    set -eux; \
    apt-get update && apt-get install -y --no-install-recommends samba \
    && /usr/sbin/smbd --version \
    && rm -rf /var/lib/apt/lists/*

# ---------------------------------------------------------------------------
# mise (installed system-wide, shims exposed on PATH for every login shell).
# ---------------------------------------------------------------------------
ENV MISE_DATA_DIR=/opt/mise \
    MISE_CONFIG_DIR=/etc/mise \
    MISE_STATE_DIR=/opt/mise/state \
    MISE_CACHE_DIR=/opt/mise/cache

# Auto-answer mise's prompts while building, and *only* while building. As an
# ENV this persisted into the image, where it silently auto-trusts any
# mise.toml mise is asked to read -- so a repository the agent had just cloned
# could set environment variables for every tool run inside it, which is the
# exact thing `mise trust` exists to gate. ARG is exposed to RUN but not kept
# in the image, which is the scope wanted here. Runtime callers that need it
# pass --yes explicitly (see entrypoint.sh).
ARG MISE_YES=1

RUN curl -fsSL https://mise.run | MISE_INSTALL_PATH=/usr/local/bin/mise sh \
    && mkdir -p /opt/mise /etc/mise \
    && mise --version

# ---------------------------------------------------------------------------
# Unprivileged user.
# ---------------------------------------------------------------------------
RUN set -eux; \
    groupadd -g "${USER_GID}" "${USER_NAME}"; \
    useradd -m -u "${USER_UID}" -g "${USER_GID}" -s /bin/bash "${USER_NAME}"; \
    usermod -aG audio,video "${USER_NAME}"; \
    echo "${USER_NAME} ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/90-${USER_NAME}; \
    chmod 0440 /etc/sudoers.d/90-${USER_NAME}; \
    visudo -cf /etc/sudoers.d/90-${USER_NAME}; \
    mkdir -p /workspace && chown "${USER_UID}:${USER_GID}" /workspace; \
    \
    # The two network-facing proxies get their own unprivileged, shell-less
    # account. It deliberately has no sudo, so a hole in the edge does not
    # hand over the dev user's root.
    groupadd --system gateway; \
    useradd --system --gid gateway --no-create-home \
            --shell /usr/sbin/nologin gateway

# Declared and checksum-locked in the repo; see mise/config.toml.
COPY mise/config.toml mise/mise.lock /etc/mise/

RUN chown -R "${USER_UID}:${USER_GID}" /opt/mise /etc/mise

ENV USER_NAME=${USER_NAME} \
    HOME=/home/${USER_NAME} \
    PATH=/opt/mise/shims:/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin

# ---------------------------------------------------------------------------
# Node and dufs (via mise), installed as the user.
#
# The agent tools are deliberately not here. They move faster than this image
# does, so the enabled components' tools are installed into the home volume at
# first start and upgraded at every start; see rootfs/opt/clankerpod/components
# and the entrypoint.
# ---------------------------------------------------------------------------
USER ${USER_NAME}
WORKDIR /home/${USER_NAME}

RUN set -eux; \
    # Installs the versions pinned in mise.lock and verifies their checksums,
    # rather than resolving whatever is newest at build time.
    mise install; \
    mise x -- node --version; \
    rm -rf "${HOME}/.npm" "${HOME}/.cache" /opt/mise/cache

USER root

# ---------------------------------------------------------------------------
# Runtime scripts, service launchers and shell integration.
# ---------------------------------------------------------------------------
COPY rootfs/ /

RUN set -eux; \
    chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/clankerpod /opt/clankerpod/bin/*; \
    chmod +x /opt/clankerpod/components/opencode/run /opt/clankerpod/components/smb/run; \
    # Register the vendored font (Noto Sans Thai Looped) in the fontconfig cache
    # so fc-match resolves it without rebuilding the cache at first use.
    fc-cache -f; \
    # Where compose `configs:` put the operator's startup scripts.
    install -d -m 755 /etc/clankerpod/provision.d; \
    # Debian's /etc/bash.bashrc is what an interactive non-login shell reads —
    # a terminal on the desktop, or `docker exec -it`. It does not source
    # profile.d, so wire mise's shims in from here too.
    printf '\n%s\n%s\n' \
      '# mise: shims on PATH for interactive shells' \
      '[ -r /etc/clankerpod/mise-activate.sh ] && . /etc/clankerpod/mise-activate.sh' \
      >> /etc/bash.bashrc; \
    mkdir -p /var/run/sshd /run/dbus /var/lib/caddy /var/lib/pitchfork /opt/clankerpod/pitchfork; \
    # openssh-server's postinst generated host keys while this image was being
    # built. Shipping them would give every deployment — and anyone who pulls
    # the image — the same private key, so throw them away and let the
    # entrypoint generate a persistent set per deployment instead.
    # Debian's sshd_config accepts LANG and LC_* from the client, and AcceptEnv
    # lines accumulate across files, so the drop-in the entrypoint writes cannot
    # take that back. The image has one locale, C.UTF-8; a forwarded en_US.UTF-8
    # makes every shell warn about setlocale. Remove the line here.
    sed -i '/^AcceptEnv /d' /etc/ssh/sshd_config; \
    rm -f /etc/ssh/ssh_host_*; \
    install -d -m 0700 /var/lib/clankerpod; \
    chown -R gateway:gateway /var/lib/caddy; \
    # Lets the unprivileged gateway user bind low ports if GATEWAY_PORT is one.
    setcap cap_net_bind_service=+ep /usr/local/bin/caddy || true; \
    install -d -m 1777 /tmp/.X11-unix /tmp/.ICE-unix; \
    mkdir -p /home/${USER_NAME}/.config/opencode \
             /home/${USER_NAME}/.local/share/opencode \
             /home/${USER_NAME}/.local/bin \
             /home/${USER_NAME}/.ssh \
             /home/${USER_NAME}/Desktop; \
    chmod 700 /home/${USER_NAME}/.ssh; \
    chown -R ${USER_UID}:${USER_GID} /home/${USER_NAME}; \
    # A skeleton of just the state dirs, so mounting empty volumes over them
    # still behaves like a fresh install.
    mkdir -p /opt/clankerpod/skel; \
    for p in .bashrc .profile .config .local; do \
      [ -e "/home/${USER_NAME}/$p" ] || continue; \
      cp -a "/home/${USER_NAME}/$p" /opt/clankerpod/skel/; \
    done; \
    du -sh /opt/clankerpod/skel

# ---------------------------------------------------------------------------
# Default runtime configuration. Everything here is overridable with -e.
# ---------------------------------------------------------------------------
ENV TZ=UTC \
    GATEWAY_PORT=8080 \
    AUTH_MODE=google \
    PUBLIC_URL=http://localhost:8080 \
    SSH_ENABLE=true \
    SSH_PORT=22 \
    DESKTOP_RESOLUTION=1920x1080x24 \
    DESKTOP_DISPLAY=:1 \
    TTYD_WRITABLE=true \
    USER_SUPERVISOR_ENABLE=true \
    USER_WEB_ENABLE=true \
    USER_WEB_PORT=4747 \
    USER_WEB_PATH=pitchfork \
    CLANKERPOD_STATE_DIR=/var/lib/clankerpod \
    MISE_CONFIG_DIR=/home/dev/.config/mise \
    # From here on, mise installs into the home volume, and /opt/mise — the
    # image's own node and dufs — is read as a shared, read-only install dir.
    MISE_DATA_DIR=/home/dev/.local/share/mise \
    MISE_SHARED_INSTALL_DIRS=/opt/mise/installs \
    # Per-user, writable, and on the home volume — not the read-only /opt/mise
    # the build stage used. Left at /opt/mise they are unwritable once PUID
    # remaps the dev user off uid 1000, which spews mise cache-write warnings.
    MISE_STATE_DIR=/home/dev/.local/state/mise \
    MISE_CACHE_DIR=/home/dev/.cache/mise \
    PATH=/home/dev/.clankerpod/bin:/home/dev/.local/share/mise/shims:/opt/mise/shims:/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin \
    DISPLAY=:1 \
    CHROME_BIN=/usr/bin/chromium \
    XDG_RUNTIME_DIR=/run/user/1000

# 8080 gateway, 22 ssh, 60000-60010/udp mosh
# /var/lib/clankerpod holds the generated SSH host keys. Deliberately NOT a
# declared VOLUME: that would create an anonymous volume, which still dies with
# the container on an image update, while making it impossible to tell whether
# the operator actually persisted anything. The entrypoint warns instead.

EXPOSE 8080 22 60000-60010/udp

# The probe follows the configuration rather than assuming it: the gateway
# always, plus the primary service when the image is supervising one. See rootfs/opt/clankerpod/bin/healthcheck.
HEALTHCHECK --interval=30s --timeout=5s --start-period=240s --retries=3 \
    CMD ["/opt/clankerpod/bin/healthcheck"]

# entrypoint.sh renders configuration and then exec's the CMD, so pitchfork
# ends up as PID 1 with its own zombie reaper and signal forwarding.
#
# --force so the supervisor always takes over on start. Its state lives in
# /var/lib/pitchfork, which is the writable layer: a graceful stop clears it,
# but an ungraceful end (SIGKILL, OOM, a host crash or reboot) leaves a record
# naming the old supervisor's PID 1 behind. On the next `docker start` PID 1 is
# of course alive again, so without --force pitchfork decides a supervisor is
# "already running with pid 1", bails, and nothing — sshd included — comes up.
# The dev user's own supervisor already passes --force for the same reason.
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["pitchfork", "supervisor", "run", "--container", "--boot", "--force"]
