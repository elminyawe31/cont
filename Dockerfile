FROM ubuntu:24.04

# ---------------------------------------------------------------------------
# Build arguments.
#   PUFFERPANEL_VERSION=latest   -> newest GitHub release at build time (default)
#   PUFFERPANEL_VERSION=3.0.9    -> pin a release (also turns the runtime
#                                   auto-update off unless PUFFERPANEL_AUTO_UPDATE=true)
# ---------------------------------------------------------------------------
ARG PUFFERPANEL_VERSION=latest
ARG TTYD_VERSION=1.7.7
ARG CLOUDFLARED_VERSION=2026.11.2
ARG PYTHON_VERSIONS=3.11,3.12,3.13
ARG PYTHON_DEFAULT=3.13

ENV DEBIAN_FRONTEND=noninteractive \
    TZ=UTC \
    LANG=en_US.UTF-8 \
    LC_ALL=en_US.UTF-8 \
    GIN_MODE=release \
    ROOT_PASSWORD=ELMINYAWE \
    PANEL_USERNAME=ELMINYAWE \
    PANEL_EMAIL=ELMINYAWE@localhost.com \
    PANEL_PASSWORD=ELMINYAWE \
    TTYD_PORT=8081 \
    PUFFER_CONFIG=/etc/pufferpanel/config.json \
    UV_PYTHON_INSTALL_DIR=/opt/python \
    UV_PYTHON_BIN_DIR=/usr/local/bin \
    PIP_ROOT_USER_ACTION=ignore

# ---------------------------------------------------------------------------
# System packages (apt retries + mirror fallback for flaky builders)
# ---------------------------------------------------------------------------
RUN set -eux; \
    echo 'Acquire::ForceIPv4 "true";' > /etc/apt/apt.conf.d/99force-ipv4; \
    echo 'Acquire::Retries "5";' > /etc/apt/apt.conf.d/80retries; \
    apt_ok=0; \
    for i in 1 2 3 4; do \
        rm -rf /var/lib/apt/lists/*; \
        if [ "$i" -eq 3 ] && [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then \
            sed -i 's|http://archive.ubuntu.com/ubuntu|http://azure.archive.ubuntu.com/ubuntu|g' /etc/apt/sources.list.d/ubuntu.sources; \
        fi; \
        if [ "$i" -eq 4 ] && [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then \
            sed -i 's|http://azure.archive.ubuntu.com/ubuntu|http://mirrors.edge.kernel.org/ubuntu|g' /etc/apt/sources.list.d/ubuntu.sources; \
        fi; \
        if apt-get -o APT::Update::Error-Mode=any update -y; then \
            apt_ok=1; \
            break; \
        fi; \
        echo "apt-get update failed (attempt $i), retrying..."; \
        sleep 5; \
    done; \
    [ "$apt_ok" -eq 1 ]; \
    apt-get install -y --no-install-recommends \
      openssh-server sudo curl wget git vim nano htop tmux procps \
      zip unzip tar rsync net-tools iproute2 iputils-ping dnsutils \
      build-essential python3 ca-certificates \
      locales tzdata cron bash-completion jq less file passwd openssh-client sqlite3; \
    locale-gen en_US.UTF-8; \
    rm -rf /var/lib/apt/lists/*

# ---------------------------------------------------------------------------
# PufferPanel v3 — installed from the official GitHub release .deb.
# (The packagecloud apt repo used before only ever shipped v2.7.1.)
# "latest" is resolved by following GitHub's /releases/latest redirect, which
# needs no API token and is not rate limited.
# The .deb is unpacked without its maintainer scripts: they expect systemd and
# run a build-time DB migration, neither of which makes sense inside an image.
# The entrypoint runs "db upgrade" on every start instead.
# ---------------------------------------------------------------------------
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
        amd64|arm64) ;; \
        *) echo "Unsupported architecture: $arch" >&2; exit 1 ;; \
    esac; \
    version="${PUFFERPANEL_VERSION}"; \
    if [ "$version" = "latest" ]; then \
        version="$(curl -4fsSL --retry 3 -o /dev/null -w '%{url_effective}' \
            https://github.com/pufferpanel/pufferpanel/releases/latest \
            | sed -n 's#.*/tag/v\{0,1\}##p')"; \
    fi; \
    case "$version" in \
        [0-9]*) ;; \
        *) echo "Could not resolve the PufferPanel version (got '${version}')" >&2; exit 1 ;; \
    esac; \
    echo "Installing PufferPanel ${version} (${arch})"; \
    curl -4fsSL --retry 3 -o /tmp/pufferpanel.deb \
        "https://github.com/pufferpanel/pufferpanel/releases/download/v${version}/pufferpanel_${version}_${arch}.deb"; \
    dpkg-deb -x /tmp/pufferpanel.deb /; \
    rm -f /tmp/pufferpanel.deb; \
    mkdir -p /etc/pufferpanel /var/log/pufferpanel /var/lib/pufferpanel /var/www/pufferpanel; \
    pufferpanel version; \
    if [ "${PUFFERPANEL_VERSION}" = "latest" ]; then echo true; else echo false; fi > /etc/pufferpanel/auto-update

