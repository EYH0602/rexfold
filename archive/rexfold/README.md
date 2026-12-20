# RexFold

RexFold groups existing Rex Server terminal tabs into projects that you open in Rex.app. The shells keep running on their original servers. Each project has its own tab order and focus.

RexFold serves macOS only. It listens on a fixed `127.0.0.1` port and accepts native clients running under the same macOS user ID. The client must use the exact loopback address and send no `Origin` header, so a browser cannot connect. Remote Control is not needed. Upstream Rex Servers need no RexFold installation. The wire tests use Rex Server `0.1.0-preview.23` (API revision 19); they do not certify native Rex.app behavior or other server versions. RexFold projects expose tiled terminal tabs, not floating, stacked, or mixed-content windows.

## Install and set up a project

When a signed release is available, download `rexfold-<tag>-macos.dmg` and the matching `.sha256` file from [GitHub Releases](https://github.com/EYH0602/rexfold/releases). In the download folder, run `shasum -a 256 -c ./*.dmg.sha256` with only the selected release's receipt present. Open the disk image and run `./rexfold version` from its mounted folder, or copy `rexfold` to a directory on your `PATH`. The binary supports Apple silicon and Intel. If Gatekeeper rejects the image or binary, stop; do not bypass it.

For development on macOS, build with `go build -o ./rexfold ./cmd/rexfold` (Go 1.24 or later). Use `./rexfold` in place of `rexfold` below.

```sh
rexfold init
rexfold project add
rexfold source add
rexfold doctor
rexfold start
```

Use **Add Remote Host…** in Rex.app with the exact address printed by `start`. It starts RexFold now and at login. `rexfold stop` removes that login service without stopping the source servers. To run without creating a login service, use `rexfold serve` and press Ctrl-C in its own terminal to stop it.

## Migrate an existing relay such as Refuto

Rehearse with disposable Rex Server sessions first. Use the native checklist below before touching an existing relay. For the live switch, pause tab and pane changes until verification passes. Do not quit or restart any upstream Rex Server.

### Capture the old relay without changing it

Use a new private directory **outside the repository**. Set `endpoint` to the existing `http://127.0.0.1:PORT` URL, `session_id` to the exact project session ID returned by `session.list`, and `legacy_order` to the installed relay's saved tab-order file. In the example below the address and ID are fictional.

```sh
umask 077
backup=$(mktemp -d "$HOME/.rexfold-migration.XXXXXX")
new_dir="$backup/new-config"  # This path must not exist yet.
endpoint='http://127.0.0.1:39001'
session_id='session:00000000-0000-4000-8000-000000000001'
rex --autostart=false --server "$endpoint" api call session.list
rexfold migrate capture --address "$endpoint" --session-id "$session_id" > "$backup/before.json"
cat "$legacy_order" > "$backup/legacy-order.original"
```

`capture` reads `server.status`, `session.list`, and `session.view`. Rex requires a temporary control connection scoped to the session to read its view; no terminal streams are opened. The file records the old loopback address, Host ID, project name and Session ID, tab order, active tab, focused pane in each tab, and all layer, split and pane IDs and geometry. Save the old relay's startup definition and exact arguments as well. This is how you will restart the old relay at the same address, with the same identity and order file, if the cutover fails.

Put the source tuples from that startup definition in `$backup/sources.json`. Copy each alias and session ID as-is and keep source order. Example shape:

```json
[
  {"alias":"Work","address":"https://rex.example","session_id":"session:00000000-0000-4000-8000-000000000011"},
  {"alias":"Local","address":"unix:///var/run/example-rex.sock","session_id":"session:00000000-0000-4000-8000-000000000012"}
]
```

Store the previous tab order in `$backup/previous-order.json` as a JSON array of exact window IDs in saved order, for example `["window:example-two","window:example-one"]`. If the old file holds objects or keys, extract the IDs without sorting or changing the original file. The saved order must match what `capture` saw. If it differs, resolve the discrepancy on the old relay and capture again before switching.

```sh
jq --slurpfile sources "$backup/sources.json" --slurpfile order "$backup/previous-order.json" \
  '. + {sources:$sources[0], previous_order:$order[0]}' \
  "$backup/before.json" > "$backup/migration.json"
rexfold --config-dir "$new_dir" migrate import --manifest "$backup/migration.json"
```

Import validates the private manifest, exact upstream session IDs and terminal layouts. It ignores unrelated windows that RexFold cannot display and refuses missing, ambiguous or changed tabs. It writes the first project and its order and focus together, into a new directory. It does not take the port, open terminal streams, change a source, or start a service. Do not upload the backup, source addresses, or personal paths.

### Switch and verify, or restore the old relay

Use the old relay's supervisor to stop **only that relay**, including its automatic restart. For a foreground relay, stop it in its own terminal and keep its original launch command. Do not use `pkill`, `rex kill`, or run source-server shutdown commands.

If the old relay is a LaunchAgent, set `legacy_label` to its exact label and `legacy_plist` to its installed definition. Save a copy before stopping it and leave the original file in place.

```sh
(
  set -e
  domain="gui/$(id -u)"
  launchctl print "$domain/$legacy_label" > "$backup/legacy-agent.txt"
  cat "$legacy_plist" > "$backup/legacy-agent.plist"
  launchctl bootout "$domain/$legacy_label"
)
```

```sh
rexfold --config-dir "$new_dir" start
rexfold --config-dir "$new_dir" migrate verify --manifest "$backup/migration.json"
```

`verify` checks that the running relay loaded the selected configuration. It compares the Host and Session IDs, tab order, active and focused IDs, and pane layout to the backup. It uses the source assignments saved at import, and each source must answer a read-only request over the replacement relay's current connection. If sources are still connecting or a layout changes during verification, rerun `verify` once the project is stable. In Rex.app reopen the existing host entry, without re-registering it, and check that Refuto opens with the same tabs, panes and focus. If any check fails, roll back before making terminal or layout changes.

```sh
(
  set -e
  rexfold --config-dir "$new_dir" stop
  # Restore only the old relay's saved order, in the same directory.
  restored_order=$(mktemp "$(dirname "$legacy_order")/.rexfold-order.XXXXXX")
  cat "$backup/legacy-order.original" > "$restored_order"
  mv -f "$restored_order" "$legacy_order"
  # For a foreground relay, run its recorded startup command instead.
  launchctl bootstrap "gui/$(id -u)" "$legacy_plist"
)
```

When the old relay is listening again, compare its identity and layout with the backup. The comparison ignores transient revision and ownership fields. Reopen the existing host in Rex.app. A rollback stops RexFold and restores the old relay only; it does not close or recreate source terminals.

```sh
rexfold migrate capture --address "$endpoint" --session-id "$session_id" > "$backup/after-rollback.json"

layout() {
  jq -cS '{address, host_id, before: (.before | {session_id,label,active_window_id,
    windows:[.windows[] | {window_id,focused_block_id,layers:
      [.layers[] | {layer_id,bounds,layout,blocks:[.blocks[].block_id]}]}]})}' "$1"
}
layout "$backup/before.json" > "$backup/before-layout.json"
layout "$backup/after-rollback.json" > "$backup/restored-layout.json"
cmp "$backup/before-layout.json" "$backup/restored-layout.json"
```

### Check the native app on disposable sessions

Record the actual app build and server versions. Create two disposable Rex Server sources and a second project sharing one source. Use the native app, not just API calls, to check:

1. Register the disposable Projects Host once; both projects appear. Use **+** to create a tab on each source and confirm input reaches only the one selected.
2. Rename a tab and clear the name; check the source and both projects. Drag tabs into a new order, then restart RexFold and confirm that order persists without changing source order.
3. Split a terminal, resize the divider and drag or swap its panes. Check that pane IDs and terminal process IDs did not change.
4. Cancel one close, then confirm a close on a disposable tab. Verify only that tab's panes close. Close a single pane and check that closing the last pane removes the tab.
5. Interrupt one source connection without stopping its server. The offline tabs remain visible while the other source still works. Restore the connection and confirm typing, layout, tab order and process identity, all from the same host registration.

## Build and publish a release

Publish only after native acceptance and the live migration pass. Packaging needs macOS with Apple command-line tools, Go, a valid Developer ID Application signing identity, a `notarytool` Keychain profile, and an existing version tag. Keep credentials out of the repository.

For publication, install `gh` and `jq` and authenticate to GitHub as a repository administrator. Enable [immutable releases](https://docs.github.com/en/code-security/how-tos/secure-your-supply-chain/establish-provenance-and-integrity/prevent-release-changes) and configure an active [tag ruleset](https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-rulesets/creating-rulesets-for-a-repository) for the exact release tag or all tags. Enable **Restrict updates** and **Restrict deletions**, with no exclusions or bypass actors. Keep both settings in place through publication. The script checks them and never changes them.

Choose one release operator. Pause any automation or other operators that can edit the release or its settings until the script reports success.

Set `tag` to the release tag and select the signing identity and profile in your local environment:

```sh
export REXFOLD_SIGNING_IDENTITY REXFOLD_NOTARY_PROFILE
scripts/release-macos.sh package "$tag" ./dist
scripts/release-macos.sh verify "$tag" ./dist
scripts/release-macos.sh publish "$tag" ./dist --confirmed-cutover
```

The script builds from the tag, signs the universal executable with hardened runtime and a trusted timestamp, and signs the disk image with the build's tag and commit inside. It requires Apple's `Accepted` result and validates the stapled ticket before writing the SHA-256 receipt. Publication uploads the verified files to the new draft, checks their GitHub digests, the protection settings, and the tag's commit, then confirms the same asset digests on the immutable release. If publication stops before making the release public, inspect and remove the draft before retrying. If the final check fails, inspect the published release immediately. The `--confirmed-cutover` flag records the operator's decision to proceed; the script does not run or certify the live cutover.

After the immutable release is published, generate the Cask on macOS with `gh` and `jq`. It downloads the matching release files and checks the checksum, signatures, notarization ticket, and signed build commit against the GitHub tag. Run the generator before replacing the existing tap file:

```sh
cask_file=$(mktemp)
scripts/generate-cask.sh "$tag" > "$cask_file" &&
  install -m 644 "$cask_file" "$tap_checkout/Casks/rexfold.rb"
rm -f "$cask_file"
```

Once that file is published in the project's `EYH0602/homebrew-tap` repository, install with `brew install --cask EYH0602/tap/rexfold`. Until then, use the signed disk image.
