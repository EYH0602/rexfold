# ReGroup Dependency & Licensing Inventory

**Status:** Gate 1 Audit (2026-12-20)  
**Purpose:** Track provenance, license obligations, and redistribution restrictions before writing production ReGroup code or shipping binaries.  
**Related:** [plans/motivation-plan.md](../plans/motivation-plan.md) · [archive/rexfold/PROVENANCE.md](../archive/rexfold/PROVENANCE.md) · [archive/rexfold/THIRD_PARTY_NOTICES.txt](../archive/rexfold/THIRD_PARTY_NOTICES.txt)

---

## 1. Summary Matrix

| Component | Source / Owner | Verified License | Planned Posture in ReGroup | Redistribution / Action Required |
| --- | --- | --- | --- | --- |
| **Archived `archive/rexfold/`** | Original ReGroup / RexFold Go files, docs, scripts, tests | **No outbound license selected** (per `PROVENANCE.md`) | Historical reference only (do not ship Go relay). | Decide before reuse or public release (see §2). |
| **`coder/websocket` v1.8.14** | Go module in `archive/rexfold/go.mod` | **ISC** (`archive/rexfold/THIRD_PARTY_NOTICES.txt`) | Archive-only; not used by native Swift app unless Go code is built. | Retain notice if shipping any RexFold build. |
| **`golang.org/x/sys` v0.33.0** | Go module in `archive/rexfold/go.mod` | **BSD-3-Clause** (+ Go `PATENTS` file) | Archive-only. | Retain `LICENSE` & `PATENTS` if shipping any RexFold build. |
| **Ghostty / `libghostty` / `GhosttyKit`** | `ghostty-org/ghostty` | **MIT** | Embedded core terminal rendering engine (pinned commit/release). | Include MIT copyright & license notice. **Audit shell-integration assets separately** (see §3). |
| **Herdr (`herdr` 0.9.5)** | `herdrdev/herdr` (`https://herdr.dev`) | **Apache-2.0** (verified; previously AGPL-3.0, relicensed to Apache-2.0) | Preferred MVP backend, invoked as an **external user-installed binary** (not bundled in MVP). | Confirm pinned tag/commit is post-relicense. If ever bundled, ship `LICENSE`, `NOTICE`, and modification notes. |
| **Rex (`Rex.app` / `rex` / Rex Server)** | Superlogical | **Proprietary / closed-source** (no published redistribution grant) | Optional external interoperability target only. | **Do NOT bundle, patch, or redistribute Rex binaries or source.** Users install directly from Superlogical. |
| **macOS SDK frameworks** (`AppKit`, `SwiftUI`, `CoreText`, `Metal`, `Network`) | Apple Inc. | Proprietary OS SDK (dynamically linked) | System frameworks. | No redistribution of Apple framework binaries; follow Apple Developer Agreement. |
| **Protocol refs cited by RexFold** | `Transfactor/rex-mcp-public`, `shuv1337/rex-rune` | `rex-mcp-public`: **MIT**; `rex-rune`: **MIT / Apache-2.0** (control), **MIT** (terminal) | Protocol facts only (no copied code). | If any code is ever adapted, include upstream copyright & license notice. |
| **`elonnzhang/Herdrex`** (referenced in `plans/rexfold.md`) | `elonnzhang/Herdrex` | **Unverified / conflicting** (see §4) | Do **not** copy or ship any code. | Verify repository `LICENSE` directly before any future reference/reuse. |

---

## 2. Archived Code (`archive/rexfold/`) — Unlicensed Status

Per [archive/rexfold/PROVENANCE.md](../archive/rexfold/PROVENANCE.md), **no outbound license has been selected** for:
- `README.md`, `plans/rexfold.md`, `PROVENANCE.md`, `RETROSPECTIVE.md`
- `go.mod`, `go.sum`
- `internal/rex/*.go` (control & terminal WebSocket implementation and tests)
- `cmd/rexfold/*.go`, `internal/{admission,config,launchagent,relay}/*.go`
- `scripts/*.sh`, `.github/workflows/macos.yml`
- Section labels added inside `THIRD_PARTY_NOTICES.txt`

**Implication:** Under default copyright law, unlicensed code grants no explicit reuse/redistribution rights to third parties — even inside a public repository.

**Required action before Gate 2 / public release:**
1. Confirm authorship of all commits in `archive/rexfold/` via `git log`.
2. Either:
   - **(Preferred for new Swift app)** Write all new Swift/AppKit/SwiftUI code cleanly from scratch under the chosen ReGroup outbound license (treating `archive/rexfold/` purely as documented protocol lessons), **and** retroactively apply an explicit license (or clear "All rights reserved — archived reference" notice) to `archive/rexfold/` once all authors agree; or
   - Apply the chosen outbound license across both `archive/rexfold/` and new code (only if all contributors consent).

---

## 3. Ghostty / `GhosttyKit` Caveats

- **Core license:** **MIT License** (`Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors`).
- **Community Swift wrappers / references mentioned in plan:**
  - `lmux` (`sooftware/lmux`): MIT
  - `Calyx` (`yuuichieguchi/Calyx`): MIT
  - `Sidegeist` (`tomreinert/ghostty-sidegeist`): experimental Ghostty fork preserving Ghostty's license structure
  - `libghostty-spm` (`Lakr233/libghostty-spm`): MIT (re-exports `libghostty` / `GhosttyKit` C API)