# v3 config keys: web.host (listen address), panel.database.*, daemon.data.root,
# daemon.sftp.host.  The listen address / master URL are overridden at runtime
# from the PORT env var (see entrypoint.sh).
# The database keeps the old file name (pufferpanel.db) on purpose: if a volume
# from the previous v2.7.1 image exists, v3 finds it and migrates it in place.
#
# security.disableUnshare: a server that uses the "host" environment is normally
# started inside a user + mount namespace sandbox (unshare, then bind mounts of
# /bin, /usr, ...).  Many container platforms reject those bind mounts:
#   mount: /tmp/unshare-pp-XXXX/bin: wrong fs type, bad option, bad superblock
# so the sandbox is switched off here and the server command runs directly in
# its own directory.  Set PUFFER_SECURITY_DISABLEUNSHARE=false to switch the
# sandbox back on (the env var overrides this file).
COPY <<'EOF' /etc/pufferpanel/config.json
{
  "logs": "/var/log/pufferpanel",
  "panel": {
    "database": {
      "dialect": "sqlite3",
      "url": "file:/var/lib/pufferpanel/pufferpanel.db?cache=shared&mode=rwc"
    },
    "web": {
      "files": "/var/www/pufferpanel"
    }
  },
  "daemon": {
    "data": {
      "root": "/var/lib/pufferpanel"
    },
    "sftp": {
      "host": "0.0.0.0:5657"
    }
  },
  "security": {
    "disableUnshare": true
  },
  "web": {
    "host": "0.0.0.0:8080"
  }
}
EOF

# ---------------------------------------------------------------------------
# SSH (root login with password; only reachable if the platform exposes :22)
# ---------------------------------------------------------------------------
RUN set -eux; \
    mkdir -p /run/sshd; \
    printf 'PermitRootLogin yes\nPasswordAuthentication yes\n' > /etc/ssh/sshd_config.d/00-root-login.conf; \
    sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config; \
    sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config

# ---------------------------------------------------------------------------
# ttyd (web terminal) + cloudflared (quick tunnel for the terminal)
# ---------------------------------------------------------------------------
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
        amd64) ttyd_arch=x86_64;  cf_arch=amd64 ;; \
        arm64) ttyd_arch=aarch64; cf_arch=arm64 ;; \
        *) echo "Unsupported architecture: $arch" >&2; exit 1 ;; \
    esac; \
    curl -4fsSL --retry 3 -o /usr/local/bin/ttyd \
        "https://github.com/tsl0922/ttyd/releases/download/${TTYD_VERSION}/ttyd.${ttyd_arch}"; \
    curl -4fsSL --retry 3 -o /usr/local/bin/cloudflared \
        "https://github.com/cloudflare/cloudflared/releases/download/${CLOUDFLARED_VERSION}/cloudflared-linux-${cf_arch}"; \
    chmod +x /usr/local/bin/ttyd /usr/local/bin/cloudflared

