# Source from build/test scripts. Honor a per-command override first; never
# mutate the user's global xcode-select setting or replace tools on PATH.
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  ime_selected="$(xcode-select -p 2>/dev/null || true)"
  if [[ -x "${ime_selected}/usr/bin/xcodebuild" && "${ime_selected}" == */Contents/Developer ]]; then
    export DEVELOPER_DIR="${ime_selected}"
  elif [[ -x /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  fi
  unset ime_selected
fi

IME_SWIFT_FLAGS=(-swift-version 6 -strict-concurrency=complete)
case "${IMELOCKER_PUBLIC_ONLY:-0}" in
  0) IME_BUILD_FLAVOR=standard ;;
  1) IME_BUILD_FLAVOR=public-only; IME_SWIFT_FLAGS+=(-D IMELOCKER_PUBLIC_ONLY) ;;
  *) echo 'error: IMELOCKER_PUBLIC_ONLY must be 0 or 1' >&2; exit 1 ;;
esac

ime_toolchain_summary() {
  xcodebuild -version
  swiftc --version
  xcrun --sdk macosx --show-sdk-version
  echo "Build: macOS 12.0 | ${IME_SWIFT_FLAGS[*]}"
}
