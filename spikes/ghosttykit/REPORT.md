# Gate 0 Experiment A — `GhosttyKit` / `libghostty` Embedding on macOS

**Date:** 2026-12-20
**Status:** Complete
**Verdict:** **Conditional Go** for native macOS Swift/AppKit + `GhosttyKit` (`libghostty-internal`)

---

## 1. Executive Summary

Embedding full `GhosttyKit` / `libghostty-internal` in a standalone Swift 6 / AppKit macOS app **works cleanly and delivers the calm Metal + CoreText rendering quality ReGroup wants**:

- A minimal standalone Swift 6 app (`spikes/ghosttykit/Sources/main.swift`) compiled with zero warnings into an **11 MB** arm64 binary and rendered **two independent split terminal surfaces** (`/dev/ttys016` and `/dev/ttys030`) with a 1 px hairline divider at **~99.5 MB RSS / 0.0% idle CPU**.
- Building Ghostty `v1.4.0` (`83fb95624b0439ee660c2679b43b38c8b63769cd`) from source with installed **Zig 0.17.1** completed **249/257 steps in 1m 32s** and failed solely because this machine does not have Xcode's optional `MetalToolchain` component downloaded.

The verdict is **Conditional Go** (not unconditional Go) because of four real engineering constraints verified against Ghostty's source:

1. **Internal, unstable C API:** `include/ghostty.h` explicitly warns it is `"libghostty-internal"` for Ghostty's macOS app only, with measurable drift even over 6 weeks (`v1.4.0` vs `e92100b9874c`).
2. **Substantial AppKit glue required:** ReGroup cannot skip Ghostty's input/IME/clipboard/accessibility layer — Ghostty `v1.4.0` carries **9,455 lines** of Swift wrapper code across `Surface View/` + `Ghostty.{App,Input,Surface}.swift`.
3. **No custom I/O backend:** `src/termio/backend.zig` defines only `pub const Kind = enum { exec };`. ReGroup must launch a **PTY attach helper command** per surface unless it forks Ghostty core.
4. **Swift 6 concurrency trap:** C runtime callbacks (`wakeup_cb`, `action_cb`) are invoked on background threads; closures declared inside a `@MainActor` type trap with `SIGTRAP` (`_swift_task_checkIsolatedSwift`) at launch.

---

## 2. Environment & Versions Tested

| Component | Version / Detail |
| --- | --- |
| macOS | 27.3 (`26C62`, `arm64`, `Darwin 27.3.0`) |
| Xcode | 27.3 (`27C47`) |
| `xcrun swiftc` (used for build) | Apple Swift 6.4.4 (`swiftlang-6.4.4.3.6`, target `arm64-apple-macosx27.3.0`) |
| Bare `swiftc` in `PATH` | Standalone `swift-6.3-RELEASE.xctoolchain` (incompatible with macOS 27.3 SDK: `unknown argument: '-target-arch-variant'`) |
| Zig | `0.17.1` (`/opt/homebrew/bin/zig`) |
| `/Applications/Ghostty.app` | `1.4.0` (build `18457`, commit `83fb95624`) |
| Source checkout tested | `ghostty-org/ghostty` tag `v1.4.0` (`83fb95624b0439ee660c2679b43b38c8b63769cd`) |
| Prebuilt XCFramework tested | `Lakr233/libghostty-spm` release `upstream.e92100b9874c` (Ghostty commit `e92100b9874c33aa8a1d6b27304a19758ca42e04`, 2026-12-07) |
| Other prebuilt checked | `sethdeckard/libghostty-spm` `v0.4.0` (Ghostty `v1.4.0-7-g46e9dc9a9`, 2026-10-28, applies 2 patches) |

> **Toolchain note:** On this machine, always invoke `xcrun swiftc` (or Xcode) instead of bare `swiftc` so compiler flags match the macOS 27.3 SDK.

---

## 3. Source Build Attempt vs. Prebuilt XCFramework

### 3.1 Building Ghostty `v1.4.0` from Source with Zig 0.17.1