# ---------------------------------------------------------------------------
# Python versions via uv. Keep Ubuntu's /usr/bin/python3 untouched.
# Each pip launcher explicitly uses the corresponding interpreter; uv-managed
# Python installations do not necessarily come with pip installed.
# ---------------------------------------------------------------------------
RUN set -eux; \
    pythons="$(printf '%s' "${PYTHON_VERSIONS}" | tr ',' ' ')"; \
    [ -n "${pythons}" ]; \
    case " ${pythons} " in *" ${PYTHON_DEFAULT} "*) ;; \
      *) echo "PYTHON_DEFAULT must be included in PYTHON_VERSIONS" >&2; exit 1 ;; esac; \
    for v in ${pythons}; do \
        printf '%s' "$v" | grep -Eq '^3\.[0-9]+$' || { echo "Invalid Python version: $v" >&2; exit 1; }; \
    done; \
    curl -4fsSL --retry 3 https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 sh; \
    uv --version; \
    mkdir -p "${UV_PYTHON_INSTALL_DIR}"; \
    uv python install ${pythons}; \
    for v in ${pythons}; do \
        test -x "/usr/local/bin/python${v}"; \
        # uv marks managed interpreters as externally managed (PEP 668). \
        # Temporarily move the marker only while bootstrapping bundled pip; \
        # restore it even if ensurepip fails, so global installs stay protected. \
        ( marker="$("/usr/local/bin/python${v}" -c 'import sysconfig; print(sysconfig.get_path("stdlib") + "/EXTERNALLY-MANAGED")')"; \
          if [ -f "$marker" ]; then \
            mv "$marker" "$marker.bootstrap"; \
            trap 'mv "$marker.bootstrap" "$marker"' EXIT; \
          fi; \
          "/usr/local/bin/python${v}" -m ensurepip --upgrade \
        ); \
        printf '#!/bin/sh\nexec /usr/local/bin/python%s -m pip "$@"\n' "$v" > "/usr/local/bin/pip${v}"; \
        chmod 0755 "/usr/local/bin/pip${v}"; \
        "/usr/local/bin/python${v}" --version; \
        "/usr/local/bin/pip${v}" --version; \
    done; \
    ln -sf "python${PYTHON_DEFAULT}" /usr/local/bin/python; \
    ln -sf "python${PYTHON_DEFAULT}" /usr/local/bin/python3; \
    ln -sf "pip${PYTHON_DEFAULT}" /usr/local/bin/pip; \
    ln -sf "pip${PYTHON_DEFAULT}" /usr/local/bin/pip3; \
    /usr/local/bin/python -m pip --version; \
    /usr/local/bin/pip --version

# ---------------------------------------------------------------------------
# Entrypoint
# ---------------------------------------------------------------------------
COPY <<'EOF' /entrypoint.sh
#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

log()     { printf '%s  %s\n' "$(date -u '+%Y-%m-%d %H:%M:%S')" "$*"; }
gen_hex() { od -An -tx1 -N "$1" /dev/urandom | tr -d ' \n'; }

# ------------------------------- settings --------------------------------
PANEL_PORT="${PORT:-8080}"                      # Railway injects PORT
TTYD_PORT="${TTYD_PORT:-8081}"
PANEL_CONFIG="${PUFFER_CONFIG:-/etc/pufferpanel/config.json}"
PANEL_DATA_DIR="/var/lib/pufferpanel"
PANEL_DB="${PANEL_DATA_DIR}/pufferpanel.db"

# Credentials come from the environment (defaults are baked into the image).
# If one is explicitly set to an empty value, fall back to a random secret
# instead of starting with a blank password.
[ -n "${ROOT_PASSWORD:-}" ]  || ROOT_PASSWORD="$(gen_hex 12)"
[ -n "${PANEL_USERNAME:-}" ] || PANEL_USERNAME="admin"
[ -n "${PANEL_EMAIL:-}" ]    || PANEL_EMAIL="admin@localhost.com"
[ -n "${PANEL_PASSWORD:-}" ] || PANEL_PASSWORD="$(gen_hex 12)"

# PufferPanel (viper) reads PUFFER_* env vars and they override config.json.
export PUFFER_CONFIG="$PANEL_CONFIG"
export PUFFER_WEB_HOST="0.0.0.0:${PANEL_PORT}"
# The panel reaches its own daemon through this URL (console websocket),
# so it has to stay a local address on the port the panel listens on.
export PUFFER_PANEL_SETTINGS_MASTERURL="http://localhost:${PANEL_PORT}"

