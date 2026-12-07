#!/usr/bin/env bash
set -euo pipefail

# Install or upgrade Termbridge Relay (Elixir OTP Release) on Linux (systemd).
# Usage:
#   sudo REPO="owner/termbridge-relay" bash install.sh [tag]
# Example:
#   sudo REPO="owner/termbridge-relay" bash install.sh v0.1.0

REPO="${REPO:-}"
TAG="${1:-latest}"
INSTALL_DIR="/opt/termbridge-relay"
DATA_DIR="/var/lib/termbridge-relay"
ENV_FILE="/etc/termbridge-relay.env"
SERVICE_FILE="/etc/systemd/system/termbridge-relay.service"

if [ -z "$REPO" ]; then
  echo "ERROR: Please set REPO=<github-owner>/<repo-name>" >&2
  exit 1
fi

ARCH_RAW="$(uname -m)"
case "$ARCH_RAW" in
  x86_64|amd64) ARCH="x86_64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *)
    echo "Unsupported architecture: $ARCH_RAW" >&2
    exit 1
    ;;
esac

if [ "$TAG" = "latest" ]; then
  BASE_URL="https://github.com/${REPO}/releases/latest/download"
else
  BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"
fi

TARBALL="termbridge-relay-linux-${ARCH}.tar.gz"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Downloading ${TARBALL} from ${BASE_URL}..."
curl -fL "${BASE_URL}/${TARBALL}" -o "${TMP_DIR}/${TARBALL}"

if ! id -u termbridge >/dev/null 2>&1; then
  useradd --system --home-dir "$DATA_DIR" --shell /usr/sbin/nologin termbridge
fi

mkdir -p "$DATA_DIR/tmp"
chown -R termbridge:termbridge "$DATA_DIR"
chmod 700 "$DATA_DIR"

if systemctl is-active --quiet termbridge-relay 2>/dev/null; then
  echo "Stopping running termbridge-relay service..."
  systemctl stop termbridge-relay
fi

rm -rf "$INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
tar -xzf "${TMP_DIR}/${TARBALL}" -C "$INSTALL_DIR"
chown -R termbridge:termbridge "$INSTALL_DIR"

if [ ! -f "$ENV_FILE" ]; then
  echo "Installing default env file to ${ENV_FILE}..."
  curl -fL "${BASE_URL}/termbridge-relay.env.example" -o "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  chown termbridge:termbridge "$ENV_FILE"
  echo "IMPORTANT: Edit ${ENV_FILE} (especially TB_ADMIN_TOKEN) before exposing publicly."
fi

echo "Installing systemd service..."
curl -fL "${BASE_URL}/termbridge-relay.service" -o "$SERVICE_FILE"
systemctl daemon-reload
systemctl enable termbridge-relay
systemctl start termbridge-relay

echo "Done! Check status with: systemctl status termbridge-relay"