Ghostty `v1.4.0`'s `build.zig.zon` pins `.minimum_zig_version = "0.17.0"`, which matches installed Zig `0.17.1`.

Command run (in `/tmp/ghostty-spike/ghostty`, shallow clone `--depth 1 --branch v1.4.0`):

```bash
zig build -Demit-xcframework=true -Dxcframework-target=native -Demit-macos-app=false -Doptimize=ReleaseFast
```

Result:
- **Duration:** `1m 31.85s` (`280.45s user`, `27.56s system`, `335% cpu`)
- **Progress:** `249/257 steps succeeded (1 failed)`
- **Exact failure:**

```text
error: error: cannot execute tool 'metal' due to missing Metal Toolchain; use: xcodebuild -downloadComponent MetalToolchain
error: process exited with code 1
failed command: /usr/bin/xcrun -sdk macosx metal -o ./.zig-cache/o/e8aeac06f240715c597b3d2cc5ae8118/Ghostty.ir -c ./src/renderer/shaders/shaders.metal -mmacos-version-min=13.0.0
```

We did **not** run `xcodebuild -downloadComponent MetalToolchain` to avoid modifying global Xcode components during the spike. Once a developer/CI machine has that component installed, building an unpatched native `GhosttyKit.xcframework` directly from Ghostty `v1.4.0` with Zig `0.17.1` looks completely viable (~90 s cold build with cached deps).

Also check Ghostty's `src/build/GhosttyXCFramework.zig:39-41`:
- Output path: `macos/GhosttyKit.xcframework`
- Headers copied: only `include/ghostty.h` and `include/module.modulemap` (module name `GhosttyKit`)
- Extra linker flags from `macos/Ghostty.xcodeproj/project.pbxproj`: `-lc++` (upstream uses `-lstdc++`) and `Carbon.framework` (plus standard AppKit/Metal/CoreText/IOSurface/QuartzCore/CoreGraphics/CoreVideo/MetalKit/UniformTypeIdentifiers/UserNotifications).

### 3.2 Prebuilt XCFramework Evaluation

| Option | Upstream Commit | Module Name | Patches Applied | macOS Slice Size | Notes |
| --- | --- | --- | --- | --- | --- |
| Source build (`ghostty-org/ghostty`) | `v1.4.0` (`83fb95624`) | `GhosttyKit` | None | Native arm64 | Needs `MetalToolchain` installed |
| `Lakr233/libghostty-spm` (`upstream.e92100b9874c`) | `e92100b98` (2026-12-07) | `libghostty` | **Yes** (`source.patch`: Darwin static lib install, smooth scrolling API, selection viewport) | 43 MB fat `libghostty.a` (82 MB zip incl. iOS/visionOS) | Ships `Headers/Licenses/` + `manifest.json`; adds `#pragma clang assume_nonnull begin` |
| `sethdeckard/libghostty-spm` (`v0.4.0`) | `v1.4.0-7-g46e9dc9a9` (2026-10-28) | `GhosttyKit` | **Yes** (`0001-surface-read-text-format.patch`, `0002-surface-history-and-initial-output.patch`) | ~44 MB zip | macOS-focused |

> **Recommendation on packaging:** For production ReGroup, prefer **building an unpatched pinned Ghostty tag in CI / reproducibly with Zig** rather than depending on third-party patched SPM forks (unless a specific upstream patch is audited and intentionally adopted).

---

## 4. Working Spike App Verification

Files added under `spikes/ghosttykit/`:
- [Sources/main.swift](Sources/main.swift) — minimal Swift 6 / AppKit host embedding 2 split `ghostty_surface_t` panes in a calm dark window (`#131417` background, `#23262c` 1 px hairline divider, hidden titlebar, custom muted ANSI palette)
- [build.sh](build.sh) — compiles with `xcrun swiftc -parse-as-library -O -swift-version 6` against either `GhosttyKit` (source build) or `libghostty` (`Lakr233/libghostty-spm`) module layouts

### 4.1 Build & Run Steps

