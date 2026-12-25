#!/usr/bin/env bash
# Package an unsigned IPA from the Release-iphoneos build product.
#
# Resolution order for the version tag:
#   1. IOS_VERSION_TAG environment variable
#   2. First positional argument (e.g. v0.8.2)
#   3. Default v0.8.2
#
# The script may be invoked from the repository root or from ios/; all paths
# are anchored on the script location.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

APP_REL="ios/build/DerivedData/Build/Products/Release-iphoneos/AGYTavern.app"
APP_PATH="$REPO_ROOT/$APP_REL"

if [ ! -d "$APP_PATH" ]; then
  echo "::error::Application bundle not found: $APP_PATH"
  echo "Expected the Release build product at ios/build/DerivedData/Build/Products/Release-iphoneos/AGYTavern.app"
  exit 1
fi

# --- Required bundle checks -------------------------------------------------
INFO_PLIST="$APP_PATH/Info.plist"
if [ ! -f "$INFO_PLIST" ]; then
  echo "::error::Info.plist missing inside $APP_PATH"
  exit 1
fi

EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$INFO_PLIST" 2>/dev/null || true)"
if [ -z "${EXEC_NAME:-}" ]; then
  EXEC_NAME="AGYTavern"
fi
EXEC_PATH="$APP_PATH/$EXEC_NAME"
if [ ! -f "$EXEC_PATH" ]; then
  echo "::error::Executable '$EXEC_NAME' not found at $EXEC_PATH"
  exit 1
fi

# --- Optional Python runtime resources (warn only, do not fail) ------------
if [ ! -d "$APP_PATH/app_packages" ] && [ ! -d "$APP_PATH/AppResources/app_packages" ]; then
  echo "::warning::No app_packages directory found inside the .app; staged pure-Python dependencies may be missing"
fi

if ! find "$APP_PATH" -maxdepth 4 \
  \( -name 'Python.framework' -o -name 'libpython3.11*' -o -name 'python3.11' \) -print -quit 2>/dev/null | grep -q .; then
  echo "::warning::Python runtime framework/binary not found inside the .app; Python startup may fail"
fi

# --- Version tag resolution -------------------------------------------------
TAG="${IOS_VERSION_TAG:-${1:-v0.8.2}}"
case "$TAG" in v*) ;; *) TAG="v${TAG}" ;; esac
IPA_NAME="AGY-Tavern_${TAG}_iOS_unsigned.ipa"
IPA_PATH="$REPO_ROOT/$IPA_NAME"

# --- Stage Payload ----------------------------------------------------------
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT
PAYLOAD_DIR="$STAGE_DIR/Payload"
mkdir -p "$PAYLOAD_DIR"

echo "Copying $APP_PATH -> $PAYLOAD_DIR/AGYTavern.app"
if command -v ditto >/dev/null 2>&1; then
  # ditto preserves permissions, xattrs and symbolic links.
  ditto "$APP_PATH" "$PAYLOAD_DIR/AGYTavern.app"
else
  cp -R "$APP_PATH" "$PAYLOAD_DIR/AGYTavern.app"
fi

# --- Zip into an unsigned IPA ----------------------------------------------
rm -f "$IPA_PATH"
( cd "$STAGE_DIR" && zip -qry "$IPA_PATH" Payload )

if [ ! -f "$IPA_PATH" ]; then
  echo "::error::IPA was not produced at $IPA_PATH"
  exit 1
fi

IPA_SIZE_HUMAN="$(du -h "$IPA_PATH" | cut -f1)"
IPA_BYTES="$(stat -f%z "$IPA_PATH" 2>/dev/null || stat -c%s "$IPA_PATH" 2>/dev/null || echo unknown)"
echo "IPA produced: $IPA_PATH"
echo "IPA size: $IPA_SIZE_HUMAN ($IPA_BYTES bytes)"
