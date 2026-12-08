#!/usr/bin/env bash
set -euo pipefail

# One-command user-level installer/upgrader for TermBridge Relay on macOS (launchd).
#
# Features:
#   * No sudo required — installs under ~/.termbridge-relay and ~/Library/LaunchAgents
#   * Automatically reuses bundled relay from /Applications/TermBridge Herdr.app if present,
#     accepts an offline --tarball, or downloads from GitHub Releases
#   * Generates a persistent self-signed TLS certificate + 64-hex SHA-256 TLS Pin (unless --no-tls)
#   * Generates a persistent random TB_SECRET on first install and preserves config across upgrades
#
# Usage:
#   bash install-macos-relay.sh [options]
#
# Options:
#   --port <port>       Listen port (default: 8001)
#   --bind <ip>         Bind address (default: 0.0.0.0)
#   --name <label>      Relay display name (default: local hostname)
#   --secret <secret>   Explicit TB_SECRET (default: auto-generated once)
#   --tarball <path>    Install from a local termbridge-relay-macos-*.tar.gz (offline mode)
#   --repo <owner/repo> GitHub repo for online download (default: nomanker/termbridge-relay)
#   --no-tls            Listen on plain ws:// instead of self-signed wss://
#   --uninstall         Stop and remove LaunchAgent (keeps ~/.termbridge-relay/relay.env)

PORT="${PORT:-8001}"
BIND="${TB_RELAY_BIND:-0.0.0.0}"
RELAY_NAME="${TB_RELAY_NAME:-$(scutil --get LocalHostName 2>/dev/null || hostname -s)}"
CUSTOM_SECRET=""
TARBALL_PATH=""
REPO="${REPO:-nomanker/termbridge-relay}"
USE_TLS=1
UNINSTALL=0

while [ $# -gt 0 ]; do
  case "$1" in
    --port) PORT="$2"; shift 2 ;;
    --bind) BIND="$2"; shift 2 ;;
    --name) RELAY_NAME="$2"; shift 2 ;;
    --secret) CUSTOM_SECRET="$2"; shift 2 ;;
    --tarball) TARBALL_PATH="$2"; shift 2 ;;
    --repo) REPO="$2"; shift 2 ;;
    --no-tls) USE_TLS=0; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    -h|--help)
      sed -n '3,24p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

BASE_DIR="$HOME/.termbridge-relay"
RELEASE_DIR="$BASE_DIR/release"
TLS_DIR="$BASE_DIR/tls"
DATA_DIR="$BASE_DIR/data"
LOG_DIR="$BASE_DIR/logs"
ENV_FILE="$BASE_DIR/relay.env"
RUNNER_SCRIPT="$BASE_DIR/run-relay.sh"
PLIST_LABEL="dev.termbridge.relay"
PLIST_PATH="$HOME/Library/LaunchAgents/${PLIST_LABEL}.plist"
UID_NUM="$(id -u)"

if [ "$UNINSTALL" -eq 1 ]; then
  echo "==> Stopping and removing $PLIST_LABEL..."
  launchctl bootout "gui/${UID_NUM}" "$PLIST_PATH" 2>/dev/null || true
  rm -f "$PLIST_PATH"
  echo "LaunchAgent removed. Config preserved at $BASE_DIR (delete manually if desired)."
  exit 0
fi

mkdir -p "$BASE_DIR" "$TLS_DIR" "$DATA_DIR" "$LOG_DIR" "$HOME/Library/LaunchAgents"
chmod 700 "$BASE_DIR" "$TLS_DIR" "$DATA_DIR"

# 1. Install or upgrade Elixir OTP Release binary
STAGE_DIR="$BASE_DIR/release.new"
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR"

BUNDLED_APP_RELAY="/Applications/TermBridge Herdr.app/Contents/Resources/relay"

if [ -n "$TARBALL_PATH" ]; then
  echo "==> 1/4 Extracting relay from local tarball: $TARBALL_PATH"
  tar -xzf "$TARBALL_PATH" -C "$STAGE_DIR"
elif [ -x "$BUNDLED_APP_RELAY/bin/termbridge_relay" ]; then
  echo "==> 1/4 Copying bundled relay from /Applications/TermBridge Herdr.app..."
  ditto "$BUNDLED_APP_RELAY" "$STAGE_DIR"
else
  ARCH_RAW="$(uname -m)"
  case "$ARCH_RAW" in
    arm64|aarch64) ARCH="arm64" ;;
    *) echo "ERROR: Prebuilt macOS binary is arm64; pass --tarball for $ARCH_RAW" >&2; exit 1 ;;
  esac
  URL="https://github.com/${REPO}/releases/latest/download/termbridge-relay-macos-${ARCH}.tar.gz"
  echo "==> 1/4 Downloading relay from $URL..."
  TMP_TAR="$(mktemp /tmp/tb-relay-macos.XXXXXX.tar.gz)"
  trap 'rm -f "$TMP_TAR"' EXIT
  curl -fL "$URL" -o "$TMP_TAR"
  tar -xzf "$TMP_TAR" -C "$STAGE_DIR"
  rm -f "$TMP_TAR"
fi

if [ ! -x "$STAGE_DIR/bin/termbridge_relay" ]; then
  echo "ERROR: termbridge_relay executable missing after extraction" >&2
  exit 1
fi

rm -rf "$RELEASE_DIR.prev"
if [ -d "$RELEASE_DIR" ]; then
  mv "$RELEASE_DIR" "$RELEASE_DIR.prev"