```bash
# Against the downloaded prebuilt xcframework (or omit GHOSTTY_XCFRAMEWORK after a source build):
GHOSTTY_XCFRAMEWORK=/tmp/ghostty-spike/prebuilt/GhosttyKit.xcframework \
  ./spikes/ghosttykit/build.sh

# Launch:
./spikes/ghosttykit/.build/ReGroupGhosttySpike.app/Contents/MacOS/ReGroupGhosttySpike
```

### 4.2 Observed Results

- **Compile:** Zero warnings, zero errors under Swift 6 strict concurrency (`-swift-version 6`).
- **Binary size:** `11 MB` Mach-O executable (`ReGroupGhosttySpike`).
- **Runtime:**
  - `ghostty_info version=1.4.1-HEAD+e92100b98 build_mode=2` (`ReleaseFast`)
  - Left pane: `/dev/ttys016`, `pid 77680`, `33x63`, interactive `/bin/zsh -f -i` prompt, crisp ANSI palette swatches
  - Right pane: `/dev/ttys030`, `pid 77681`, `33x63`, interactive `/bin/zsh -f -i` prompt
  - Footprint (2 panes + 2 zsh shells): **`101,840 KB` RSS (~99.5 MB)**, **`0.0%` idle CPU**
  - Screenshot captured at `ghosttykit-split-spike.png` (saved in agent artifact directory).
- **Notable minor gap observed:** `$TERM` reported `xterm-256color` instead of `xterm-ghostty` because the spike `.app` bundle did not copy Ghostty's `terminfo` / `Resources/ghostty/` assets. Production bundling must copy Ghostty's terminfo/resources or verify `TERMINFO_DIRS`.

### 4.3 Real Bugs Caught During the Spike

1. **Swift 6 `@MainActor` C-callback crash (`SIGTRAP`, exit 133):**
   Registering inline closures for `action_cb` inside `@MainActor final class GhosttyHost` caused Swift 6 to emit `_swift_task_checkIsolatedSwift`. When Ghostty's background IO/render thread (thread 14) called `action_cb`, the app crashed immediately in `_dispatch_assert_queue_fail`.
   - *Fix:* All 6 C callbacks in `ghostty_runtime_config_s` must be top-level `nonisolated` free functions that marshal UI/state work via `DispatchQueue.main.async` (and pass raw pointers as `UInt` bit patterns to satisfy Swift 6 region isolation).
2. **`NSView` layer-hosting ordering (`src/renderer/Metal.zig:97-108`):**
   Ghostty assigns its own `IOSurfaceLayer` to `view.layer` *before* setting `view.wantsLayer = true`. Embedders must **not** set `wantsLayer = true` on the terminal `NSView` beforehand.
3. **Nullability & module-name drift:**
   Between `v1.4.0` (`include/ghostty.h`) and `Lakr233/libghostty-spm`'s `e92100b9874c`, the header added `#pragma clang assume_nonnull begin`, `GHOSTTY_NULLABLE`, and `GHOSTTY_NULL_UNSPECIFIED`, changing Swift-imported types of `info.version`, `mimes`, `state`, `content`, and `entry.data` from optional to non-optional. ReGroup's Swift bridge must pin one exact Ghostty commit.

---

## 5. Internal-API Risks (`ghostty.h`) & Required `SurfaceView_AppKit.swift` Glue

### 5.1 Header Contract Risk

`include/ghostty.h:1-11` explicitly states:
> Ghostty's internal embedder API, a.k.a. "libghostty-internal". ... tailored to the needs of the macOS app and not designed for external use, hence why most functions are undocumented and some are macOS-specific ... External embedders should instead use `libghostty-vt`...

Even between Ghostty `v1.4.0` (Oct 2026) and commit `e92100b98` (Dec 2026), we observed:
- Header nullability contract changes breaking Swift call sites
- `ghostty_surface_smooth_scroll*` and `ghostty_surface_selection_viewport` added by a third-party SPM fork
- Unchecked `ghostty_surface_t` / `ghostty_app_t` raw `void*` handles with manual lifetime rules (`nonisolated(unsafe)` + `Task.detached { @MainActor in ghostty_surface_free(surface) }` in `Ghostty.Surface.swift:12-43`)

