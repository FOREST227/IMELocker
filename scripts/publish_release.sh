#!/usr/bin/env bash
set -euo pipefail
# Hosted tag pushes publish automatically. Developer ID drafts remain opt-in.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
source scripts/signing.sh

fail() { echo "error: $*" >&2; exit 1; }
TAG="${1:?Usage: publish_release.sh TAG [--from-tag|--publish SHA256_OF_MANIFEST]}"
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'expected vMAJOR.MINOR.PATCH'
[[ "${TAG#v}" == "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)" ]] ||
  fail 'tag must match Info.plist'
if [[ "$#" == 3 && "$2" == --from-tag ]]; then
  [[ "$IME_SIGNING" == local && "${IMELOCKER_PUBLIC_ONLY:-0}" == 0 &&
     "${GITHUB_ACTIONS:-}" == true && "${GITHUB_EVENT_NAME:-}" == push &&
     "${GITHUB_REF_TYPE:-}" == tag && "${GITHUB_REF_NAME:-}" == "$TAG" &&
     "${GITHUB_SHA:-}" =~ ^[0-9a-f]{40}$ && "$3" =~ ^[0-9a-f]{64}$ ]] ||
    fail 'automatic releases require the matching tag push and artifact checksum'
  mode=automatic
else
  [[ "$IME_SIGNING" == developer-id ]] || fail 'manual releases require Developer ID'
  case "$#" in
    1) mode=draft ;;
    3)
      [[ "$2" == --publish && "$3" =~ ^[0-9a-f]{64}$ ]] || fail 'expected --publish and the reviewed manifest SHA-256'
      [[ "${IMELOCKER_ACCEPTED_TAG:-}" == "$TAG" ]] || fail 'manual acceptance must name this exact tag'
      mode=publish ;;
    *) fail 'expected TAG [--publish SHA256_OF_MANIFEST]' ;;
  esac
fi

check_tag() {
  local remote_sha
  remote_sha="$(gh api "repos/{owner}/{repo}/commits/$TAG" --jq .sha)" || fail 'unable to resolve tag'
  [[ "$remote_sha" == "$GITHUB_SHA" ]] || fail 'tag no longer points at the tested commit'
}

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

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

if [[ "$mode" == automatic ]]; then
  [[ "$state" == missing ]] || fail 'existing draft: resolve it before retrying; no assets overwritten'
  check_tag
  digest="$(sha256 "build/$manifest")"
  [[ "${digest%% *}" == "$3" ]] || fail 'artifact manifest changed'
  (cd build && sha256 "${DMGS[@]}") | cmp - "build/$manifest" || fail 'artifact checksum mismatch'
  check_images build
  notes="$work/notes.md"
  {
    if [[ -s "docs/releases/$TAG.md" ]]; then
      cat "docs/releases/$TAG.md"
    else
      printf '# 输入法锁定 %s\n' "$TAG"
    fi
    printf '\n推荐下载 %s，适用于 Apple Silicon 和 Intel。\n' "${DMGS[0]}"
    printf '\nGitHub Actions 构建，应用采用 ad-hoc 签名，未经 Developer ID 签名或 Apple 公证。macOS 可能阻止启动。附件含 SHA256SUMS.txt。\n'
  } > "$notes"
  gh release create "$TAG" --draft --verify-tag --title "$TAG" --notes-file "$notes"
  lookup
  [[ "$state" == true ]] || fail 'new draft unavailable'
  gh release upload "$TAG" "${ASSETS[@]}"
elif [[ "$mode" == draft ]]; then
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

# Both paths re-download and verify the exact draft before making it public.
[[ "$state" == true ]] || fail 'cannot publish without an existing draft'
candidate="$release_id"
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
if [[ "$mode" == automatic ]]; then check_tag; fi
gh release edit "$TAG" --draft=false
