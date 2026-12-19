#!/usr/bin/env bash
set -euo pipefail

# Builds a self-contained "TermBridge Herdr.app" macOS menu bar app bundling
# the Elixir OTP Release inside Contents/Resources/relay (no Elixir required
# on target Macs).

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MACOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$MACOS_DIR/.." && pwd)"
DIST_DIR="$REPO_ROOT/dist"
APP_NAME="TermBridge Herdr.app"
APP_BUNDLE="$DIST_DIR/$APP_NAME"
GIT_TAG_VERSION="$(git -C "$REPO_ROOT" describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)"
VERSION="${VERSION:-${GIT_TAG_VERSION:-0.7.0}}"

echo "==> 1/4 Building Elixir OTP release (MIX_ENV=prod)..."
(
  cd "$REPO_ROOT"
  MIX_ENV=prod mix deps.get --only prod
  MIX_ENV=prod mix compile --warnings-as-errors
  MIX_ENV=prod mix release --overwrite
)

echo "==> 2/4 Building SwiftUI menu bar app (release)..."
(
  cd "$MACOS_DIR"
  swift build -c release
)

BIN_DIR="$(cd "$MACOS_DIR" && swift build -c release --show-bin-path)"
SWIFT_BIN="$BIN_DIR/TermBridgeHerdrApp"
JPEG_BIN="$BIN_DIR/VncJpegEncoder"
DESKTOP_BIN="$BIN_DIR/DesktopStreamHelper"
SSH_PROXY_BIN="$BIN_DIR/TetherSshProxy"

echo "==> 3/4 Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources/relay"

cp "$SWIFT_BIN" "$APP_BUNDLE/Contents/MacOS/TermBridgeHerdrApp"
chmod +x "$APP_BUNDLE/Contents/MacOS/TermBridgeHerdrApp"

cp "$JPEG_BIN" "$APP_BUNDLE/Contents/MacOS/VncJpegEncoder"
chmod +x "$APP_BUNDLE/Contents/MacOS/VncJpegEncoder"

cp "$DESKTOP_BIN" "$APP_BUNDLE/Contents/MacOS/DesktopStreamHelper"
chmod +x "$APP_BUNDLE/Contents/MacOS/DesktopStreamHelper"

cp "$SSH_PROXY_BIN" "$APP_BUNDLE/Contents/MacOS/TetherSshProxy"
chmod +x "$APP_BUNDLE/Contents/MacOS/TetherSshProxy"

cp -R "$REPO_ROOT/_build/prod/rel/termbridge_relay/." "$APP_BUNDLE/Contents/Resources/relay/"

ICON_SRC="$MACOS_DIR/Resources/AppIcon.icns"
if [ ! -f "$ICON_SRC" ] && [ -f "$SCRIPT_DIR/generate-icon.swift" ]; then
  swift "$SCRIPT_DIR/generate-icon.swift" "$ICON_SRC"
fi
if [ -f "$ICON_SRC" ]; then
  cp "$ICON_SRC" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

cat > "$APP_BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh-Hans</string>
  <key>CFBundleLocalizations</key>
  <array>
    <string>zh-Hans</string>
    <string>en</string>
  </array>
  <key>CFBundleExecutable</key>
  <string>TermBridgeHerdrApp</string>
  <key>CFBundleIdentifier</key>
  <string>dev.termbridge.herdr-menu</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Tether</string>
  <key>CFBundleDisplayName</key>
  <string>Tether</string>
  <key>LSHasLocalizedDisplayName</key>
  <true/>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <!-- Note: Do NOT add NSAllowsLocalNetworking alongside NSAllowsArbitraryLoads;
       Apple ATS ignores NSAllowsArbitraryLoads whenever NSAllowsLocalNetworking is present,
       which breaks self-signed wss://<ip> relays even with SHA-256 tlsPin verification. -->
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsArbitraryLoads</key>
    <true/>
  </dict>
  <key>NSAppleEventsUsageDescription</key>
  <string>Tether 需要自动化权限以在您选择的终端中打开远程 Herdr 会话。</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>Tether 需要麦克风权限，以便在远程桌面会话中将您的语音实时传回远端 Mac。</string>
</dict>
</plist>
PLIST

mkdir -p "$APP_BUNDLE/Contents/Resources/en.lproj" "$APP_BUNDLE/Contents/Resources/zh-Hans.lproj" "$APP_BUNDLE/Contents/Resources/Base.lproj"
for LPROJ in en.lproj zh-Hans.lproj Base.lproj; do
cat > "$APP_BUNDLE/Contents/Resources/$LPROJ/InfoPlist.strings" <<'STRINGS'
"CFBundleDisplayName" = "Tether";
"CFBundleName" = "Tether";
STRINGS
done

SIGN_IDENTITY="${MACOS_SIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application:/ {print $2; exit}')"
fi
if [ -z "$SIGN_IDENTITY" ]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/ {print $2; exit}')"
fi
if [ -z "$SIGN_IDENTITY" ]; then
  SIGN_IDENTITY="-"
fi

if [ "$SIGN_IDENTITY" = "-" ]; then
  echo "==> 4/4 Ad-hoc signing $APP_NAME (no Developer/Apple Development cert in Keychain)..."
else
  echo "==> 4/4 Signing $APP_NAME with stable identity (preserves macOS TCC permissions across rebuilds)..."
fi

if [ -f "$APP_BUNDLE/Contents/MacOS/DesktopStreamHelper" ]; then
  codesign --force --sign "$SIGN_IDENTITY" -i "dev.termbridge.herdr-menu.desktop-helper" \
    "$APP_BUNDLE/Contents/MacOS/DesktopStreamHelper"
fi
if [ -f "$APP_BUNDLE/Contents/MacOS/TetherSshProxy" ]; then
  codesign --force --sign "$SIGN_IDENTITY" -i "dev.termbridge.herdr-menu.ssh-proxy" \
    "$APP_BUNDLE/Contents/MacOS/TetherSshProxy"
fi
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_BUNDLE"

ARCH="$(uname -m)"
ZIP_PATH="$DIST_DIR/TermBridge-Herdr-macos-${ARCH}.zip"
rm -f "$ZIP_PATH"
(
  cd "$DIST_DIR"
  ditto -c -k --sequesterRsrc --keepParent "$APP_NAME" "$ZIP_PATH"
)

echo "Built app: $APP_BUNDLE"
echo "Built zip: $ZIP_PATH"
