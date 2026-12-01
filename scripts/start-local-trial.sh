#!/bin/bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/rexfold-test.XXXXXX")
bin="$work/rexfold"
cfg="$work/config"
printf 'Trial files: %s\n' "$work"
go build -o "$bin" ./cmd/rexfold

if ! source_url=$(rex --autostart=false api call server.status |
  jq -er '.listeners[] | select(.primary and .transport == "unix") | .endpoint'); then
  printf 'Could not find the local Rex Server Unix socket. Open Rex.app and try again.\n' >&2
  exit 1
fi
source_id=$(rex --autostart=false -S "$source_url" new 'RexFold Test Source' --json |
  jq -er '.session_id')

"$bin" --config-dir "$cfg" init
"$bin" --config-dir "$cfg" project add --name 'RexFold Test' --alias Local \
  --address "$source_url" --session-id "$source_id"
"$bin" --config-dir "$cfg" doctor
printf '\nIn Rex.app, use Add Remote Host… with the Projects Host address above.\n'
printf 'Press Ctrl-C to stop RexFold. The test session (%s) stays running.\n' "$source_id"
exec "$bin" --config-dir "$cfg" serve
