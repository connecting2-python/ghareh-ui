#!/usr/bin/env bash
# =============================================================================
#  install-custom.sh — Ghareh UI (Heimdall-panel) self-installer
#
#  Works both ways:
#    1) Run it from inside the repo root (local source tree).
#    2) Run it remotely via curl — it will clone the repo itself:
#         sudo bash <(curl -Ls https://raw.githubusercontent.com/USER/REPO/main/install-custom.sh)
#
#  Builds the modified panel and installs it on a Linux (amd64) server.
#  The custom Xray core is private, so runtime assets (xray/mtg/geo data)
#  are extracted from the official Heimdall release archive (default v1.5.3).
#
#  Optional environment variables:
#      XUI_REPO_URL          clone URL of your GitHub repo (remote mode)
#      XUI_REPO_BRANCH      branch to clone (default: main)
#      XUI_DEST_DIR          where to clone/build (default: /opt/heimdall)
#      XUI_USERNAME          panel login username (default: admin)
#      XUI_PASSWORD          panel login password (default: random)
#      XUI_PANEL_PORT        panel listen port (default: random 1024-62000)
#      XUI_WEB_BASE_PATH     web base path (default: ghareh)
#      XUI_RELEASE_VERSION   official release tag for runtime assets (default: v1.5.3)
#      XUI_SKIP_BUILD        set to 1 to reuse an already-built ./x-ui binary
# =============================================================================

set -Eeuo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; BLUE='\033[0;34m'; PLAIN='\033[0m'
log()  { printf "${GREEN}[install]${PLAIN} %s\n" "$*"; }
warn() { printf "${YELLOW}[warn]${PLAIN} %s\n" "$*"; }
die()  { printf "${RED}[fatal]${PLAIN} %s\n" "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run as root: sudo bash install-custom.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# ----------------------------------------------------------------------------
# 0. Architecture / defaults
# ----------------------------------------------------------------------------
MACHINE="$(uname -m)"
case "$MACHINE" in
  x86_64 | x64 | amd64) GOARCH=amd64; RELARCH=amd64 ;;
  *) die "Unsupported CPU architecture: $MACHINE (the custom Xray core is amd64-only)." ;;
esac

REPO_URL="${XUI_REPO_URL:-}"
REPO_BRANCH="${XUI_REPO_BRANCH:-main}"
DEST_DIR="${XUI_DEST_DIR:-/opt/heimdall}"
RELEASE_VERSION="${XUI_RELEASE_VERSION:-v1.5.3}"
USERNAME="${XUI_USERNAME:-admin}"
PASSWORD="${XUI_PASSWORD:-$(openssl rand -base64 12 | tr -d '=+/' | head -c 16)}"
PORT="${XUI_PANEL_PORT:-$(shuf -i 1024-62000 -n 1)}"
BASE_PATH="${XUI_WEB_BASE_PATH:-ghareh}"
SKIP_BUILD="${XUI_SKIP_BUILD:-0}"

INSTALL_DIR=/usr/local/x-ui
SERVICE_FILE=/etc/systemd/system/x-ui.service

# ----------------------------------------------------------------------------
# 1. Base dependencies (git needed early for remote mode)
# ----------------------------------------------------------------------------
log "Installing base packages (curl, tar, git, gcc) ..."
if command -v apt-get >/dev/null 2>&1; then
  apt-get update -y >/dev/null 2>&1 || warn "apt-get update failed"
  apt-get install -y curl tar git gcc build-essential >/dev/null 2>&1 || die "Failed to install base packages (apt-get)."
else
  warn "apt-get not found — install curl, tar, git, gcc for your distro first."
fi

# ----------------------------------------------------------------------------
# 2. Resolve source directory (local run vs remote curl one-liner)
# ----------------------------------------------------------------------------
REMOTE_MODE=0
SCRIPT_PATH="${BASH_SOURCE[0]}"
case "$SCRIPT_PATH" in
  "" | "-" | "/dev/fd/"*) REMOTE_MODE=1 ;;
esac