# Keep the session key stable across restarts (and out of the config file).
mkdir -p "$PANEL_DATA_DIR"
if [ -z "${PUFFER_PANEL_SESSIONKEY:-}" ]; then
  if [ ! -s "${PANEL_DATA_DIR}/session.key" ]; then
    ( umask 077; gen_hex 32 > "${PANEL_DATA_DIR}/session.key" )
  fi
  PUFFER_PANEL_SESSIONKEY="$(cat "${PANEL_DATA_DIR}/session.key")"
  export PUFFER_PANEL_SESSIONKEY
fi

# --------------------------------- ssh -----------------------------------
mkdir -p /run/sshd
echo "root:${ROOT_PASSWORD}" | chpasswd
/usr/sbin/sshd
log "sshd started."

# ------------------------- optional auto-update ----------------------------
# The image is built with the newest release, but a reused Docker build cache
# would keep an older one. So on every start the panel asks GitHub for the
# newest release and swaps the binary when there is a newer one (the database
# migration runs right after this).
#   PUFFERPANEL_AUTO_UPDATE=true|false   overrides the build-time default
#   (build-time default = /etc/pufferpanel/auto-update: true when the image was
#    built with PUFFERPANEL_VERSION=latest, false when a version was pinned)
latest_release() {
  curl -4fsSL --retry 2 --max-time 30 -o /dev/null -w '%{url_effective}' \
    https://github.com/pufferpanel/pufferpanel/releases/latest \
    | sed -n 's#.*/tag/v\{0,1\}##p'
}

installed_version() {
  pufferpanel version 2>/dev/null | sed -n 's/^PufferPanel \([0-9][0-9.]*\).*/\1/p' | head -n 1
}

auto_update_panel() {
  local mode installed latest arch tmp url
  mode="${PUFFERPANEL_AUTO_UPDATE:-$(cat /etc/pufferpanel/auto-update 2>/dev/null || echo true)}"
  case "$mode" in
    true|1|yes|on) ;;
    *) log "Auto-update is off (PUFFERPANEL_AUTO_UPDATE=${mode})."; return 0 ;;
  esac

  installed="$(installed_version || true)"
  if [ -z "$installed" ]; then
    log "Auto-update: cannot read the installed version, skipping."
    return 0
  fi

  latest="$(latest_release || true)"
  if [ -z "$latest" ]; then
    log "Auto-update: cannot determine the latest release, keeping PufferPanel ${installed}."
    return 0
  fi

  if [ "$latest" = "$installed" ] \
     || [ "$(printf '%s\n%s\n' "$installed" "$latest" | sort -V | head -n 1)" = "$latest" ]; then
    log "PufferPanel ${installed} is up to date."
    return 0
  fi

  log "Auto-update: upgrading PufferPanel ${installed} -> ${latest} ..."
  arch="$(dpkg --print-architecture)"
  tmp="$(mktemp -d /tmp/pufferpanel-update.XXXXXX)"
  url="https://github.com/pufferpanel/pufferpanel/releases/download/v${latest}/pufferpanel_${latest}_${arch}.deb"
  if ! curl -4fsSL --retry 3 -o "${tmp}/pufferpanel.deb" "$url"; then
    log "Auto-update: download failed, keeping PufferPanel ${installed}."
    rm -rf "$tmp"
    return 0
  fi
  if ! dpkg-deb -x "${tmp}/pufferpanel.deb" "${tmp}/root" \
      || ! "${tmp}/root/usr/sbin/pufferpanel" version 2>/dev/null | grep -q "^PufferPanel ${latest}"; then
    log "Auto-update: the downloaded package is not usable, keeping PufferPanel ${installed}."
    rm -rf "$tmp"
    return 0
  fi
  if install -m 0755 "${tmp}/root/usr/sbin/pufferpanel" /usr/sbin/pufferpanel.new \
     && mv -f /usr/sbin/pufferpanel.new /usr/sbin/pufferpanel; then
    log "Auto-update: PufferPanel ${latest} installed."
  else
    rm -f /usr/sbin/pufferpanel.new
    log "Auto-update: cannot replace /usr/sbin/pufferpanel, keeping PufferPanel ${installed}."
  fi
  rm -rf "$tmp"
}

auto_update_panel

# ------------------------- database + admin user --------------------------
log "Applying PufferPanel database migrations..."
pufferpanel --config "$PANEL_CONFIG" db upgrade

