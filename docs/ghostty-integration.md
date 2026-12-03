# Ghostty Integration

Toastty embeds Ghostty through a locally provided `GhosttyKit.xcframework`.

For the broader build, launch, and automation flag reference, see [Environment and Launch Flags](environment-and-build-flags.md).

The repository intentionally does not commit Ghostty binaries. Contributors can:

- build their own Ghostty xcframework from Toastty's maintained Ghostty branch, or
- build Toastty in fallback mode without Ghostty by setting `TUIST_DISABLE_GHOSTTY=1`

Toastty's full Ghostty integration currently uses the internal
`ghostty_surface_is_at_prompt` embedder API. That API is not part of upstream
Ghostty, so the canonical source for Toastty builds is the
[`toastty-downstream`](https://github.com/figelwump/ghostty/tree/toastty-downstream)
branch of the Toastty maintainer's Ghostty fork. The branch contains upstream
Ghostty plus these downstream changes:

- the `ghostty_surface_is_at_prompt` embedder API used for prompt state.
  It answers from the shell's OSC 133 state at the cursor (prompt or input),
  not from Ghostty's per-row prompt mark. A program that erases rows with
  `CSI 2 K` keeps that mark on them: Claude Code redraws over the shell's
  prompt and Toastty's launch line after a resize, and with the row mark the
  running agent read as a shell prompt, so Toastty stopped its session as
  `idle_at_prompt`. The fork has Zig tests for this, and Toastty's
  `GhosttyPromptStateRedrawTests` checks it against the installed artifact.
- an opt-in OSC 7501 bridge. Toastty enables `supports_program_status`;
  Ghostty validates reports, replies to support queries, and passes owned
  report data and ordered lifecycle events to the host. Other embedders
  remain opted out by default.
- link hover detection stays active while Command is held even when the
  running program has enabled mouse reporting (for example Claude Code in
  fullscreen mode). A mouse report can encode Shift, Alt, and Ctrl but not
  Command, so the program cannot distinguish a Command-click from a plain
  click. Without this change Ghostty reports no hovered link, Toastty's
  Command-click routing finds nothing to open, and the program receives a
  plain click and opens the link in the system browser itself. With it,
  Toastty reclaims the Command-click before Ghostty sees the press; a
  standalone Ghostty built from the fork opens the link itself and does not
  report that click to the program. The gate lives in `src/surface_mouse.zig`
  (`linkHoverEnabled`) with a Zig unit test of the same name, and Toastty's
  `GhosttyLinkHoverMouseReportingTests` checks it against the installed
  artifact.
- five routine terminal startup messages log at debug level instead of info:
  the resources directory, shell integration injection, the started
  subcommand, display link creation, and the display link display ID. Toastty
  starts many terminals when it restores a session, and at info level these
  messages repeated for each terminal. Warnings and errors, such as a failed
  shell integration or display bind, still print.

The branch advances when Toastty intentionally updates its Ghostty dependency;
it does not continuously follow upstream `main`. Updates merge upstream into the
branch so existing commit history remains available. Builds and releases still
record the exact Ghostty commit because the branch name is not a stable pin.

## Recommended Ghostty build

This checkout requires the OSC 7501 bridge, the clipboard API, and the
at-prompt answer from the shell's OSC 133 state, from Ghostty fork commit
[`32b6fc87ea8e598dcf2c46f2816ea8625edc1651`](https://github.com/figelwump/ghostty/commit/32b6fc87ea8e598dcf2c46f2816ea8625edc1651),
which is based on upstream `cf3a8a6594eec899fe6335465668c60f2281ce9c` and
preserves the downstream changes above. It has the same C header and embedder
API as the previous pin, `13dc86d4c663`. In the embedded runtime, it changes
only the level of the routine startup log messages; the other changes since
that pin are to the fork's CI workflows. Use Zig **0.17.0** for this revision.

Rebuild and reinstall older local artifacts before compiling this checkout.
The C header now declares pointer nullability, and Toastty's Swift bridge uses
that contract. Keep each artifact's header and static library from the same
commit: upstream also added an action tag before Toastty's program-status
actions, so mixing a new header with an old library can dispatch the wrong
action payload. The clipboard API still uses MIME requests and explicit byte
lengths.

The required `ghostty_surface_is_at_prompt` implementation answers from the
shell's OSC 133 state rather than the row prompt mark. Without it, a terminal
resize can make Toastty read a running Claude Code session as idle at a shell
prompt and stop it as `idle_at_prompt`. `GhosttyPromptStateRedrawTests` checks
this behavior against the installed artifact.

This revision also contains upstream fix `ffaaf5d7a9951886d72f2c0dd8ba7380c1aea92c`
(ghostty-org/ghostty#14691). Artifacts built from older fork revisions,
such as `e696c5ba9`, can hang. The render thread starts and stops its
CVDisplayLink while CoreVideo does the same on the main thread after a display
change. The render thread can then wait forever in `CVDisplayLinkStop`. That
terminal stops drawing, and closing it hangs the app in `ghostty_surface_free`.
The fix changes the display link only on the main thread. A downstream
commit on top of it queues that main-thread change whenever the renderer's
request changes. Without it, a stop that is already in progress can win over a
newer start request, and an idle terminal keeps showing a stale frame.

Clone the maintained branch as a sibling of the Toastty checkout:

```bash
git clone --branch toastty-downstream \
  https://github.com/figelwump/ghostty.git \
  ../ghostty
git -C ../ghostty checkout 32b6fc87ea8e598dcf2c46f2816ea8625edc1651
```

Then, from that Ghostty checkout:

```bash
zig build \
  -Demit-macos-app=false \
  -Demit-xcframework=true \
  -Dxcframework-target=universal \
  -Dsentry=false
```

For local Toastty development, `-Dxcframework-target=native` builds the current
Mac architecture. `universal` builds both macOS arm64 and x86_64. This Ghostty
revision does not include iOS slices in `GhosttyKit`; Toastty's native iOS client
does not embed this framework.

Why `-Dsentry=false`:

- it prevents the embedded runtime from initializing Ghostty crash reporting inside Toastty
- it keeps Toastty releases local-only by default
- it avoids creating Ghostty Sentry cache data for end users

If you distribute signed Toastty binaries, publish the Ghostty commit and build flags you used for the embedded artifact in your release notes.

Resize safety: use a Ghostty checkout that contains upstream commits
`7fa6fffbc` and `7837563ed`, or a later equivalent fix. Older artifacts can hit
Debug overflow assertions when a display move simultaneously shrinks terminal
columns and rows with the cursor past the new active bottom.

The local xcframeworks under `Dependencies/` are intentionally ignored by Git, so the checked-out repo may contain older or differently built local artifacts until they are rebuilt and reinstalled.

The generated artifact is typically:

```text
macos/GhosttyKit.xcframework
```

## Installing a local Ghostty artifact

Install a built artifact into Toastty's local `Dependencies/` directory:

```bash
GHOSTTY_BUILD_FLAGS="-Demit-macos-app=false -Demit-xcframework=true -Dxcframework-target=universal -Dsentry=false" \
GHOSTTY_XCFRAMEWORK_SOURCE=/path/to/GhosttyKit.xcframework \
  ./scripts/ghostty/install-local-xcframework.sh
```

Variant options:

- `GHOSTTY_XCFRAMEWORK_VARIANT=debug`
- `GHOSTTY_XCFRAMEWORK_VARIANT=release`

The installer also auto-detects a sibling checkout at `../ghostty/macos/GhosttyKit.xcframework` when present. If your Ghostty checkout lives elsewhere, set `GHOSTTY_XCFRAMEWORK_SOURCE` explicitly.

When the source path lives inside a Ghostty git checkout, the installer records:

- `GHOSTTY_COMMIT`
- `GHOSTTY_COMMIT_SHORT`
- `GHOSTTY_SOURCE_DIRTY`
- `GHOSTTY_BUILD_FLAGS`

in an ignored sidecar metadata file next to the installed xcframework:

- `Dependencies/GhosttyKit.Debug.metadata.env`
- `Dependencies/GhosttyKit.Release.metadata.env`

Release DMG builds require a complete release sidecar with a clean Ghostty source snapshot (`GHOSTTY_SOURCE_DIRTY=0`) plus non-empty commit and build-flags metadata.

After installing an artifact, regenerate the workspace:

```bash
./scripts/dev/bootstrap-worktree.sh
```

Keeping `Dependencies/` gitignored is intentional. The source repository documents how to build Ghostty, but does not vendor the built binaries.

For a fresh linked Toastty worktree that should reuse an already-installed Ghostty artifact from another Toastty checkout, run:

```bash
./scripts/dev/bootstrap-worktree.sh
```

The helper links ignored `Dependencies/GhosttyKit*` entries into the current worktree when needed, then runs `tuist install` and `tuist generate --no-open`.
Those links are symlinks back to the source Toastty worktree, not copied xcframeworks.

## Toastty build behavior

Ghostty integration in `Project.swift` is default-on when at least one local artifact exists:

- `Dependencies/GhosttyKit.Debug.xcframework`
- `Dependencies/GhosttyKit.Release.xcframework`

Disable it explicitly with:

```bash
TUIST_DISABLE_GHOSTTY=1 tuist generate
```

`TOASTTY_DISABLE_GHOSTTY=1` is a compatibility alias used by `Project.swift`
and automation scripts. Prefer `TUIST_DISABLE_GHOSTTY=1` for new commands.
When fallback is explicitly requested, the generated app test target also defines
`TOASTTY_EXPLICIT_GHOSTTY_TEST_FALLBACK`, allowing its coverage canary to distinguish
an intentional fallback run from missing Ghostty artifacts.

Current selection behavior:

- `Debug` prefers `GhosttyKit.Debug`, then `GhosttyKit.Release`
- `Release` prefers `GhosttyKit.Release`, then `GhosttyKit.Debug`
- Toastty resolves the first matching macOS slice from:
  - `macos-arm64_x86_64`
  - `macos-arm64`
  - `macos-x86_64`
- Within the selected slice, Toastty resolves the first matching static library
  from `libghostty-internal.a`, `libghostty.a`, `libghostty-fat.a`, or
  `ghostty-internal.a`

When Ghostty is enabled, Toastty adds:

- `TOASTTY_HAS_GHOSTTY_KIT`
- `-lc++`
- `-framework Carbon`

## Runtime config loading

Toastty resolves Ghostty config in this order:

1. `TOASTTY_GHOSTTY_CONFIG_PATH`
2. `$XDG_CONFIG_HOME/ghostty/config`
3. `~/.config/ghostty/config`
4. Ghostty default search paths

Recursive includes are loaded through Ghostty's normal recursive config loading.

If Ghostty surface creation fails because CoreVideo cannot create an active
display link, Toastty retries once with an effective config overlay that disables
Ghostty `window-vsync`. This recovery path does not rewrite the user's Ghostty
config; it is logged under Toastty's Ghostty log category with display-link
diagnostics.

On macOS, when Ghostty's `copy-on-select` behavior is enabled by its config or
platform defaults, Toastty routes the Ghostty selection clipboard through a
Toastty-private pasteboard instead of the shared system clipboard. That preserves
Ghostty's selection-paste behavior without overwriting the normal macOS clipboard;
explicit copy actions still target the system clipboard.

Toastty preserves its existing text paste and OSC 52 confirmation behavior.
It does not have clipboard permission UI. With `clipboard-read=ask` or
`clipboard-write=ask`, new Kitty clipboard requests that need approval are
denied instead of being approved automatically. Ghostty still honors `allow`
and `deny` settings; metadata-only type listings follow its normal policy.

With a terminal focused, `Cmd+C` goes through Ghostty's configured key binding.
The default binding copies a terminal selection; without one, Ghostty forwards
the key using the running program's keyboard protocol. This lets fullscreen
programs such as Codex handle their own selections. Managed Codex launches must
also allow enhanced keyboard reporting; Toastty sets
`CODEX_TUI_DISABLE_KEYBOARD_ENHANCEMENT=0` for new launches. Restart existing
Codex sessions after updating Toastty to pick up this environment change.
With the default mouse settings, Shift-drag selects terminal text even while
the program captures the mouse. The native Edit > Copy action still copies only terminal selections;
Toastty cannot read a program's internal selection through that menu action.

By default Toastty does not ask Ghostty to parse Toastty's own CLI args. To re-enable that behavior:

```bash
TOASTTY_GHOSTTY_PARSE_CLI_ARGS=1
```

## Host-side config keys

Toastty reads these additional keys from Ghostty config:

- `unfocused-split-opacity`
  - applied as overlay alpha on unfocused terminal panes
- `unfocused-split-fill`
  - overlay color for unfocused terminal panes
  - falls back to Ghostty `background` when unset
- `font-size`
  - baseline terminal font size when no Toastty override is present

## Toastty-owned config and settings

- Ghostty `font-size` is the fallback baseline when `~/.toastty/config` does not set `terminal-font-size`
- `~/.toastty/config` is user-authored and can set:
  - `terminal-font-size` as Toastty's preferred baseline
  - `default-terminal-profile` for newly created terminals and ordinary splits only
- `terminal-profiles.toml` defines named launch profiles, optional profile-specific split shortcuts, and startup commands; see [Terminal Profiles](terminal-profiles.md) for the schema and examples
- When a terminal is focused, `View > Increase Text Size`, `Decrease Text Size`, and `Reset Text Size` adjust the window-local terminal font override without rewriting `~/.toastty/config`
- When runtime isolation is enabled for an isolated dev/test run, Toastty uses the active runtime home's `config`, `terminal-profiles.toml`, and isolated defaults suite instead of the shared user locations
- New windows inherit the source window's current effective terminal font size
- `Reset Text Size` on a focused terminal clears that window's terminal font override and returns it to the configured baseline
- Focused local-document panels use the same shortcut family but keep a separate window-local local-document text-size override across supported local-document code views
- Focused browser panels use the same shortcut family for per-panel page zoom, and those browser zoom changes do not affect terminal sizing

## Action parity

Ghostty actions currently routed into Toastty app state:

- `new_split:{right,down,left,up}`
- `goto_split:{previous,next,left,right,up,down}`
- `resize_split:{up,down,left,right}`
- `equalize_splits`
- `toggle_split_zoom`
- `start_search`
- `end_search`
- `search_total`
- `search_selected`

Still outside Toastty's current Ghostty action bridge:

- Ghostty font action bindings
- broader tabs, windows, and clipboard parity beyond existing Toastty primitives

## Validation

Recommended validation commands:

```bash
./scripts/automation/check.sh
TUIST_DISABLE_GHOSTTY=1 ./scripts/automation/smoke-ui.sh
./scripts/automation/smoke-ui.sh
./scripts/automation/shortcut-hints-smoke.sh
```
