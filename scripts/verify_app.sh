#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/scripts/toolchain.sh"
source "$ROOT_DIR/scripts/signing.sh"
APP_PATH="$1"
TARGET="$2"
BINARY="${APP_PATH}/Contents/MacOS/InputSourceLock"
[[ -x "$BINARY" ]] || { echo 'error: application executable missing' >&2; exit 1; }
cmp "$APP_PATH/Contents/Info.plist" "$ROOT_DIR/Resources/Info.plist"
cmp "$APP_PATH/Contents/Resources/AppIcon.icns" "$ROOT_DIR/Resources/AppIcon.icns"
if ! printf '%s\n' "$IME_BUILD_FLAVOR" | cmp - "$APP_PATH/Contents/Resources/BuildFlavor.txt"; then
  echo "error: app build flavor must be $IME_BUILD_FLAVOR; rebuild with matching IMELOCKER_PUBLIC_ONLY" >&2
  exit 1
fi
ACTUAL_ARCHS="$(lipo -archs "${BINARY}")"
case "${TARGET}" in
  universal) EXPECTED_ARCHS='arm64 x86_64' ;;
  arm64|x86_64) EXPECTED_ARCHS="${TARGET}" ;;
  *) echo "error: unsupported architecture: ${TARGET}" >&2; exit 1 ;;
esac
NORMALIZED_ACTUAL="$(printf '%s\n' ${ACTUAL_ARCHS} | LC_ALL=C sort | tr '\n' ' ')"
NORMALIZED_EXPECTED="$(printf '%s\n' ${EXPECTED_ARCHS} | LC_ALL=C sort | tr '\n' ' ')"
if [[ "${NORMALIZED_ACTUAL}" != "${NORMALIZED_EXPECTED}" ]]; then
  echo "error: Expected ${EXPECTED_ARCHS}, found ${ACTUAL_ARCHS}" >&2
  exit 1
fi
codesign --verify --deep --strict "${APP_PATH}"
verify_distribution_signature "$APP_PATH" app
