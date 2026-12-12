#!/usr/bin/env bash
set -euo pipefail
# Read back a *final* DMG, not its staging directory. Never launch the app.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/scripts/toolchain.sh"
source "$ROOT_DIR/scripts/signing.sh"
IMAGE="${1:?Usage: verify_dmg.sh IMAGE ARCH [REFERENCE_APP]}"
ARCH="${2:?Missing target architecture}"
REFERENCE_APP="${3:-}"
[[ -s "$IMAGE" ]] || { echo 'error: missing or empty DMG' >&2; exit 1; }
for attempt in 1 2 3; do
  if hdiutil verify "$IMAGE"; then break; fi
  [[ "$attempt" -lt 3 ]] || { echo 'error: invalid DMG' >&2; exit 1; }
  sleep 2
done
if [[ "$IME_SIGNING" == developer-id ]]; then
  codesign --verify --strict "$IMAGE"
  verify_distribution_signature "$IMAGE" dmg
  xcrun stapler validate "$IMAGE"
fi

MOUNT="$(mktemp -d)"
attached=0
unmount() {
  if [[ "$attached" == 1 ]]; then
    hdiutil detach "$MOUNT" >/dev/null || { echo "error: unable to unmount $MOUNT" >&2; exit 1; }
  fi
  if [[ -d "$MOUNT" ]]; then rmdir "$MOUNT"; fi
}
trap unmount EXIT
hdiutil attach "$IMAGE" -readonly -noautoopen -nobrowse -mountpoint "$MOUNT" >/dev/null
attached=1
[[ "$(readlink "$MOUNT/Applications")" == /Applications ]] || { echo 'error: invalid Applications link' >&2; exit 1; }
APP="$MOUNT/输入法锁定.app"
bash "$ROOT_DIR/scripts/verify_app.sh" "$APP" "$ARCH"
if [[ -n "$REFERENCE_APP" ]]; then
  cmp "$APP/Contents/MacOS/InputSourceLock" "$REFERENCE_APP/Contents/MacOS/InputSourceLock"
fi
echo "Verified read-only: $ARCH"
