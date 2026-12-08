#!/usr/bin/env bash
set -euo pipefail

# Builds an unsigned ARM64 iOS .ipa ("TermBridge-Herdr-ios-unsigned.ipa") using
# XcodeGen + xcodebuild (no paid Apple Developer certificate required).
# Recipients can install via AltStore / SideStore / Sideloadly / TrollStore,
# or sign with their own Apple ID in Xcode / TestFlight.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$IOS_DIR/.." && pwd)"
DIST_DIR="$REPO_ROOT/dist"
BUILD_DIR="$IOS_DIR/build"
GIT_TAG_VERSION="$(git -C "$REPO_ROOT" describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)"
VERSION="${VERSION:-${GIT_TAG_VERSION:-0.9.0}}"

if [ -d "/Applications/Xcode.app/Contents/Developer" ] && [ -z "${DEVELOPER_DIR:-}" ]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

echo "==> 1/3 Generating Xcode project with XcodeGen (version $VERSION)..."
(
  cd "$IOS_DIR"
  xcodegen generate --spec project.yml
)

echo "==> 2/3 Building iOS ARM64 Release app (unsigned)..."
rm -rf "$BUILD_DIR"
xcodebuild \
  -project "$IOS_DIR/TermBridgeHerdr.xcodeproj" \
  -scheme "TermBridgeHerdr" \
  -configuration Release \
  -sdk iphoneos \
  -destination "generic/platform=iOS" \
  -derivedDataPath "$BUILD_DIR/DerivedData" \
  MARKETING_VERSION="$VERSION" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  AD_HOC_CODE_SIGNING_ALLOWED=YES \
  build

APP_PATH="$(find "$BUILD_DIR/DerivedData/Build/Products/Release-iphoneos" -maxdepth 1 -name '*.app' | head -n 1)"
if [ -z "$APP_PATH" ] || [ ! -d "$APP_PATH" ]; then
  echo "ERROR: Built .app bundle not found" >&2
  exit 1
fi

echo "==> 3/3 Packaging unsigned IPA..."
mkdir -p "$DIST_DIR" "$BUILD_DIR/ipa/Payload"
rm -rf "$BUILD_DIR/ipa/Payload/"*
cp -R "$APP_PATH" "$BUILD_DIR/ipa/Payload/"

IPA_PATH="$DIST_DIR/TermBridge-Herdr-ios-unsigned.ipa"
rm -f "$IPA_PATH"
(
  cd "$BUILD_DIR/ipa"
  /usr/bin/zip -qry "$IPA_PATH" Payload
)

echo "Built iOS app: $APP_PATH"
echo "Built unsigned IPA: $IPA_PATH"
ls -lh "$IPA_PATH"
