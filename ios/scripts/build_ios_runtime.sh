#!/bin/bash
#
# Install the embedded Python standard library into the built iOS app during
# the Xcode postBuild phase (BeeWare Python-Apple-support 3.11-b16 layout).
#
# Installed pieces:
#   * the Python standard library into <app>/python/lib;
#   * lib-dynload .so files converted into <app>/Frameworks/*.framework and
#     codesigned with EXPANDED_CODE_SIGN_IDENTITY.
#
# The Python.framework itself is embedded by the Xcode "Embed Frameworks"
# phase. Third-party wheels live under app_packages in the bundle resource
# path and are NOT relocated here: this script must not call
# install_site_packages and must pass no extra packages to install_python.
#
# Note: BeeWare's utils.sh references optional Xcode variables such as
# EXPANDED_CODE_SIGN_IDENTITY_NAME without :- defaults, so nounset is disabled.
set -eo pipefail

# ---------------------------------------------------------------------------
# Resolve directories
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_PARENT="$(cd "$SCRIPT_DIR/.." && pwd)"

# Xcode exports SRCROOT as the project directory (ios/). Fall back to the
# script's parent when invoked manually.
SRCROOT="${SRCROOT:-$SCRIPT_PARENT}"
PROJECT_DIR="$SRCROOT"

PY_REL="Python.xcframework"
PY_XC="$PROJECT_DIR/$PY_REL"
if [ ! -d "$PY_XC" ]; then
    echo "error: $PY_XC not found. Download/unpack Python-Apple-support 3.11-b16 into ios/Python.xcframework first." >&2
    exit 1
fi

UTILS_SH="$PY_XC/build/utils.sh"
if [ ! -f "$UTILS_SH" ]; then
    echo "error: $UTILS_SH is missing inside Python.xcframework." >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Xcode environment defaults (install_python reads these env vars)
# ---------------------------------------------------------------------------
PLATFORM_FAMILY_NAME="${PLATFORM_FAMILY_NAME:-iOS}"
EFFECTIVE_PLATFORM_NAME="${EFFECTIVE_PLATFORM_NAME:--iphoneos}"
ARCHS="${ARCHS:-arm64}"
# Empty code-sign identity means ad-hoc signing (Xcode passes '-' otherwise).
EXPANDED_CODE_SIGN_IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:--}"
if [ -z "$EXPANDED_CODE_SIGN_IDENTITY" ]; then
    EXPANDED_CODE_SIGN_IDENTITY="-"
fi
EXPANDED_CODE_SIGN_IDENTITY_NAME="${EXPANDED_CODE_SIGN_IDENTITY_NAME:-adhoc}"

if [ -z "${PRODUCT_BUNDLE_IDENTIFIER:-}" ]; then
    PRODUCT_BUNDLE_IDENTIFIER="com.agytavern.ios"
fi

# CODESIGNING_FOLDER_PATH: the built .app bundle. Xcode sets it; fall back for
# manual invocations.
if [ -z "${CODESIGNING_FOLDER_PATH:-}" ]; then
    if [ -n "${TARGET_BUILD_DIR:-}" ] && [ -n "${WRAPPER_NAME:-}" ]; then
        CODESIGNING_FOLDER_PATH="$TARGET_BUILD_DIR/$WRAPPER_NAME"
    elif [ -n "${TARGET_BUILD_DIR:-}" ] && [ -n "${PRODUCT_NAME:-}" ]; then
        CODESIGNING_FOLDER_PATH="$TARGET_BUILD_DIR/$PRODUCT_NAME.app"
    fi
fi

if [ -z "${CODESIGNING_FOLDER_PATH:-}" ] || [ ! -d "$CODESIGNING_FOLDER_PATH" ]; then
    echo "error: CODESIGNING_FOLDER_PATH is not set or does not point to a built .app bundle." >&2
    echo "       This script is meant to run as the Xcode postBuild phase for target AGYTavern." >&2
    exit 1
fi

# Export the resolved values so install_python can read them.
export PROJECT_DIR PLATFORM_FAMILY_NAME EFFECTIVE_PLATFORM_NAME ARCHS
export EXPANDED_CODE_SIGN_IDENTITY EXPANDED_CODE_SIGN_IDENTITY_NAME PRODUCT_BUNDLE_IDENTIFIER CODESIGNING_FOLDER_PATH

# ---------------------------------------------------------------------------
# Idempotency: skip repeated postBuild runs for the same product output.
# The marker lives in TARGET_TEMP_DIR (not inside the .app bundle, so it can
# never leak into the IPA), and is only trusted while python/lib still exists.
# ---------------------------------------------------------------------------
MARKER_FILE=""
if [ -n "${TARGET_TEMP_DIR:-}" ]; then
    MARKER_FILE="$TARGET_TEMP_DIR/agy_python_runtime_installed"
    if [ -f "$MARKER_FILE" ] && [ -d "$CODESIGNING_FOLDER_PATH/python/lib" ]; then
        echo "Python runtime already installed into $CODESIGNING_FOLDER_PATH; skipping."
        exit 0
    fi
fi

# ---------------------------------------------------------------------------
# Source BeeWare utils and install the standard library only.
# install_python resolves paths against $PROJECT_DIR, so pass the path
# RELATIVELY ("Python.xcframework"), never an absolute path.
# ---------------------------------------------------------------------------
cd "$PROJECT_DIR"

# shellcheck source=/dev/null
source "$UTILS_SH"

# Standard library + lib-dynload dylibs only. Do NOT pass app_packages
# packages and do NOT call install_site_packages: app_packages must stay in the
# bundle resource path expected by the runtime.
install_python "$PY_REL"

if [ ! -d "$CODESIGNING_FOLDER_PATH/python/lib" ]; then
    echo "error: install_python completed but $CODESIGNING_FOLDER_PATH/python/lib is missing." >&2
    exit 1
fi

if [ -n "$MARKER_FILE" ]; then
    mkdir -p "$(dirname "$MARKER_FILE")"
    touch "$MARKER_FILE"
fi
echo "Python standard library installed into $CODESIGNING_FOLDER_PATH"