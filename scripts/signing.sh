# Source only. Developer ID and notarization require explicit opt-in.
case "${IMELOCKER_DISTRIBUTION-local}" in
  local) IME_SIGNING=local ;;
  developer-id)
    IME_SIGNING=developer-id
    if [[ "${IMELOCKER_SIGN_IDENTITY:-}" != "Developer ID Application: "?* ]]; then
      echo 'error: set IMELOCKER_SIGN_IDENTITY to the full Developer ID Application name' >&2
      exit 1
    fi
    ;;
  *) echo 'error: IMELOCKER_DISTRIBUTION must be local or developer-id' >&2; exit 1 ;;
esac

# Check the actual signature, including apps reused by --skip-build. A matching
# identity alone does not prove notarization; check that on the final image.
verify_distribution_signature() {
  local path="$1" kind="$2" details
  [[ "$IME_SIGNING" == developer-id ]] || return 0
  details="$(codesign -dv --verbose=4 "$path" 2>&1)"
  if ! grep -Fqx "Authority=$IMELOCKER_SIGN_IDENTITY" <<<"$details" ||
     ! grep -q '^Timestamp=.' <<<"$details" ||
     { [[ "$kind" == app ]] && ! grep -q 'flags=.*runtime' <<<"$details"; }; then
    echo "error: unexpected Developer ID signature, timestamp or runtime settings: $path" >&2
    return 1
  fi
}