LOCAL_SRC=""
if [[ "$REMOTE_MODE" == "0" && -n "$SCRIPT_PATH" && -f "$SCRIPT_PATH" ]]; then
  LOCAL_SRC="$(cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"
  [[ -f "$LOCAL_SRC/main.go" ]] || REMOTE_MODE=1
fi

if [[ "$REMOTE_MODE" == "1" ]]; then
  # Remote one-liner (curl | bash): clone this repository by default.
  REPO_URL="${XUI_REPO_URL:-https://github.com/connecting2-python/ghareh-ui}"
  log "Remote mode detected. Cloning $REPO_URL (branch: $REPO_BRANCH) -> $DEST_DIR"
  mkdir -p "$(dirname "$DEST_DIR")"
  if [[ ! -f "$DEST_DIR/main.go" ]]; then
    # A leftover partial directory (e.g. from an interrupted previous run) must
    # be removed before cloning, otherwise git refuses a non-empty target.
    if [[ -d "$DEST_DIR" ]]; then
      warn "$DEST_DIR exists but has no main.go; removing leftover directory."
      rm -rf "$DEST_DIR"
    fi
    git clone --depth 1 --branch "$REPO_BRANCH" "$REPO_URL" "$DEST_DIR" \
      || die "git clone failed — check XUI_REPO_URL / XUI_REPO_BRANCH."
  fi
  SRC_DIR="$DEST_DIR"
else
  SRC_DIR="$LOCAL_SRC"
  log "Using local source tree: $SRC_DIR"
fi
[[ -f "$SRC_DIR/main.go" && -f "$SRC_DIR/go.mod" ]] || die "main.go/go.mod not found in $SRC_DIR."

# ----------------------------------------------------------------------------
# 3. Ensure Node.js 22+ and Go 1.26+
# ----------------------------------------------------------------------------
ensure_node() {
  if command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1 \
     && npm --version >/dev/null 2>&1; then
    local maj min
    IFS=. read -r maj min _ <<< "$(node -v | tr -d 'v')"
    if (( maj >= 24 )) || (( maj == 22 && min >= 13 )); then
      log "Node $(node -v) / npm $(npm --version) found (requires node:sqlite)."
      return
    fi
  fi
  log "Installing Node.js LTS (24.x) ..."
  # Resolve the latest v24 LTS from the official index.
  local nodever
  nodever="$(curl -fsSL --max-time 20 https://nodejs.org/dist/index.json | grep -oE '"version":"v24\.[0-9]+\.[0-9]+"' | head -n1 | cut -d'"' -f4)"
  [[ -n "$nodever" ]] || nodever=v24.4.1
  local node_base=/usr/local/lib/nodejs
  curl -fsSL "https://nodejs.org/dist/${nodever}/node-${nodever}-linux-x64.tar.xz" -o "$WORK/node.tar.xz" \
    || die "Failed to download Node.js ${nodever}."
  mkdir -p "$node_base"
  tar -xJf "$WORK/node.tar.xz" -C "$node_base"
  local node_dir="$node_base/node-${nodever}-linux-x64"
  # Symlinks (not copies) so npm/npx resolve their ../lib/cli.js correctly.
  rm -f /usr/local/bin/node /usr/local/bin/npm /usr/local/bin/npx
  ln -sf "$node_dir/bin/node" /usr/local/bin/node
  ln -sf "$node_dir/bin/npm" /usr/local/bin/npm
  ln -sf "$node_dir/bin/npx" /usr/local/bin/npx
}

