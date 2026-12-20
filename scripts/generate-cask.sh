#!/bin/bash
set -euo pipefail

scripts=$(cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/release-macos.sh
source "$scripts/release-macos.sh"

check_release() {
  local tag=$1 name=$2
  jq -e --arg tag "$tag" --arg name "$name" '
    .tag_name == $tag and .draft == false and .immutable == true and
    ([.assets[].name] | (map(select(. == $name)) | length) == 1 and
                      (map(select(. == ($name + ".sha256"))) | length) == 1)
  ' >/dev/null
}

render_cask() {
  local tag=$1 digest=$2
  [[ $tag =~ $version_pattern && $digest =~ ^[0-9a-f]{64}$ ]] || fail 'Invalid release version or digest.'
  cat <<EOF
cask "rexfold" do
  version "${tag#v}"
  sha256 "$digest"

  url "https://github.com/$repo/releases/download/v#{version}/rexfold-v#{version}-macos.dmg"
  name "RexFold"
  desc "Group terminal tabs from several Rex servers into local projects"
  homepage "https://github.com/$repo"

  binary "rexfold"
end
EOF
}

main() {
  if [[ $# != 1 || ! $1 =~ $version_pattern ]]; then
    fail "Usage: $0 TAG > Casks/rexfold.rb"
  fi
  [[ $(uname -s) == Darwin ]] || fail 'Generating a Cask requires macOS to verify the published Apple signature and ticket.'
  local tag=$1 name digest commit
  name=$(asset_name "$tag")
  if ! github_api "repos/$repo/releases/tags/$tag" | check_release "$tag" "$name"; then
    fail 'The GitHub tag must have an immutable published release with the disk image and its checksum.'
  fi
  umask 077
  work=$(mktemp -d "${TMPDIR:-/tmp}/rexfold-cask.XXXXXX")
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  gh release download "$tag" --repo "github.com/$repo" --pattern "$name" --pattern "$name.sha256" --dir "$work" >&2
  digest=$(check_checksum "$work" "$name")
  commit=$(remote_tag_commit "$tag")
  verify_image "$work/$name" "$tag" "$commit"
  render_cask "$tag" "$digest"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