fi
mv "$STAGE_DIR" "$RELEASE_DIR"
rm -rf "$RELEASE_DIR.prev"

# 2. Generate persistent self-signed TLS cert (if enabled)
TLS_CERT="$TLS_DIR/tls-cert.pem"
TLS_KEY="$TLS_DIR/tls-key.pem"
TLS_PIN=""

if [ "$USE_TLS" -eq 1 ]; then
  if [ ! -f "$TLS_CERT" ] || [ ! -f "$TLS_KEY" ]; then
    echo "==> 2/4 Generating 10-year self-signed TLS certificate..."
    openssl req -x509 -newkey rsa:2048 -nodes \
      -keyout "$TLS_KEY" \
      -out "$TLS_CERT" \
      -days 3650 \
      -subj "/CN=${RELAY_NAME}" >/dev/null 2>&1
    chmod 600 "$TLS_KEY"
    chmod 644 "$TLS_CERT"
  else
    echo "==> 2/4 Reusing existing TLS certificate in $TLS_DIR"
  fi
  TLS_PIN="$(openssl x509 -in "$TLS_CERT" -outform DER | shasum -a 256 | awk '{print tolower($1)}')"
else
  echo "==> 2/4 TLS disabled (--no-tls); relay will listen on ws://"
fi

# 3. Create or preserve relay.env (secret & settings)
EXISTING_SECRET=""
if [ -f "$ENV_FILE" ]; then
  EXISTING_SECRET="$(awk -F= '$1=="TB_SECRET" {sub(/^[^=]*=/, ""); print; exit}' "$ENV_FILE" | tr -d '"' | tr -d "'")"
fi

if [ -n "$CUSTOM_SECRET" ]; then
  SECRET="$CUSTOM_SECRET"
elif [ -n "$EXISTING_SECRET" ]; then
  SECRET="$EXISTING_SECRET"
else
  SECRET="$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=')"
fi

cat > "$ENV_FILE" <<EOF
PORT=${PORT}
TB_RELAY_BIND=${BIND}
TB_RELAY_NAME=${RELAY_NAME}
TB_TENANT_MODE=open
TB_ALLOW_PRIVATE_ROOT=true
TB_SECRET=${SECRET}
TB_TENANTS_FILE=${DATA_DIR}/tenants.json
RELEASE_DISTRIBUTION=none
RELEASE_TMP=${DATA_DIR}/tmp
EOF

if [ "$USE_TLS" -eq 1 ]; then
  cat >> "$ENV_FILE" <<EOF
TB_TLS_CERT=${TLS_CERT}
TB_TLS_KEY=${TLS_KEY}
EOF
fi
chmod 600 "$ENV_FILE"

cat > "$RUNNER_SCRIPT" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
BASE_DIR="$HOME/.termbridge-relay"
mkdir -p "$BASE_DIR/data/tmp"
set -a
# shellcheck source=/dev/null
source "$BASE_DIR/relay.env"
set +a
exec "$BASE_DIR/release/bin/termbridge_relay" start
EOF
chmod 700 "$RUNNER_SCRIPT"

# 4. Install & start launchd LaunchAgent
echo "==> 3/4 Installing launchd LaunchAgent ($PLIST_PATH)..."
cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${PLIST_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>${RUNNER_SCRIPT}</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>3</integer>
  <key>StandardOutPath</key>
  <string>${LOG_DIR}/relay.stdout.log</string>
  <key>StandardErrorPath</key>
  <string>${LOG_DIR}/relay.stderr.log</string>
</dict>
</plist>
EOF

echo "==> 4/4 Starting TermBridge Relay via launchctl..."
launchctl bootout "gui/${UID_NUM}" "$PLIST_PATH" 2>/dev/null || true
sleep 0.5
launchctl bootstrap "gui/${UID_NUM}" "$PLIST_PATH"
launchctl kickstart -k "gui/${UID_NUM}/${PLIST_LABEL}" 2>/dev/null || true

SCHEME="ws"
HEALTH_URL="http://127.0.0.1:${PORT}/health"
if [ "$USE_TLS" -eq 1 ]; then
  SCHEME="wss"
  HEALTH_URL="https://127.0.0.1:${PORT}/health"
fi

HEALTH_OUT=""
for _ in $(seq 1 20); do
  if HEALTH_OUT="$(curl -skf --max-time 2 "$HEALTH_URL" 2>/dev/null)"; then
    break
  fi
  sleep 0.5
done

if [ -z "$HEALTH_OUT" ]; then
  echo "ERROR: Relay failed health check at $HEALTH_URL" >&2
  echo "Recent stderr logs:" >&2
  tail -n 30 "$LOG_DIR/relay.stderr.log" >&2 || true
  exit 1
fi

echo ""
echo "============================================================"
echo " TermBridge Relay is running on macOS (launchd auto-start)"
echo "============================================================"
echo " Health:         ${HEALTH_OUT}"
echo " Relay Template: ${SCHEME}://{ip}:${PORT}"
echo " Secret:         ${SECRET}"
if [ -n "$TLS_PIN" ]; then
  echo " TLS Pin:        ${TLS_PIN}"
fi
echo " Env File:       ${ENV_FILE}"
echo " Logs:           ${LOG_DIR}/relay.stdout.log"
echo "============================================================"
echo ""
echo "Useful commands:"
echo "  View logs:  tail -f ${LOG_DIR}/relay.stdout.log ${LOG_DIR}/relay.stderr.log"
echo "  Restart:    launchctl kickstart -k gui/${UID_NUM}/${PLIST_LABEL}"
echo "  Uninstall:  bash $0 --uninstall"