ensure_go() {
  if command -v go >/dev/null 2>&1; then
    local present maj min pat
    present="$(go version | grep -oE 'go[0-9]+(\.[0-9]+){0,2}' | tr -d 'go')"
    IFS=. read -r maj min pat <<< "$present"
    if (( maj > 1 )) || (( maj == 1 && min > 26 )) || (( maj == 1 && min == 26 && ${pat:-0} >= 5 )); then
      log "Go $(go version) found (satisfies go 1.26.5)."
      return
    fi
  fi
  # Resolve the latest stable Go version dynamically instead of hardcoding a
  # version that may 404 (e.g. go1.26.0 before it is published).
  local gover
  gover="$(curl -fsSL --max-time 20 'https://go.dev/VERSION?m=text' | head -n1 | sed 's/^go//')"
  [[ -n "$gover" ]] || gover=1.27.0
  log "Installing Go ${gover} ..."

  # dl.google.com is blocked/unreachable from some regions (e.g. Iran), so
  # try official mirrors in order and use the first one that responds.
  local mirrors=(
    "https://go.dev/dl/go${gover}.linux-amd64.tar.gz"
    "https://golang.google.cn/dl/go${gover}.linux-amd64.tar.gz"
    "https://mirrors.aliyun.com/golang/go${gover}.linux-amd64.tar.gz"
    "https://mirrors.cloud.tencent.com/golang/go${gover}.linux-amd64.tar.gz"
    "https://mirrors.huaweicloud.com/golang/go${gover}.linux-amd64.tar.gz"
  )
  local mirror_url=""
  local u
  for u in "${mirrors[@]}"; do
    if curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 300 \
        -o "$WORK/go.tar.gz" "$u"; then
      mirror_url="$u"
      break
    fi
  done
  [[ -n "$mirror_url" ]] || die "Failed to download Go ${gover} from go.dev / golang.google.cn / mirrors.aliyun.com."
  log "Downloaded Go from ${mirror_url}"
  rm -rf /usr/local/go
  tar -C /usr/local -xzf "$WORK/go.tar.gz"
  ln -sf /usr/local/go/bin/go /usr/local/bin/go
  ln -sf /usr/local/go/bin/gofmt /usr/local/bin/gofmt
}

ensure_node
ensure_go

# ----------------------------------------------------------------------------
# 4. Build frontend (produces internal/web/dist, embedded into the binary)
# ----------------------------------------------------------------------------
if [[ "$SKIP_BUILD" != "1" ]]; then
  log "Building frontend (npm ci && npm run build) ..."
  ( cd "$SRC_DIR/frontend" && npm ci --no-audit --no-fund && npm run build ) \
    || die "Frontend build failed."
  [[ -f "$SRC_DIR/internal/web/dist/index.html" ]] || die "Frontend build did not produce internal/web/dist/index.html."
fi

# ----------------------------------------------------------------------------
# 5. Build the panel binary (CGO enabled, release recipe)
# ----------------------------------------------------------------------------
PANEL_BINARY="$WORK/x-ui"
if [[ "$SKIP_BUILD" == "1" ]]; then
  [[ -x "$SRC_DIR/x-ui" ]] || die "XUI_SKIP_BUILD=1 but no ./x-ui binary found."
  cp "$SRC_DIR/x-ui" "$PANEL_BINARY"
else
  log "Building panel binary (CGO_ENABLED=1, GOARCH=$GOARCH) ..."
  ( cd "$SRC_DIR" && \
      CGO_ENABLED=1 GOOS=linux GOARCH="$GOARCH" GOAMD64=v1 \
      go build -trimpath -buildvcs=false -ldflags "-s -w" -o "$PANEL_BINARY" github.com/mhsanaei/3x-ui/v3 ) \
    || die "Go build failed."
fi
file "$PANEL_BINARY" 2>/dev/null || true

# ----------------------------------------------------------------------------
# 6. Fetch runtime assets (custom Xray core + mtg + geo data) from the
#    official release archive
# ----------------------------------------------------------------------------
log "Downloading official release ${RELEASE_VERSION} for runtime assets ..."
RELEASE_URL="https://github.com/HeimdallStudio/Heimdall-Panel/releases/download/${RELEASE_VERSION}/x-ui-linux-${RELARCH}.tar.gz"
curl -fL --retry 5 --retry-delay 3 --connect-timeout 15 --max-time 300 \
  -o "$WORK/release.tar.gz" "$RELEASE_URL" || die "Failed to download release archive: $RELEASE_URL"
mkdir -p "$WORK/release"
tar -xzf "$WORK/release.tar.gz" -C "$WORK/release"
[[ -s "$WORK/release/x-ui/bin/xray-linux-${RELARCH}" ]] || die "Release archive is missing the custom Xray core."