### 5.2 AppKit Glue Inventory (Ghostty `v1.4.0`)

Our minimal spike handles only basic windowing, mouse down/up, scroll, keyDown/keyUp, focus, resize, and plain-text clipboard. For daily-driver quality matching Rex, Ghostty `v1.4.0` carries **9,455 lines** in `macos/Sources/Ghostty/`:

| File | Lines | Role |
| --- | ---: | --- |
| `Surface View/SurfaceView_AppKit.swift` | 2,539 | `NSView` subclass, responder/focus, `keyDown`/`performKeyEquivalent`, `NSTextInputClient` IME, drag/drop, services, accessibility |
| `Ghostty.App.swift` | 2,516 | `ghostty_runtime_config_s`, `action_cb` dispatch (60+ action tags), async clipboard confirmation, notifications |
| `Ghostty.Input.swift` | 1,392 | `NSEvent` -> `ghostty_input_key_s` / mouse / scroll translation |
| `Surface View/SurfaceView.swift` | 1,185 | Observable model, search, progress bar, title/pwd, readonly |
| `Surface View/SurfaceScrollView.swift` | 395 | Scrollbar synchronization |
| `Ghostty.Surface.swift` | 208 | Swift 6 `Sendable` wrapper around `ghostty_surface_t` |
| Other `Surface View/*.swift` | 1,220 | Inspector, drag source, grab handle, exit bar, progress bar, transferables |

Key behavior traps inside `SurfaceView_AppKit.swift` that ReGroup **must** replicate (or carefully port under MIT license with attribution):

