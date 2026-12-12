#!/usr/bin/env bash
set -euo pipefail
# ./scripts/build_dmg.sh [VERSION] [universal|arm64|x86_64] [--skip-build]
# --skip-build reuses build/<architecture>/ from build.sh --target all.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/scripts/toolchain.sh"
source "$ROOT_DIR/scripts/signing.sh"
BUILD_DIR="${ROOT_DIR}/build"
APP_NAME="输入法锁定"
PLIST_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${ROOT_DIR}/Resources/Info.plist")"
VERSION="${1:-${PLIST_VERSION}}"
TARGET="${2:-universal}"
if [[ $# -gt 3 || ( $# -eq 3 && "$3" != --skip-build ) ]]; then
  echo 'error: expected [VERSION] [TARGET] [--skip-build]' >&2; exit 1
fi
case "${TARGET}" in
  arm64|x86_64|universal) ;;
  *) echo "error: unsupported target: ${TARGET}" >&2; exit 1 ;;
esac
if [[ "${VERSION}" != "${PLIST_VERSION}" ]]; then
  echo "error: Release ${VERSION} does not match Info.plist ${PLIST_VERSION}; update the source version before packaging." >&2
  exit 1
fi
if [[ "$IME_SIGNING" == developer-id && -z "${IMELOCKER_NOTARY_PROFILE:-}" ]]; then
  echo 'error: Developer ID packaging requires an existing IMELOCKER_NOTARY_PROFILE in Keychain' >&2
  exit 1
fi

if [[ "${3:-}" == --skip-build ]]; then
  APP_PATH="${BUILD_DIR}/${TARGET}/${APP_NAME}.app"
else
  bash "${ROOT_DIR}/build.sh" --target "${TARGET}"
  APP_PATH="${BUILD_DIR}/${APP_NAME}.app"
fi
APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${APP_PATH}/Contents/Info.plist")"
if [[ "${APP_VERSION}" != "${VERSION}" ]]; then
  echo "error: Built app version ${APP_VERSION} does not match ${VERSION}" >&2; exit 1
fi
bash "${ROOT_DIR}/scripts/verify_app.sh" "${APP_PATH}" "${TARGET}"

WORK_DIR="$(mktemp -d "${BUILD_DIR}/dmg-work.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
STAGING_DIR="$WORK_DIR/content"
mkdir "$STAGING_DIR"
DMG_PATH="$WORK_DIR/IMELocker-v${VERSION}-${TARGET}.dmg"
cp -R "${APP_PATH}" "${STAGING_DIR}/"
ln -s /Applications "${STAGING_DIR}/Applications"
retry_hdiutil() {
  local attempt=1
  while true; do
    if "$@"; then
      return 0
    fi
    if [[ "${attempt}" -ge 3 ]]; then
      return 1
    fi
    echo "warn: hdiutil failed (attempt ${attempt}/3), retrying..." >&2
    sleep 2
    attempt=$((attempt + 1))
  done
}

retry_hdiutil hdiutil create -volname "${APP_NAME}" -srcfolder "${STAGING_DIR}" -ov \
  -format UDZO -imagekey zlib-level=9 "${DMG_PATH}"
if [[ "$IME_SIGNING" == developer-id ]]; then
  codesign --force --timestamp --sign "$IMELOCKER_SIGN_IDENTITY" "$DMG_PATH"
  verify_distribution_signature "$DMG_PATH" dmg
  xcrun notarytool submit "$DMG_PATH" --keychain-profile "$IMELOCKER_NOTARY_PROFILE" \
    --wait --output-format json > "$WORK_DIR/result.json"
  python3 -c 'import json, sys
response = json.load(sys.stdin)
if response.get("status") != "Accepted":
    sys.exit("error: notarization not accepted; review submission " + str(response.get("id", "unknown")))' \
    < "$WORK_DIR/result.json"
  xcrun stapler staple "$DMG_PATH"
fi

# Never expose a partially signed or unverified image at the output path.
bash "$ROOT_DIR/scripts/verify_dmg.sh" "$DMG_PATH" "$TARGET" "$APP_PATH"
mv -f "$DMG_PATH" "$BUILD_DIR/"
echo "Built: $BUILD_DIR/${DMG_PATH##*/}"