- **Bundled asset audit (important):** While `libghostty` and Ghostty's Swift layers are MIT, certain auxiliary upstream shell-integration scripts (e.g., bash/zsh integration derived from other projects) can carry **GPL-3.0-or-later** terms. When embedding `GhosttyKit` in ReGroup:
  1. Pin an exact Ghostty commit/tag.
  2. Check every non-Swift/non-Zig asset copied into the `.app` bundle (`Resources/`).
  3. Either exclude copyleft shell-integration scripts (like minimal `libghostty-spm` builds do) or comply with their source/license disclosure requirements explicitly.
- **API stability note:** As documented in `ghostty-org/ghostty`'s `include/ghostty.h`, the full `libghostty` / `GhosttyKit` C API is internal (`libghostty-internal`) and tailored to Ghostty's macOS app — plan for pinned upgrades and license re-checks on every bump.

---

## 4. Herdr & Closed-Source Rex Details

### Herdr (`herdrdev/herdr`, local `0.9.5`)
- **Verified metadata:** Local `/Users/yfhe/.local/bin/herdr --version` reports `herdr 0.9.5` (`https://herdr.dev`). Public repository `herdrdev/herdr` is licensed under **Apache License 2.0**.
- **Relicensing history:** `herdrdev/herdr` was previously licensed under AGPL-3.0 and later relicensed to **Apache-2.0**. Never assume older forks or pre-relicense tags are Apache-2.0; record the exact upstream version/tag checked.
- **MVP integration:** Invoke the user's installed `herdr` executable over CLI/socket/SSH (no static linking, no bundling). If a future release bundles `herdr`, include its verbatim `LICENSE`, `NOTICE` (if present), and disclose any modifications per Apache-2.0 §4.
- **Runtime note:** The local `herdr` binary references third-party Windows ConPTY notices (`Microsoft.Windows.Console.ConPTY-LICENSE.txt`) and downloads agent-detection manifests at runtime from `herdr.dev`. Those are Herdr's own responsibilities when externally installed; ReGroup should not silently redistribute downloaded manifests.

### Superlogical Rex (`Rex.app` / `rex` CLI / Rex Server)
- **License status:** Proprietary, closed-source, free to download from Superlogical. No open-source license or general redistribution/bundling permission has been published.
- **Strict rules for ReGroup:**
  - Never commit, mirror, vendor, or bundle `Rex.app`, `rex`, or Rex Server binaries inside the repository, DMG, Homebrew cask, or GitHub Releases.
  - Interoperate solely via documented wire protocols or user-installed binaries (never patch or extract private assets from `Rex.app`).
  - Testing against a local `rex` binary (as in `archive/rexfold/internal/rex/integration_test.go`) does **not** grant redistribution rights.

### `elonnzhang/Herdrex` Discrepancy
- [archive/rexfold/plans/rexfold.md](../archive/rexfold/plans/rexfold.md) (dated 2026-11-30) warned that `elonnzhang/Herdrex` lacked a license in GitHub API metadata.
- A third-party directory listing (`rexpluginmarketplace.com`) later showed `MIT`.
- Because third-party marketplace badges are **not** authoritative legal grants, ReGroup treats `Herdrex` as **unverified — do not copy**. [archive/rexfold/PROVENANCE.md](../archive/rexfold/PROVENANCE.md) confirms RexFold copied no prototype implementation.

---

## 5. Recommended Outbound License for New ReGroup Code

| Option | Pros | Cons | Verdict |
| --- | --- | --- | --- |
| **Apache-2.0** | Explicit patent grant & contributor clarity; matches `herdrdev/herdr`; cleanly compatible with MIT (`GhosttyKit`, `lmux`, `Calyx`) and ISC/BSD-3-Clause; commercial- & enterprise-friendly. | Slightly heavier boilerplate (`NOTICE`, stating changes) than MIT. | **Recommended** |
| **MIT** | Minimal, universally understood, matches `GhosttyKit` ecosystem. | No explicit patent grant clause. | Good lightweight fallback if patent grant is not a concern |
| **Proprietary / Private** | Full control if productizing later. | Blocks open-source contributions; still must ship third-party notices for MIT/Apache-2.0 deps. | Only if ReGroup will stay closed-source |
| **AGPL-3.0 / GPL-3.0** | Strong copyleft. | Unnecessarily restrictive for a macOS client built on permissive `GhosttyKit` (MIT) and `herdr` (Apache-2.0); complicates App Store / distribution. | Not recommended |

### Recommendation
1. Adopt **Apache-2.0** as the outbound license for all new ReGroup Swift/AppKit/SwiftUI code (adding root `LICENSE` and `NOTICE` files upon owner sign-off — not added yet during Gate 1).
2. Explicitly resolve `archive/rexfold/`'s status before any public launch (either keep clearly labeled as unlicensed historical reference with zero code copied into the new app, or apply Apache-2.0 retroactively after verifying all commit authorship).
3. Before Gate 2 binary distribution (Developer ID signed & notarized DMG), ship:
   - Root `LICENSE` (ReGroup)
   - `THIRD_PARTY_NOTICES.md` (verbatim MIT text for `GhosttyKit`, plus every SPM dependency license)
   - An in-app **Settings -> About -> Open Source Licenses** view
   - An automated dependency/SPDX audit step in CI (flagging any copyleft assets, including shell-integration scripts).
