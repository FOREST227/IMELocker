#!/usr/bin/env bash
set -euo pipefail
# TAG prepares a draft. TAG --publish SHA256 promotes that exact draft, never a rebuild.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
source scripts/signing.sh

fail() { echo "error: $*" >&2; exit 1; }
TAG="${1:?Usage: publish_release.sh TAG [--publish SHA256_OF_MANIFEST]}"
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'expected vMAJOR.MINOR.PATCH'
[[ "${TAG#v}" == "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)" ]] ||
  fail 'tag must match Info.plist'
[[ "$IME_SIGNING" == developer-id ]] || fail 'ad-hoc builds cannot enter the release channel'
case "$#" in
  1) mode=draft ;;
  3)
    [[ "$2" == --publish && "$3" =~ ^[0-9a-f]{64}$ ]] || fail 'expected --publish and the reviewed manifest SHA-256'
    [[ "${IMELOCKER_ACCEPTED_TAG:-}" == "$TAG" ]] || fail 'manual acceptance must name this exact tag'
    mode=publish ;;
  *) fail 'expected TAG [--publish SHA256_OF_MANIFEST]' ;;
esac

# Only an empty *successful*, paginated query means "missing". A timeout,
# permissions error, malformed response or duplicated tag must not trigger create.
lookup() {
  local row
  row="$(gh api --paginate 'repos/{owner}/{repo}/releases?per_page=100' \
    --jq ".[] | select(.tag_name == \"$TAG\") | [.id, .draft] | @tsv")" || fail 'unable to query release state'
  if [[ -z "$row" ]]; then
    state=missing
    release_id=
  else
    [[ "$row" != *$'\n'* ]] || fail 'ambiguous release state'
    IFS=$'\t' read -r release_id state <<< "$row"
    [[ "$release_id" =~ ^[0-9]+$ && ( "$state" == true || "$state" == false ) ]] ||
      fail 'unexpected release state'
  fi
}

lookup
if [[ "$state" == false ]]; then
  echo "Release $TAG is already published; preserving its existing assets."
  exit 0
fi
ARCHS=(universal x86_64 arm64)
DMGS=()
ASSETS=()
for arch in "${ARCHS[@]}"; do
  name="IMELocker-$TAG-$arch.dmg"
  DMGS+=("$name")
  ASSETS+=("build/$name")
done
manifest=SHA256SUMS.txt
ASSETS+=("build/$manifest")

check_images() {
  local dir="$1" arch
  for arch in "${ARCHS[@]}"; do
    bash scripts/verify_dmg.sh "$dir/IMELocker-$TAG-$arch.dmg" "$arch"
  done
}

sha256() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$@"; else sha256sum "$@"; fi
}

if [[ "$mode" == draft ]]; then
  notes="docs/releases/$TAG.md"
  [[ -s "$notes" ]] || fail "missing release notes: $notes"
  check_images build
  (cd build && sha256 "${DMGS[@]}") > "build/$manifest"
  if [[ "$state" == missing ]]; then
    gh release create "$TAG" --draft --verify-tag --title "$TAG" --notes-file "$notes"
  fi
  lookup
  [[ "$state" == true ]] || fail 'release is no longer a draft'
  gh release upload "$TAG" "${ASSETS[@]}" --clobber
  echo "Draft only. Review all files and retain this manifest SHA-256:"
  sha256 "build/$manifest"
  exit 0
fi

# Approval uses only the exact assets already attached to the remote draft.
[[ "$state" == true ]] || fail 'cannot publish without an existing draft'
candidate="$release_id"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
list_assets() {
  gh api --paginate "repos/{owner}/{repo}/releases/$candidate/assets?per_page=100" \
    --jq '.[] | [.id, .name] | @tsv' | LC_ALL=C sort
}
list_assets > "$work/assets"
printf '%s\n' "${DMGS[@]}" "$manifest" | LC_ALL=C sort > "$work/expected"
cut -f2- "$work/assets" | LC_ALL=C sort | cmp - "$work/expected" || fail 'unexpected or missing assets'
while IFS=$'\t' read -r id name; do
  [[ "$id" =~ ^[0-9]+$ ]] || fail 'invalid release asset id'
  gh api -H 'Accept: application/octet-stream' "repos/{owner}/{repo}/releases/assets/$id" > "$work/$name"
done < "$work/assets"
digest="$(sha256 "$work/$manifest")"
[[ "${digest%% *}" == "$3" ]] || fail 'manifest differs from the one reviewed'
(cd "$work" && sha256 "${DMGS[@]}") | cmp - "$work/$manifest" || fail 'image checksum mismatch'
check_images "$work"
lookup
[[ "$state" == true && "$release_id" == "$candidate" ]] || fail 'draft changed during verification'
list_assets | cmp - "$work/assets" || fail 'assets changed during verification'
gh release edit "$TAG" --draft=false