# ----------------------------------------------------------------------------
# 7. Assemble /usr/local/x-ui
# ----------------------------------------------------------------------------
log "Assembling ${INSTALL_DIR} ..."
mkdir -p "$INSTALL_DIR/bin" "$INSTALL_DIR/sub_templates" "$INSTALL_DIR/logs" "$INSTALL_DIR/internal/web"

install -m 0755 "$PANEL_BINARY" "$INSTALL_DIR/x-ui"
cp -a "$WORK/release/x-ui/bin/." "$INSTALL_DIR/bin/"
cp -a "$WORK/release/x-ui/sub_templates/ourenus" "$INSTALL_DIR/sub_templates/ourenus"
[[ -d "$SRC_DIR/internal/web/translation" ]] && cp -a "$SRC_DIR/internal/web/translation/." "$INSTALL_DIR/internal/web/translation/"
[[ -f "$WORK/release/x-ui/x-ui.sh" ]] && install -m 0755 "$WORK/release/x-ui/x-ui.sh" /usr/bin/x-ui
chmod +x "$INSTALL_DIR/bin/xray-linux-${RELARCH}" 2>/dev/null || true
chmod +x "$INSTALL_DIR/bin/mtg-linux-${RELARCH}" 2>/dev/null || true
chmod +x "$INSTALL_DIR/bin/mtg-linux-arm" 2>/dev/null || true

# ----------------------------------------------------------------------------
# 8. systemd unit
# ----------------------------------------------------------------------------
log "Installing systemd service ..."
if [[ -f "$SRC_DIR/x-ui.service.debian" ]]; then
  cp "$SRC_DIR/x-ui.service.debian" "$SERVICE_FILE"
else
  cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=x-ui Service
After=network.target
Wants=network.target

[Service]
EnvironmentFile=-/etc/default/x-ui
Environment="XRAY_VMESS_AEAD_FORCED=false"
Type=simple
WorkingDirectory=${INSTALL_DIR}
ExecStart=${INSTALL_DIR}/x-ui
ExecReload=/bin/kill -USR1 \$MAINPID
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
fi
systemctl daemon-reload

# ----------------------------------------------------------------------------
# 9. Configure credentials / port / base path
# ----------------------------------------------------------------------------
log "Configuring panel (username, password, port ${PORT}, base path /${BASE_PATH}) ..."
"$INSTALL_DIR/x-ui" setting -username "$USERNAME" -password "$PASSWORD" -port "$PORT" -webBasePath "$BASE_PATH"

# ----------------------------------------------------------------------------
# 10. Start
# ----------------------------------------------------------------------------
log "Enabling and starting x-ui service ..."
systemctl enable --now x-ui
sleep 3
systemctl is-active --quiet x-ui || warn "Service did not stay active — check: journalctl -u x-ui -f"

API_TOKEN="$("$INSTALL_DIR/x-ui" setting -getApiToken true | grep -Eo 'apiToken: .+' | awk '{print $2}' | head -n1 || true)"

# ----------------------------------------------------------------------------
# 11. Summary
# ----------------------------------------------------------------------------
SERVER_IP="$(curl -s --max-time 3 https://api4.ipify.org || echo YOUR_SERVER_IP)"

echo
echo "============================================================================"
echo "  Ghareh UI installation complete"
echo "============================================================================"
echo "  Access URL : http://${SERVER_IP}:${PORT}/${BASE_PATH}/panel"
echo "  Username   : ${USERNAME}"
echo "  Password   : ${PASSWORD}"
echo "  Port       : ${PORT}"
echo "  Base path  : /${BASE_PATH}"
echo "  API token  : ${API_TOKEN:-<none>}"
echo "---------------------------------------------------------------------------"
echo "  Firewall   : open port ${PORT}:  sudo ufw allow ${PORT}/tcp"
echo "  Logs       : journalctl -u x-ui -f"
echo "  CLI        : sudo x-ui"
echo "============================================================================"
