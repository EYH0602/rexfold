# Source provenance and licenses

**Date:** 2026-11-30

## TL;DR

RexFold's protocol implementation and test fixtures are original Go code. No prototype implementation or Rex source code is included. The project has not selected an outbound license for its original files. The WebSocket dependency is ISC-licensed, and the [third-party notices](THIRD_PARTY_NOTICES.txt) retain that notice and the Go standard library's BSD notice.

## Which terms apply to each file?

| Files | Source | License |
| --- | --- | --- |
| `README.md`, `plans/rexfold.md` | Existing RexFold project documents | No outbound license selected |
| `go.mod`, `go.sum` | RexFold module declaration and Go module checksum metadata | Original project files; no outbound license selected |
| `internal/rex/*.go` | Original RexFold protocol implementation and regression tests | No outbound license selected |
| `cmd/rexfold/*.go`, `internal/{admission,config,launchagent,relay}/*.go` | Original RexFold CLI, project relay, local admission, LaunchAgent support, and tests | No outbound license selected |
| `PROVENANCE.md` | RexFold source and license record | No outbound license selected |
| `THIRD_PARTY_NOTICES.txt` | Verbatim [coder/websocket v1.8.14 notice](https://github.com/coder/websocket/blob/7d7c644330e727379c3e33fddc154ac208b925f3/LICENSE.txt) and [Go 1.24 standard library notice](https://github.com/golang/go/blob/go1.24.0/LICENSE), with RexFold section labels | ISC and BSD-3-Clause respectively; no outbound license selected for the section labels |

## Which sources describe the protocol?

The [Rex API reference](https://www.superlogical.com/rex/docs/reference/api.md) and [Rex Server API guide](https://www.superlogical.com/rex/docs/automate/server-api.md) describe the methods used by the fixtures. The [rex-mcp control client](https://github.com/Transfactor/rex-mcp-public/blob/6fd549a321f9035514f7c5b00b96f3cb8003917b/src/rex/control.ts) (MIT) and [rex-rune control protocol](https://github.com/shuv1337/rex-rune/blob/ca293a90b016f84aaf12490ad452ab031a3e832c/vendor/rexrs/src/protocol.rs) (MIT or Apache-2.0) describe the control envelope and handshake. The same rex-rune revision describes [terminal frames](https://github.com/shuv1337/rex-rune/blob/ca293a90b016f84aaf12490ad452ab031a3e832c/src/wire.rs), [transport](https://github.com/shuv1337/rex-rune/blob/ca293a90b016f84aaf12490ad452ab031a3e832c/src/transport.rs), and [terminal resize metadata](https://github.com/shuv1337/rex-rune/blob/ca293a90b016f84aaf12490ad452ab031a3e832c/src/terminal.rs) (MIT). RexFold uses protocol facts from these references without copying their implementation or documentation text.

RexFold follows the SDK's required `client.reconnect_token` field with an empty string. The terminal relay preserves WebSocket close codes and reasons: the pinned [rex-rune terminal consumer](https://github.com/shuv1337/rex-rune/blob/ca293a90b016f84aaf12490ad452ab031a3e832c/src/connection.rs#L4352-L4364) uses code `4000` to stop instead of reconnecting to a closed pane.

The regression uses an externally installed `rex` executable. It does not package that executable or copy its source. Preview.23 (`c67cc2d0c88ecc86f5d751079b809dd9e9047636`, API revision 19) was observed using an isolated server, temporary socket and state directory, and empty configuration. The test sends input and resize requests over control, checks the terminal stream for live output and resize metadata, and uses `rex capture` to check the upstream PTY independently. Resume is rejected; the fixture opens a fresh stream with a new ticket.

The fixture identifies Superlogical Rex with `rex version` before starting the server. Set `REX_BIN` to select a specific executable.

```sh
go test ./internal/rex -run '^TestRealTerminalRelay$' -count=1 -v
```

The Projects Host integration starts two isolated release-matching Rex preview.23 servers, configures both through the CLI, and verifies virtual identities, independent project order and focus, and synchronized source tabs. The fixture connects to the product service through macOS peer admission; it does not use a native Rex.app session or the user's upstream servers.

```sh
go test -race ./cmd/rexfold ./internal/admission ./internal/config ./internal/launchagent ./internal/relay
```

## What must an artifact distributor include?

Retain `THIRD_PARTY_NOTICES.txt`. Check the license notices for the exact dependencies and toolchain used to produce a binary. Installing the Rex CLI to run tests does not grant permission to redistribute it.
