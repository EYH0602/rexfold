#!/bin/bash
set -euo pipefail

repo=EYH0602/rexfold
version_pattern='^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+([.-][0-9A-Za-z]+)*)?$'
commit_pattern='^[0-9a-f]{40}$'
developer_id='anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'

fail() { printf '%s\n' "$*" >&2; exit 1; }

github_api() { gh api --hostname github.com "$@"; }
release_git() { git --no-replace-objects "$@"; }

copy_assets() {
  local dir=$1 name=$2
  [[ -f "$dir/$name" && -f "$dir/$name.sha256" && ! -L "$dir/$name" && ! -L "$dir/$name.sha256" ]] ||
    fail "Expected $name and $name.sha256 as regular files."
  cp "$dir/$name" "$dir/$name.sha256" "$work/"
}

check_tag_protection() {
  local tag=$1
  jq -e --arg ref "refs/tags/$tag" '
    .source_type == "Repository" and .target == "tag" and .enforcement == "active" and
    .bypass_actors == [] and
    .conditions.ref_name.exclude == [] and
    any(.conditions.ref_name.include[]; . == $ref or . == "refs/tags/*" or . == "~ALL") and
    any(.rules[]; .type == "update") and any(.rules[]; .type == "deletion")
  ' >/dev/null
}

require_release_protection() {
  local tag=$1 ids id
  [[ $(github_api "repos/$repo/immutable-releases" --jq .enabled) == true ]] ||
    fail 'Enable immutable releases in the GitHub repository before publishing.'
  # GitHub only returns bypass actor details to callers that can edit rules.
  [[ $(github_api "repos/$repo" --jq .permissions.admin) == true ]] ||
    fail 'Publication needs repository administrator access to verify the tag ruleset and its bypass list.'
  ids=$(github_api --paginate "repos/$repo/rulesets?includes_parents=false" \
    --jq '.[] | select(.target == "tag" and .enforcement == "active") | .id')
  while IFS= read -r id; do
    [[ $id =~ ^[0-9]+$ ]] || continue
    if github_api "repos/$repo/rulesets/$id" | check_tag_protection "$tag"; then
      return
    fi
  done <<< "$ids"
  fail "Configure an active repository tag ruleset covering $tag, with Restrict updates and Restrict deletions, no exclusions and no bypass actors."
}

check_release_assets() {
  local id=$1 phase=$2 tag=$3 name=$4 digest=$5 receipt_digest=$6
  jq -e --arg id "$id" --arg phase "$phase" --arg tag "$tag" --arg name "$name" \
    --arg digest "sha256:$digest" --arg receipt "sha256:$receipt_digest" '
    (.id | tostring) == $id and .tag_name == $tag and
    (if $phase == "draft" then .draft == true else .draft == false and .immutable == true end) and
    (.assets | length == 2 and
      any(.[]; .name == $name and .state == "uploaded" and .digest == $digest) and
      any(.[]; .name == ($name + ".sha256") and .state == "uploaded" and .digest == $receipt))
  ' >/dev/null
}

draft_upload_endpoint() {
  local id=$1 template=$2 endpoint
  [[ $id =~ ^[0-9]+$ ]] || fail 'GitHub did not return an ID for the draft release.'
  endpoint="https://uploads.github.com/repos/$repo/releases/$id/assets"
  [[ $template == "$endpoint{?name,label}" ]] ||
    fail 'GitHub returned an unexpected upload URL for the new draft.'
  printf '%s\n' "$endpoint"
}

upload_draft_assets() (
  # Keep credentials out of arguments, files, and shell traces.
  set +x
  local endpoint=$1 name=$2 token asset
  token=$(gh auth token --hostname github.com)
  [[ $token =~ ^[a-zA-Z0-9_.-]+$ ]] || fail 'GitHub did not provide a usable authentication token.'
  for asset in "$name" "$name.sha256"; do
    printf 'Authorization: Bearer %s\n' "$token" |
      /usr/bin/curl --disable --proto '=https' --silent --show-error --fail \
        --header @- --header 'Content-Type: application/octet-stream' \
        --data-binary "@$work/$asset" "$endpoint?name=$asset" > /dev/null
  done
)
asset_name() { printf 'rexfold-%s-macos.dmg\n' "$1"; }

check_checksum() {
  local dir=$1 name=$2 digest
  [[ -f "$dir/$name" && -f "$dir/$name.sha256" && ! -L "$dir/$name" && ! -L "$dir/$name.sha256" ]] ||
    fail "Expected $name and $name.sha256 as regular files."
  digest=$(/usr/bin/shasum -a 256 < "$dir/$name") || return
  digest=${digest%% *}
  /usr/bin/cmp -s <(printf '%s  %s\n' "$digest" "$name") "$dir/$name.sha256" ||
    fail "Checksum mismatch or invalid receipt for $name."
  printf '%s\n' "$digest"
}