| Area | Non-Obvious Glue Required |
| --- | --- |
| **Focus** | `becomeFirstResponder` / `resignFirstResponder` call `ghostty_surface_set_focus`; local `.leftMouseDown` monitor handles focus-only click without forwarding the click to the PTY (`suppressNextLeftMouseUp`, issue #2595). |
| **Keyboard** | Must call `ghostty_surface_key_translation_mods` (`option-as-alt`); must **reuse the original `NSEvent` object** when mods are unchanged (required for Korean IME); local `.keyUp` monitor because Command+key never delivers normal `keyUp`; `lastPerformKeyEvent` timestamp workaround so `Command+Period` / unbound shortcuts round-trip through `doCommand(by:)` back to `keyDown`. |
| **IME** | Full `NSTextInputClient` (`setMarkedText`, `unmarkText`, `insertText`, `firstRect`, `attributedSubstring`, `selectedRange`); `keyTextAccumulator` during `interpretKeyEvents`; `shouldSuppressComposingControlInput` (drop bare C0 control chars like `Ctrl+H` while composing); `LeadSurrogate`/`TrailSurrogate` UTF-16 pairing; keyboard-layout-change guard; QuickLook `CTFont` manual `font.release()`. |
| **Clipboard** | Async `read_clipboard_cb` / `confirm_read_clipboard_cb` / `write_clipboard_cb` with multi-MIME support and OSC 52 confirmation UI; `ghostty_surface_paste_text` (with paste protection) vs `ghostty_surface_text`; drag-and-drop uses `pasteText`. |
| **Resize & HiDPI** | `viewDidChangeBackingProperties` must wrap `layer?.contentsScale` in `CATransaction.setDisableActions(true)`; convert bounds via `convertToBacking` for both `ghostty_surface_set_content_scale` and `ghostty_surface_set_size`; call `ghostty_surface_set_display_id` on window/screen changes. |
| **Close Confirmation** | `ghostty_surface_needs_confirm_quit` / `ghostty_app_needs_confirm_quit` check whether a running process needs confirmation; handle `GHOSTTY_ACTION_SHOW_CHILD_EXITED` and `close_surface_cb(userdata, processAlive)`. **Note:** for remote persistent sessions, closing a *pane* must distinguish **detach** from **terminate** in ReGroup's own logic — Ghostty only sees the local attach helper process! |

---

## 6. Custom I/O vs. PTY Attach Helper Command

### 6.1 Does `GhosttyKit` Support Custom I/O Streams?

**No.** Verified directly in Ghostty `v1.4.0`:
- `include/ghostty.h` exposes **no** custom fd, pipe, read/write stream callback, or PTY-injection API in `ghostty_surface_config_s` or anywhere else.
- `src/termio/backend.zig:14-25`:
  ```zig
  pub const Kind = enum { exec };
  pub const Config = union(Kind) { exec: termio.Exec.Config };
  pub const Backend = union(Kind) { exec: termio.Exec };
  ```
  `exec` (POSIX fork/exec with a local PTY) is literally the **only** backend in `libghostty-internal`.

### 6.2 Gotcha When Launching a PTY Attach Helper via `opts.command`

In `src/apprt/embedded.zig:568-573` and `610-613`:

```zig
if (opts.command) |c_command| {
    const cmd = std.mem.sliceTo(c_command, 0);
    if (cmd.len > 0) {
        config.command = .{ .shell = cmd };
        config.@"wait-after-command" = true;
    }
}
...
if (opts.wait_after_command) {
    config.@"wait-after-command" = true;
}
```

Two important consequences for ReGroup:
1. `opts.command` is **always** wrapped in `/bin/sh -c` (`config.command = .{ .shell = cmd }`), not direct `execve`. Avoid shell-escaping bugs by passing either an explicit absolute path to a tiny attach wrapper script/binary or using Ghostty config's `direct:` syntax.
2. Setting `opts.command` **unconditionally forces `wait-after-command = true`**, even when `opts.wait_after_command = false` is passed! ReGroup must handle `GHOSTTY_ACTION_SHOW_CHILD_EXITED` explicitly (either auto-tearing down the surface on clean detach, showing an inline reconnect bar on unexpected disconnect, or overriding via per-surface config file).

### 6.3 Cross-Finding: `libghostty-vt` Already Ships `GHOSTSNP`

While inspecting Ghostty `v1.4.0`, we found `include/ghostty/vt/snapshot.h` (referenced in `include/ghostty/vt.h:33`): `libghostty-vt` includes a documented encoder/decoder for the exact `"GHOSTSNP"` binary snapshot format (10-byte magic+version header, CRC32C records, `TERMINAL`, `SCREEN`, `PAGE`, `CONTINUATION`, `READY`, `HISTORY`, `FINISH`). Note that `libghostty-vt` is separate from `libghostty-internal` (`GhosttyKit`), and `GhosttyKit`'s `ghostty.h` does **not** expose snapshot restoration onto a live Metal surface. (Shared with `@rex-snapshot` for Experiment C.)

### 6.4 Practical Recommendation

Use **PTY attach helper command per surface** for MVP:
- Zero Ghostty fork to maintain.
- Decouples session lifecycle / control / activity state from terminal presentation.
- Pairs cleanly with `GHOSTTY_ACTION_SHOW_CHILD_EXITED` for reconnect UX.

---

## 7. Final Verdict: **Conditional Go**

Go forward with native macOS Swift/AppKit + `GhosttyKit` (`libghostty-internal`) **under these conditions**:

1. **Pin an exact Ghostty release commit** (e.g., `v1.4.0` / `83fb95624`) and matching Zig version (`0.17.x`) in the repo build docs/CI — never float on `main` or rely silently on third-party patched SPM forks.
2. **Require Xcode's `MetalToolchain` component** in developer setup / CI so ReGroup can build `GhosttyKit.xcframework` directly from upstream source (reproducible, auditable, no third-party patches).
3. **Plan to adapt/port the core AppKit glue** from Ghostty's MIT-licensed `SurfaceView_AppKit.swift` / `Ghostty.Input.swift` / `Ghostty.App.swift` (with license notice) rather than re-inventing IME, `performKeyEquivalent`, and clipboard confirmation from scratch.
4. **Enforce strict Swift 6 C-callback boundaries:** keep all `ghostty_runtime_config_s` callbacks as top-level `nonisolated` free functions.
5. **Treat `exec` as the sole I/O boundary:** launch a thin attach command (and handle `wait-after-command = true`, `TERM`/terminfo bundling, and detach-vs-terminate close semantics explicitly in ReGroup).