# Returns 0 if the admin e-mail already exists, 1 if not, 2 on a DB error.
admin_exists() {
  python3 - "$PANEL_DB" "$PANEL_EMAIL" <<'PY'
import sqlite3, sys

db_path, email = sys.argv[1], sys.argv[2]
try:
    conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    row = conn.execute("SELECT 1 FROM users WHERE email = ? LIMIT 1", (email,)).fetchone()
    conn.close()
except sqlite3.Error as exc:
    print(f"sqlite error: {exc}", file=sys.stderr)
    sys.exit(2)
sys.exit(0 if row else 1)
PY
}

rc=0
admin_exists || rc=$?
if [ "$rc" -eq 2 ]; then
  log "ERROR: cannot read ${PANEL_DB} — is the volume writable?"
  exit 1
elif [ "$rc" -eq 0 ]; then
  log "Admin user '${PANEL_EMAIL}' already exists."
else
  log "Creating admin user '${PANEL_EMAIL}' ..."
  if ! pufferpanel --config "$PANEL_CONFIG" user add \
        --name "$PANEL_USERNAME" \
        --email "$PANEL_EMAIL" \
        --password "$PANEL_PASSWORD" \
        --admin; then
    log "ERROR: admin user creation failed (username >= 5 chars, valid e-mail, password >= 8 chars)."
    exit 1
  fi
fi

# --------------------------- web terminal (ttyd) --------------------------
log "Starting ttyd on port ${TTYD_PORT} ..."
(
  while true; do
    ttyd --port "$TTYD_PORT" --writable --credential "root:${ROOT_PASSWORD}" /bin/bash -l || true
    log "ttyd stopped, restarting in 5 seconds..."
    sleep 5
  done
) &

# ------------------- Cloudflare quick tunnel for ttyd ---------------------
: > /tmp/cf.log
(
  while true; do
    cloudflared tunnel --no-autoupdate --url "http://127.0.0.1:${TTYD_PORT}" >> /tmp/cf.log 2>&1 || true
    log "cloudflared stopped, restarting in 5 seconds..."
    sleep 5
  done
) &

# -------------------------------- banner ----------------------------------
print_banner() {
  cat <<BANNER

==========================================================
  WEB TERMINAL IS READY!
  Link : $1
  User : root
  Pass : ${ROOT_PASSWORD}
----------------------------------------------------------
  PufferPanel is listening on 0.0.0.0:${PANEL_PORT}
  (Railway: Settings -> Networking -> target port ${PANEL_PORT})
  Email: ${PANEL_EMAIL}
  Pass : ${PANEL_PASSWORD}
==========================================================
BANNER
}

log "Waiting for the Cloudflare tunnel URL ..."
(
  last_url=""
  while true; do
    url="$(grep -oE 'https://[A-Za-z0-9-]+\.trycloudflare\.com' /tmp/cf.log | tail -n 1 || true)"
    if [ -n "$url" ] && [ "$url" != "$last_url" ]; then
      last_url="$url"
      print_banner "$url"
    fi
    sleep 5
  done
) &

# -------------------------------- panel -----------------------------------
# The supervisor forwards SIGTERM to the panel so game servers get a chance to
# stop cleanly on redeploy.
(
  panel_pid=""
  panel_stop() {
    log "Stopping PufferPanel ..."
    [ -n "$panel_pid" ] && kill -TERM "$panel_pid" 2>/dev/null || true
    wait "$panel_pid" 2>/dev/null || true
    exit 0
  }
  trap panel_stop TERM INT
  while true; do
    log "Starting PufferPanel on ${PUFFER_WEB_HOST} ..."
    pufferpanel --config "$PANEL_CONFIG" run &
    panel_pid=$!
    wait "$panel_pid" || log "PufferPanel exited with status $?"
    log "Restarting PufferPanel in 5 seconds..."
    sleep 5
  done
) &

shutdown() {
  log "Shutting down..."
  pids="$(jobs -p)"
  if [ -n "$pids" ]; then
    kill $pids 2>/dev/null || true
    wait 2>/dev/null || true
  fi
  exit 0
}
trap shutdown TERM INT

wait
EOF

RUN chmod +x /entrypoint.sh

EXPOSE 8080 8081 22 5657

HEALTHCHECK --interval=30s --timeout=5s --start-period=90s --retries=3 \
  CMD curl -fsS "http://127.0.0.1:${PORT:-8080}/" >/dev/null || exit 1

CMD ["/entrypoint.sh"]