verify_signature() {
  local file=$1 details runtime_pattern='flags=0x[[:xdigit:]]+\([^)]*runtime[^)]*\)'
  shift
  /usr/bin/codesign --verify --strict "-R=$developer_id" "$@" "$file" >&2
  details=$(/usr/bin/codesign -d --verbose=4 "$@" "$file" 2>&1)
  [[ $details == *$'\nTimestamp='* ]] || fail "No trusted signing timestamp for $file."
  if [[ $# != 0 && ! $details =~ $runtime_pattern ]]; then
    fail "Hardened runtime is missing for $file ($*)."
  fi
}

verify_arches() {
  local archs
  archs=$(xcrun lipo -archs "$1")
  [[ $archs == 'arm64 x86_64' || $archs == 'x86_64 arm64' ]] ||
    fail "Expected arm64 and x86_64 in $1; found: $archs"
}

remote_tag_commit() {
  local ref=$1 depth object kind sha
  local selector='[.object.type, .object.sha] | @tsv'
  object=$(github_api "repos/$repo/git/ref/tags/$ref" --jq "$selector") || return
  for ((depth=0; depth<16; depth++)); do
    kind=${object%%$'\t'*}
    sha=${object#*$'\t'}
    [[ $sha =~ $commit_pattern ]] || fail "GitHub returned an invalid tag object for $ref."
    case "$kind" in
      commit) printf '%s\n' "$sha"; return ;;
      tag) object=$(github_api "repos/$repo/git/tags/$sha" --jq "$selector") || return ;;
      *) fail "GitHub tag $ref does not identify a commit." ;;
    esac
  done
  fail "Too many annotated tag references for $ref."
}

check_build_provenance() {
  local file=$1 tag=$2 expected_commit=$3 recorded_tag recorded_commit
  [[ -f $file && ! -L $file ]] || fail 'The signed image has no build provenance.'
  {
    IFS= read -r recorded_tag && IFS= read -r recorded_commit
  } < "$file" || fail 'The signed image build provenance is invalid.'
  recorded_commit=${recorded_commit#commit=}
  if [[ $recorded_tag != "tag=$tag" || ! $recorded_commit =~ $commit_pattern ]] ||
    ! /usr/bin/cmp -s <(printf 'tag=%s\ncommit=%s\n' "$tag" "$recorded_commit") "$file"; then
    fail "The signed image build provenance does not identify $tag."
  fi
  [[ -z $expected_commit || $recorded_commit == "$expected_commit" ]] ||
    fail "The signed image was built from a different commit than $tag."
}

verify_image() {
  local image=$1 tag=$2 commit=$3 arch
  verify_signature "$image"
  xcrun stapler validate "$image" >&2
  /usr/sbin/spctl --assess --type open --context context:primary-signature --verbose=2 "$image" >&2
  mkdir "$work/mount"
  /usr/bin/hdiutil attach "$image" -readonly -nobrowse -noautoopen -mountpoint "$work/mount" >&2
  mounted=$work/mount
  [[ -f "$mounted/rexfold" && -x "$mounted/rexfold" && ! -L "$mounted/rexfold" &&
    -s "$mounted/THIRD_PARTY_NOTICES.txt" && ! -L "$mounted/THIRD_PARTY_NOTICES.txt" ]] ||
    fail 'The disk image must contain rexfold and THIRD_PARTY_NOTICES.txt.'
  check_build_provenance "$mounted/BUILD_PROVENANCE.txt" "$tag" "$commit"
  verify_arches "$mounted/rexfold"
  for arch in arm64 x86_64; do
    verify_signature "$mounted/rexfold" --architecture "$arch"
  done
  /usr/bin/hdiutil detach "$mounted" >&2
  mounted=''
}

build_slices() (
  local source=$1 stage=$2 tag=$3 arch goroot go_version go_license vendored license d sys_dir sys_version
  cd "$source"
  export CGO_ENABLED=0 GOOS=darwin GOAMD64=v1 GOARM64=v8.0 GOWORK=off GOFLAGS=
  goroot=$(go env GOROOT)
  go_version=$(go env GOVERSION)
  go_license=$goroot/LICENSE
  # Homebrew installs the license beside libexec rather than inside GOROOT.
  if [[ ! -f $go_license && ${goroot##*/} == libexec ]]; then
    go_license=$goroot/../LICENSE
  fi
  cp THIRD_PARTY_NOTICES.txt "$stage/"
  {
    printf '\nGo standard library (%s)\n\n' "$go_version"
    cat "$go_license"
    if [[ -f "$goroot/PATENTS" ]]; then
      printf '\n'
      cat "$goroot/PATENTS"
    fi
  } >> "$stage/THIRD_PARTY_NOTICES.txt"
  for arch in arm64 amd64; do
    export GOARCH=$arch
    go build -mod=readonly -buildvcs=false -trimpath -ldflags "-X main.version=$tag" -o "$work/rexfold-$arch" ./cmd/rexfold
    go list -mod=readonly -deps -f '{{.Dir}}' ./cmd/rexfold >> "$work/dependency-dirs"
  done
  while IFS= read -r vendored; do
    [[ $vendored == "$goroot/src/vendor/"* ]] || continue
    d=$vendored
    until [[ -f "$d/LICENSE" ]]; do
      d=${d%/*}
      [[ $d == "$goroot/src/vendor/"* ]] || fail "Missing license for $vendored."
    done
    printf '%s\n' "$d"
  done < "$work/dependency-dirs" > "$work/license-dirs"
  while IFS= read -r license; do
    printf '\nGo vendored dependency: %s\n\n' "${license#"$goroot/src/vendor/"}"
    cat "$license/LICENSE"
    if [[ -f "$license/PATENTS" ]]; then
      printf '\n'
      cat "$license/PATENTS"
    fi
  done < <(LC_ALL=C sort -u "$work/license-dirs") >> "$stage/THIRD_PARTY_NOTICES.txt"
  sys_dir=$(go list -mod=readonly -m -f '{{.Dir}}' golang.org/x/sys)
  sys_version=$(go list -mod=readonly -m -f '{{.Version}}' golang.org/x/sys)
  {
    printf '\ngolang.org/x/sys %s\n\n' "$sys_version"
    cat "$sys_dir/LICENSE"
    if [[ -f "$sys_dir/PATENTS" ]]; then
      printf '\n'
      cat "$sys_dir/PATENTS"
    fi
  } >> "$stage/THIRD_PARTY_NOTICES.txt"
)

package_assets() {
  local commit=$1 dir=$2 tag=$3 name=$4 identity profile stage image result
  identity=${REXFOLD_SIGNING_IDENTITY:?Select the exact Developer ID Application identity in your Keychain.}
  profile=${REXFOLD_NOTARY_PROFILE:?Select a notarytool Keychain profile.}
  if [[ $identity != 'Developer ID Application: '* ]] ||
    ! /usr/bin/security find-identity -v -p codesigning | /usr/bin/awk -v id="$identity" 'index($0,"\"" id "\""){ok=1} END{exit !ok}'; then
    fail 'The selected Developer ID Application identity is not valid or available in the Keychain.'
  fi
  xcrun notarytool history --keychain-profile "$profile" --output-format json >/dev/null
  stage="$work/RexFold"
  image="$work/$name"
  result="$work/notarization.json"
  mkdir "$work/source" "$stage"
  release_git archive "$commit" | /usr/bin/tar -x -C "$work/source"
  build_slices "$work/source" "$stage" "$tag"
  xcrun lipo -create "$work/rexfold-arm64" "$work/rexfold-amd64" -output "$stage/rexfold"
  verify_arches "$stage/rexfold"
  [[ $("$stage/rexfold" version) == "$tag" ]] || fail 'The built executable does not report the release tag.'
  printf 'tag=%s\ncommit=%s\n' "$tag" "$commit" > "$stage/BUILD_PROVENANCE.txt"
  /usr/bin/codesign --force --options runtime --timestamp --sign "$identity" "$stage/rexfold"
  /usr/bin/hdiutil create -quiet -fs HFS+ -format UDZO -srcfolder "$stage" -volname "RexFold $tag" "$image"
  /usr/bin/codesign --timestamp --sign "$identity" "$image"
  xcrun notarytool submit "$image" --keychain-profile "$profile" --wait --output-format json > "$result"
  if [[ $(/usr/bin/plutil -extract status raw -o - "$result") != Accepted ]]; then
    cat "$result" >&2
    fail 'Apple did not accept the disk image for notarization.'
  fi
  xcrun stapler staple "$image"
  verify_image "$image" "$tag" "$commit"
  (cd "$work" && /usr/bin/shasum -a 256 "$name" > "$name.sha256")
  # Link temporary output files into place without replacing existing assets.
  (
    cd "$dir"
    tmp=$(mktemp -d .rexfold-assets.XXXXXX)
    trap 'rm -rf -- "$tmp"' EXIT
    cp "$image" "$work/$name.sha256" "$tmp/"
    ln "$tmp/$name" "$name"
    if ! ln "$tmp/$name.sha256" "$name.sha256"; then
      rm -- "$name"
      exit 1
    fi
  )
  printf '%s\n' "$dir/$name" "$dir/$name.sha256"
}

publish_assets() {
  local commit=$1 dir=$2 tag=$3 name=$4 remote notes id draft endpoint digest receipt prerelease=false
  require_release_protection "$tag"
  # Check the exact bytes that will be uploaded, not files in a shared directory.
  copy_assets "$dir" "$name"
  digest=$(check_checksum "$work" "$name")
  receipt=$(/usr/bin/shasum -a 256 < "$work/$name.sha256")
  verify_image "$work/$name" "$tag" "$commit"
  remote=$(remote_tag_commit "$tag")
  [[ $remote == "$commit" ]] || fail 'The local tag and signed image must match the existing GitHub tag.'
  [[ $tag != *-* ]] || prerelease=true
  notes="Universal macOS command line binary (Apple silicon and Intel). Download both assets into the same folder and run \`shasum -a 256 -c $name.sha256\` there. Open the signed, notarized disk image. Run \`./rexfold version\` from the mounted image, or copy \`rexfold\` to a directory on your PATH. Do not bypass Gatekeeper if it rejects the download. [Install and migrate](https://github.com/$repo/blob/$tag/README.md)."
  draft=$(github_api -X POST "repos/$repo/releases" -f tag_name="$tag" -f target_commitish="$commit" \
    -f name="RexFold $tag" -f body="$notes" -F draft=true -F prerelease="$prerelease")
  id=$(jq -er .id <<< "$draft")
  endpoint=$(draft_upload_endpoint "$id" "$(jq -er .upload_url <<< "$draft")")
  upload_draft_assets "$endpoint" "$name"
  github_api "repos/$repo/releases/$id" | check_release_assets "$id" draft "$tag" "$name" "$digest" "${receipt%% *}" ||
    fail 'GitHub draft assets do not match the verified files; the release was left as a draft.'
  require_release_protection "$tag"
  [[ $(remote_tag_commit "$tag") == "$commit" ]] || fail 'The GitHub tag moved during draft upload; the release was left as a draft.'
  github_api -X PATCH "repos/$repo/releases/$id" -F draft=false |
    check_release_assets "$id" published "$tag" "$name" "$digest" "${receipt%% *}" ||
    fail 'GitHub did not return the exact verified assets in an immutable published release. Inspect the release immediately.'
  printf 'https://github.com/%s/releases/tag/%s\n' "$repo" "$tag"
}

cleanup() {
  if [[ -n ${mounted:-} ]]; then
    # Do not remove a mounted path if detach fails.
    /usr/bin/hdiutil detach "$mounted" >&2 || return
  fi
  rm -rf -- "$work"
}

main() {
  if [[ $# -lt 3 || ! $2 =~ $version_pattern ]]; then
    fail "Usage: $0 {package|verify} TAG DIRECTORY | $0 publish TAG DIRECTORY --confirmed-cutover"
  fi
  local cmd=$1 tag=$2 dir=$3 name commit='' digest
  case "$cmd" in
    package|verify) [[ $# == 3 ]] || fail "$cmd takes exactly TAG and DIRECTORY." ;;
    publish) [[ $# == 4 && $4 == --confirmed-cutover ]] || fail 'Finish native acceptance and the live migration before confirming cutover.' ;;
    *) fail "Unknown release command: $cmd" ;;
  esac
  [[ $(uname -s) == Darwin ]] || fail 'Release verification requires macOS and the Apple command line tools.'
  if [[ $cmd == package ]]; then
    mkdir -p -- "$dir"
  fi
  dir=$(cd -- "$dir" && pwd -P)
  name=$(asset_name "$tag")
  local checkout
  checkout=$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
  if release_git -C "$checkout" show-ref --verify --quiet "refs/tags/$tag"; then
    commit=$(release_git -C "$checkout" rev-parse --verify "refs/tags/$tag^{commit}") ||
      fail "Local tag $tag does not identify a commit."
  elif [[ $cmd != verify ]]; then
    fail "No local tag $tag."
  fi
  cd "$checkout"
  if [[ $cmd == package ]]; then
    [[ ! -e "$dir/$name" && ! -L "$dir/$name" && ! -e "$dir/$name.sha256" && ! -L "$dir/$name.sha256" ]] ||
      fail 'The output directory already contains release assets for this tag.'
  fi
  umask 077
  work=$(mktemp -d "${TMPDIR:-/tmp}/rexfold-release.XXXXXX")
  mounted=''
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  case "$cmd" in
    package) package_assets "$commit" "$dir" "$tag" "$name" ;;
    verify) copy_assets "$dir" "$name"; digest=$(check_checksum "$work" "$name"); verify_image "$work/$name" "$tag" "$commit"; printf '%s\n' "$digest" ;;
    publish) publish_assets "$commit" "$dir" "$tag" "$name" ;;
  esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
