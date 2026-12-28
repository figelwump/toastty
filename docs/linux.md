# Toastty on Linux

Working notes for the Ubuntu port: how to build and test, and which shared
files carry Linux-specific code.

## Toolchain

No root is required. `source linux/env.sh` puts Swift 6.4.1
(`~/.local/toolchains/swift-6.4.1-RELEASE-ubuntu26.04`) on `PATH` and points
`PKG_CONFIG_PATH` at `linux/.sysroot`. The scripts below source it themselves.

GitHub CI runs no Linux job on its own. A manual dispatch of Toastty CI
(`gh workflow run mobile-ios.yml --ref <branch>`) runs the full Linux check,
including Release and package checks, on stock x64 Ubuntu 24.04 and 26.04. The
CI gate does not wait for these jobs, and TestFlight does not require them. Each job uses Swift 6.4.1 and the distribution's native GTK,
libadwaita, and WebKitGTK packages. Ubuntu 24.04 uses compatibility widgets
and CSS for its GTK 4.14/libadwaita 1.5 stack.

## Build

```bash
scripts/linux/build.sh                      # sync mirrors + debug build of everything
scripts/linux/build.sh --release            # release build
scripts/linux/build.sh --product toastty --product toastty-agent-shim
scripts/linux/build.sh --target CoreState   # one module
scripts/linux/build.sh --shared-only        # only the shared-core subset (see below)
```

Every invocation first runs `scripts/linux/sync-shared-sources.py`, which
mirrors the shared files listed in `linux/shared-sources.json` into
`linux/.generated/<Target>/` (see the script's docstring for the manifest
format). Edit the originals under `Sources/` and `Tests/`, never the mirrors.

Products land in `linux/.build/debug/` (or `release/`).

## Test

```bash
scripts/automation/check.sh                  # full local gate (runs scripts/linux/check.sh)
scripts/automation/smoke-ui.sh               # shared smoke scripts, on a private Broadway display
scripts/linux/test.sh                        # all test targets, several runs at a time
scripts/linux/test.sh CoreStateTests         # swift test --filter
scripts/linux/test.sh --shared-only          # shared-core tests only
```

The Linux-only `WorkspaceMergeLiveCommandRunnerPipeTests` suite checks
`/proc/self/fd` for pipe descriptors left open by real subprocesses after
exit, failed launch, and timeout.

`test.sh` builds with your normal environment, then runs `swift test
--skip-build` with an isolated environment under a fresh
`$XDG_RUNTIME_DIR/toastty-tests.XXXXXX` (falling back to `~/.cache`):
`HOME`, `CFFIXED_USER_HOME` (Linux Foundation's `NSHomeDirectory()` ignores
`$HOME`), `TMPDIR`, and all `XDG_*` directories point inside it, and
inherited `TOASTTY_*`, `CODEX_*`, and `CLAUDE*` variables are removed. The
temp directory deliberately avoids `/tmp` (a stray `/tmp/.git` breaks the
repository-root tests) and any git checkout, and is short enough for 108-byte
`AF_UNIX` socket paths. `TOASTTY_LINUX_TEST_KEEP=1` keeps it for inspection.
Without a FILTER `scripts/linux/test-units.py` splits the suites into runs of
their own, and `test.sh` starts as many at a time as the processors and the
free memory allow (`TOASTTY_LINUX_TEST_JOBS` sets a number). Each run has a
fresh isolation directory, so suites that run at the same time share neither
a home nor sockets. A run that passes prints one line and the tests it
skipped, a run that fails its whole output, and the script fails unless every
listed test ran.

The test processes' `PATH` drops `~/.local/bin` and `~/bin`, so installed agent CLIs (`codex`, `claude`) do not change what launch tests plan;
tests that need a real agent CLI skip. Within a run Swift Testing is serial
(`--no-parallel`; `TOASTTY_LINUX_TEST_PARALLEL=1` restores the default): the
App-layer suites share process-wide state (UserDefaults, environment,
`NotificationCenter`, platform services) and race in parallel.

GUI tests and smoke scripts start their display with
`scripts/automation/broadway-display.py`, which runs `gtk4-broadwayd` with a
viewer attached. GTK limits a display without a viewer to one frame a second,
and GTK draws only when something asks for a frame. A script that waits for
frames must therefore request each one, as `AutomationScript.settle` does.
`expect` steps wait up to 3 seconds for their values.

`scripts/linux/check.sh` runs its independent parts at the same time: the
self-tests, the smoke scripts, the Tasks check, the test suites, and the
release build with the install and package tests. The release build has a build
directory of its own, `linux/.build/check-release`.

`scripts/linux/check.sh --quick --swift-tests` leaves out the release build and
the packages, which a release covers. It also runs in an Ubuntu container
(rootless podman or docker, with `scripts/ci/setup-linux.sh` for the packages).
A test that needs what a container does not have, such as AppArmor or WebKit's
own sandbox, skips itself when `/run/.containerenv` or `/.dockerenv` exists and
gives the reason. Run those in a VM or on a PC before a release.

`--shared-only` (both scripts) uses `linux/.shared-only/`, a generated package
holding only the block between `// MARK: shared-core` and
`// MARK: end shared-core` in `linux/Package.swift` (written by
`scripts/linux/shared-only-package.py`). Use it when frontend targets in the
full package do not compile yet.

`--app-logic` (both scripts) builds `linux/.app-logic-only/`: the
shared-core and app-logic blocks without the GTK targets, so
`scripts/linux/test.sh --app-logic ToasttyAppLogicTests` works while a
frontend is mid-change. Tests run with `umask 022` (macOS default):
Toastty's ownership checks reject group-writable directories, which Ubuntu's
default user umask creates.

`ToasttyAppLogicTests` mirrors the portable `Tests/App` files (the manifest
`include` list) plus `linux/Tests/ToasttyAppLogicTests`:
`LinuxAppLogicIntegrationTests` (bootstraps `LinuxAppLogic` in automation
mode; the Linux `toastty` CLI runs `query list`, `action list`,
`action run workspace.create`, `query run workspace.list` against the real
socket; `session start` + `session ingest-agent-event --source claude-hooks`
moves the panel's session to working, then ready; the terminal seam carries
the launch environment and `terminal.send-text` / `terminal.visible-text`
reach a recording surface; terminal link clicks follow the macOS
command-click rules (Markdown → local-document panel, https → browser panel,
`mailto:` → the platform opener), a browser popup to a local HTML file opens
a browser panel, `performAppCommand("scratchpad.create")` opens a
Scratchpad, and an OSC 9 desktop notification from a background workspace is
delivered through the platform services and its click-through
(`LinuxPlatform.handleNotificationActivation`) focuses the terminal again;
Remote Access pairs a fake native client over the
gateway — QR offer, `/v1/native-pairing/exchange`, `/api/sessions` with the
Bearer credential, `/api/subscribe` WebSocket session list),
`LinuxGatewayWebSocketTests` (device revoke and disconnect-all close sockets
with 1008, with an RFC 6455 client of our own), and `LinuxShimTests` (QR
symbols decoded back by an independent reader — format BCH, unmasking, RS
syndromes, byte segment — plus version selection; PNG output; Network shim
echo and EADDRINUSE mapping; inotify file observation; CombineLatest; alert,
URL, clipboard, notification, window and screen shims; RelativeDateTimeFormatter).

Shared test targets: `CoreStateTests` (`Tests/Core`, which also holds the
RemoteProtocol golden-fixture tests), `ToasttyCLITests` (`Tests/CLI`,
including the Claude/Codex/Cursor/Grok/OpenCode/MimoCode/Pi hook parsers),
`CodexReconciliationTests` (`Tests/CodexReconciliation`). Fixtures are read in
place through `#filePath`, which `#sourceLocation` points at the original tree.

## Runtime paths on Linux

### Coordinator dictation

Dictation uses the system-selected microphone through GStreamer. On Ubuntu,
install `gstreamer1.0-tools` and `gstreamer1.0-plugins-good` if they are not
already present. Toastty holds recorded audio in memory on Linux. The OpenAI
API key is saved separately as `coordinator-dictation-key` in the active
Toastty config directory, in a user-only file (0600). Isolated runs do not
use the normal profile's key.

User configuration stays in `~/.toastty` exactly as on macOS: `config`,
`agents.toml`, terminal profiles, hooks, skills, history, scratchpad
documents, remote-access state, and the agent shim `bin/`. Runtime isolation
(`TOASTTY_RUNTIME_HOME`, `TOASTTY_DEV_WORKTREE_ROOT`, `TOASTTY_RUNTIME_LABEL`)
behaves the same: an isolated runtime home owns its config, `logs/`, and
`instance.json`.

| macOS | Linux |
|---|---|
| `~/Library/Logs/Toastty/toastty.log` | `$XDG_STATE_HOME/toastty/toastty.log` (default `~/.local/state/...`) |
| `~/Library/Logs/DiagnosticReports/` (system crash reports) | `$XDG_STATE_HOME/toastty/crashes/toastty-linux-<pid>-<time>.log`, or `<runtime home>/logs/crashes/` (see below) |
| `$TMPDIR/toastty-<uid>/events-v1-<pid>.sock` | `$XDG_RUNTIME_DIR/toastty/events-v1-<pid>.sock` |
| `$TMPDIR/toastty-runtime-<hash>/events-v1.sock` (isolated runtime) | `$XDG_RUNTIME_DIR/toastty-runtime-<hash>/events-v1.sock` |
| UserDefaults suite `com.GiantThings.toastty.runtime.<hash>` | same suite name; swift-corelibs stores it as `$XDG_CONFIG_HOME/<suite>.plist` |

Crash backtraces: the Swift runtime reads `SWIFT_BACKTRACE` only when it
loads, so `LinuxCrashBacktrace.prepareProcess()` (first in `main.swift`) sets
it to write each backtrace (all threads) to a file in the `crashes` folder
beside the log, and re-executes its own binary (the `/proc/self/exe` target,
so the process keeps the name `toastty-linux`) once. The re-executed process
removes the variable so terminals, agents and the CLI do not inherit it. It is
skipped when `SWIFT_BACKTRACE` is already set (yours wins) and for automation
runs (`--automation`, `TOASTTY_AUTOMATION=1`, `TOASTTY_LINUX_SMOKE_SCRIPT`),
which keep the backtrace on stdout. At startup the log names the folder and
the newest report, and reports past the newest 20 are removed. Before this,
backtraces went only to the journal.

The installed app starts swift-backtrace through `toastty-crash-backtrace`
(`linux/Sources/ToasttyCrashBacktrace/main.c`), found at
`<bin>/../libexec/swift/linux/` beside the installed swift-backtrace it runs
(`swift-backtrace=` in the settings, and `launcher` in the startup log line).
It is found from the app binary, not the runtime's own lookup: a build linked
on a machine with the toolchain loads libswiftCore from the toolchain (its
RUNPATH lists it first), and the runtime would pick the toolchain's
swift-backtrace. The Swift runtime cannot pause threads that block
every signal, such as GLib's `gmain`, so every Toastty crash logs `failed to
suspend thread` and the process can die while the backtrace runs. The
runtime also leaves the memory-server end of its socketpair, and every other
app descriptor, open in swift-backtrace. On 2026-12-09 that left
swift-backtrace waiting forever on a socket whose other end it held itself:
no report, and a process that kept 1.9 GB and 4,500 descriptors in the dead
app's systemd scope. The launcher closes everything but fds 0-2 and the
backtracer's socket on fd 4, so a dead app ends the backtrace. A watchdog
stops a backtrace that runs past 120 s; until it ends, the crashed window
stays frozen.
Dev builds use the toolchain's swift-backtrace directly (no launcher beside
it).

If `$XDG_RUNTIME_DIR` is unset, relative, or missing, socket paths fall back
to the macOS layout under an absolute `$TMPDIR`, and without one under
`~/.toastty/run` (never the shared `/tmp`). Callers that pass an explicit
environment without `XDG_RUNTIME_DIR` (most tests) therefore keep the macOS
`TMPDIR` behavior. On both platforms the server only binds in a socket
directory it owns (made 0700) or a root-owned system directory such as a
sticky `/tmp`. Clients read `current-socket.json` and scan for sockets only in
a directory they own that no one else can write to, and the CLI refuses a
socket owned by another user (`AutomationSocketDirectory`). A relative `XDG_STATE_HOME` is ignored per the XDG spec.
Note `UserDefaults.standard` on Linux uses the executable name as its domain
(`$XDG_CONFIG_HOME/<executable>.plist`, e.g. `toastty-linux.plist`).
swift-corelibs-foundation writes that plist only on `synchronize()` (no
background flush, nothing at exit), so `ToasttyAppDefaults` on Linux writes
every change through; anything that bypasses `ToasttyAppDefaults.current`
must call `synchronize()` itself.

The GTK Preferences dialog persists each setting where the shared code reads
it (`LinuxUIPreferences` with `AppLogicUIPreferenceStorage`, over
`linux/Sources/ToasttyAppLogic/Bootstrap/LinuxAppLogic+Preferences.swift`),
loaded before the first window is built:

| Setting | Store |
|---|---|
| Ask Before Quitting | `AppStore.setAskBeforeQuitting` → `toastty.askBeforeQuitting` (`ToasttySettingsStore`, as the macOS menu toggle); the quit confirmation reads the same value |
| Interface Scale | Reuses the coordinator's `toastty.coordinator.chatTextScale` value in `ToasttyAppDefaults.current`. Reset removes the override. |
| Default Font Size | `terminal-font-size` in the Toastty `config` (the active line is rewritten, or the template's commented example is uncommented in place); startup, Reload Configuration and Ghostty config loads re-apply it |
| Style (Linux only) | `toastty.linux.colorScheme` (`system`/`light`/`dark`) in `ToasttyAppDefaults.current`; `TOASTTY_LINUX_COLOR_SCHEME` overrides it for one run without saving |
| Shortcut Hints (Linux only) | `toastty.linux.showsShortcutHintsWithAlt` |
| Tab bar autohide (Linux only, no dialog row yet) | `toastty.linux.tabBarAutohide` |

Choose **Preferences → General → Interface Scale** to resize native text in
all windows from 80% to 200%. At 100%, GTK uses the desktop font and text
scaling. With the coordinator composer focused, Ctrl++ or Ctrl+= and Ctrl+-
adjust the scale by ten percentage points. Ctrl+0 restores 100%. Terminal
fonts, browser pages, local documents and Scratchpad content keep their own
sizes.

Choose **Preferences → General → Style** to use **Follow System** (the
default), **Light**, or **Dark**. Changes apply immediately to the sidebar,
task and coordinator views, dialogs, and Toastty's web panels. Scratchpad
documents can use `data-toastty-theme` on their root to adapt their own HTML.
Terminal colors still come from Ghostty: a fixed theme stays fixed, and a
`light:…,dark:…` Ghostty theme pair continues to respond to appearance.

All of these follow runtime isolation (the isolated suite and config file)
and, like `AppStore`'s own settings, are neither loaded nor saved in
automation sessions, so scripted runs start from defaults. The reducer-only
binding (`TOASTTY_LINUX_REDUCER_STORE=1`) keeps them in memory.

Nothing in the shared modules uses Application Support or Caches, so no XDG
data/cache mapping is needed there yet.

## Linux shims

`linux/Sources/Shims/ToasttyFoundationShim` is implicitly imported into every
mirrored shared target (`implicitImports` in `linux/shared-sources.json`). It
provides only what swift-corelibs-foundation and Glibc lack, under the Darwin
spelling shared code already uses:

- `AttributedString(markdown:)`: built with swift-markdown (cmark-gfm), with
  the same `link` runs Apple's parser produces (code spans/blocks and images
  carry no link). Used by `RemotePreviewLinkReference`.
- `stat.st_mtimespec` / `st_ctimespec` / `st_atimespec`, `MAXPATHLEN`.
  For `CoreState`, the mirror uses Glibc's native modification and change
  time field names directly.
- `F_FULLFSYNC`: an invalid fcntl command, so shared code falls back to
  `fsync(2)`, which already flushes the device cache on Linux.
- `F_SETNOSIGPIPE`: enables process-wide SIGPIPE suppression before returning
  an invalid fcntl command. Pipe writes then report EPIPE on Linux, including
  those in the shared Claude stream process.
- `CFGetTypeID(NSNumber)` and `CFBooleanGetTypeID()`: forward to CoreFoundation
  for the Codex request decoder, without re-exporting its C declarations into
  the mirrored Swift sources.
- `socket(_:_:_:)` overload accepting Glibc's `__socket_type`
  (`SOCK_STREAM`), `__darwin_suseconds_t`.
- `posix_spawn` overload with Darwin's optional `argv`/`envp` pointers.
- `stderr`/`stdout` as constants (Glibc's mutable globals fail Swift 6
  concurrency checking).
- `_NSGetExecutablePath`, backed by `/proc/self/exe`.

`ToasttyCLIKit` and its tests also import `FoundationNetworking` (URLSession,
URLRequest) implicitly.

## App logic (`ToasttyAppLogic`)

`ToasttyAppLogic` (block `// MARK: app-logic` in `linux/Package.swift`) is the
UI-free part of `Sources/App` compiled for Linux: `AppStore`, the automation
socket server and command executor, AppControl, managed agents (catalog,
launch planner/service, command shims, helper staging, skills managers,
Codex integration and log watcher), hook dispatch, `SessionRuntimeStore`,
workspace merge, layout persistence, notifications, preferences/config,
routing, terminal profiles, the shared `TerminalRuntimeRegistry` (without
GhosttyKit), `WebPanelRuntimeRegistry`, Scratchpad documents, and the Remote
Access backend (gateway, service, Tailscale Serve, push relay, previews,
transcripts, session starter, pairing QR). Everything in `Sources/App` stays
module-internal; the frontend uses the public facade `LinuxAppLogic`.

```
ToasttyFoundationShim   (shared-core) Foundation/Glibc gaps
ToasttyAppKitShim       AppKit, UserNotifications, CoreGraphics session,
                        UniformTypeIdentifiers, the few SwiftUI value types
                        (KeyEquivalent, EventModifiers, Font.Weight, Text.TruncationMode,
                        UnitPoint, FocusedValues), Combine gaps (CombineLatest),
                        Foundation gaps (RelativeDateTimeFormatter,
                        NSString.stringEncoding/abbreviatingWithTildeInPath,
                        AttributedString markdown options, URLSession.bytes(for:),
                        inotify-backed DispatchSource.makeFileSystemObjectSource,
                        Darwin libc spellings), LinuxPlatformServices
ToasttyNetworkShim      NWListener/NWConnection/NWParameters/NWError over POSIX sockets
ToasttyAppLogic         mirrored Sources/App subset + linux/Sources/ToasttyAppLogic
ToasttyAppLogicTests    mirrored Tests/App subset + linux/Tests/ToasttyAppLogicTests
```

Mirroring (see `scripts/linux/sync-shared-sources.py`): the App targets use
`exclude` (views, Ghostty host, WebKit runtimes), `extraSources` (Linux-only
directories that must share the module, plus two `Tests/Core` fixtures),
`importRewrites` (`SwiftUI` → `ToasttyAppKitShim`; tests'
`@testable import ToasttyApp` → `ToasttyAppLogic`), and `darwinQualifier`
(`Darwin.` → `ToasttyAppKitShim.`, which re-exports Glibc and adds
Darwin-only calls), and `textRewrites` (`.st_mtimespec` → `.st_mtim` and
friends: fresh SwiftPM builds intermittently missed ToasttyFoundationShim's
`stat` extension members in this target; `.receive(on: RunLoop.main)` and
`scheduler: RunLoop.main)` → `DispatchQueue.main` in `RemoteAccessService`:
both are the main thread in the app, but only the main queue runs where
nothing spins `RunLoop.main`, such as Swift Testing's `dispatchMain`). Implicit imports: ToasttyFoundationShim,
FoundationNetworking, OpenCombine(+Foundation, Dispatch), ToasttyAppKitShim.

Build/test only these targets while other frontends are mid-change:

```bash
cd linux && source env.sh
swift build --target ToasttyAppLogic           # library
scripts/linux/test.sh --app-logic              # app-logic tests only (see Test)
```

### Bootstrap and facade (`LinuxAppLogic`)

`LinuxAppLogic(options:)` (`linux/Sources/ToasttyAppLogic/Bootstrap/`)
builds the app in the order of `ToasttyApp.init`: runtime environment →
setup templates → config/settings → layout restore (`AppBootstrap.make`) →
socket path + `instance.json` → `AppStore` → agent/terminal-profile catalogs →
terminal and web runtime registries → helper staging (`toastty`,
`toastty-agent-shim` next to the executable unless `Options` overrides) +
agent command shims → terminal launch environment → hook dispatcher →
`SessionRuntimeStore` → merge coordinator, annotations, notification routing →
config state → skills managers + `AgentLaunchService` → `RemoteAccessService`
(starts the gateway when Remote Access was left on) → layout persistence →
automation socket → Codex hook maintenance. It reads this process's arguments
and environment exactly like macOS (`--automation`/`TOASTTY_AUTOMATION`,
`TOASTTY_RUNTIME_HOME`, `TOASTTY_SOCKET_PATH`, ...). SIGPIPE is ignored
process-wide. Resources: `Options.appResourcesPath`, else
`$TOASTTY_APP_RESOURCES_PATH`, `<exe>/../share/toastty/Resources`,
`<exe>/Resources`, or the checkout's `Sources/App/Resources`; the resolved
path is exported as `TOASTTY_APP_RESOURCES_PATH`.

Facade (all `@MainActor`):

| Area | API |
|---|---|
| Lifecycle | `markAutomationReady()` (after the first window shows), `shutdown(reason:)` (flushes layout, stops servers), `flushPersistedLayout(reason:)`, `reloadConfiguration()`, `socketPath`, `cliExecutablePath`, `agentShimExecutablePath`, `appResourcesPath`, `automationStartupError`, `isAutomationMode`, `runtimeHomePath` |
| State | `state: AppState`, `send(_:source:) -> Bool` (through `AppStore.send`), `statePublisher: AnyPublisher<AppState, Never>`, `observeState(_:) -> LinuxAppLogicSubscription` (fires now and after each change), `window(id:)` |
| Commands | `navigateBack()`, `navigateForward()`, `focusNextUnreadOrActivePanel(windowID:)`, `closeFocusedPanel(workspaceID:)`, `closePanel(panelID:)` (macOS confirmation rules via `NSAlert` → platform alerts), `watchRunningCommand(windowID:)` |
| Sessions | `sessionStatuses(workspaceID:)`, `sessionStatus(panelID:)`, `isLaterFlagged(sessionID:)`, `setLaterFlag(sessionID:isFlagged:)`, `observeSessions(_:)`, `sessionsWillChangePublisher` |
| Agents | `agentProfiles: [LinuxAgentProfileSummary]`, `launchAgent(profileID:workspaceID:panelID:) throws -> sessionID`, `agentCatalog`, `agentProfilesFilePath`, `observeAgentCatalog(_:)`, `canLaunchAgent(profileID:windowID:)`, `launchAgentFromUI(profileID:windowID:)` (the macOS `AgentLaunchUI` path: Codex status-hook preflight, async launch, failure alert) |
| Terminal seam | see below |
| Web panels | see below |
| Remote Access | `isRemoteAccessAvailable`, `remoteAccessStatus: LinuxRemoteAccessStatus?` (indicator/title/detail as on macOS, port, origin, devices, open offer's fallback code/expiry, `canIssuePairingOffer`), `remoteAccessWillChangePublisher`, `setRemoteAccessEnabled(_:)` (settings switch: listener + Tailscale Serve), `setRemoteAccessTailnetOrigin(_:)`, `retryRemoteAccessTailnetSetup()`, `issueRemoteAccessPairingOffer()`, `remoteAccessPairingQRCodePNG: Data?`, `cancelRemoteAccessPairingOffer()`, `revokeRemoteAccessDevice(_:)`, `revokeAllRemoteAccessDevices()` |

Agent launching in the GTK UI: `runWithAppLogic` hands the agent catalog and
an `AppLogicAgentLauncher` to `TerminalProfileShortcuts`, which turns each
profile into an `agent.run.<id>` command (macOS palette ids): a header button
per profile (macOS top bar; "Get Started…" when `agents.toml` has none, hidden
when `showsTopBarButtons = false`), a "Run Agent: <name>" palette entry, and a
`Ctrl+Alt+<shortcutKey>` launch (macOS Cmd+Opt). `ProfileShortcutRegistry`
resolves collisions with terminal-profile splits; windows rebuild their
shortcut matcher and buttons when either catalog reloads.

Window geometry: the window stores its unmaximized size
(`default-width`/`-height`, debounced) with `updateWindowFrame`; Wayland gives
no position, so `frame.x/y` keep their previous values. The sidebar and right
panel have drag handles (`SplitViewResizeHandle`) that send `setSidebarWidth`
(Linux default 248 pt, override clamped 160–480) and `setRightAuxPanelWidth`
(40% of the window until resized, then the stored width capped at 80%). All
three persist with the layout.

The GTK frontend runs on this layer (`TOASTTY_LINUX_APP_LOGIC`, defined for
`ToasttyLinuxUI`, which depends on `ToasttyAppLogic`):
`ToasttyLinuxMain.run` calls `runWithAppLogic`
(`linux/Sources/ToasttyLinux/UI/App/AppLogicStoreBinding.swift`), which
installs the main-loop integration, builds `LinuxAppLogic`, wraps it in
`AppLogicStoreBinding` (the `LinuxStoreBinding`: `state` = `displayState`,
`send` → `AppStore.send`, sessions → `SessionRuntimeStore`, app commands →
`performAppCommand`), installs `GtkPlatformServices`, attaches the WebKitGTK
panels (`webPanelHost.attach(logic:)`), installs Ghostty terminals with
`AppLogicTerminalRuntimeBridge` and the Remote Access UI, marks automation
ready after activation, quits on SIGTERM/SIGINT through the Quit path, and
calls `logic.shutdown()` on exit. Scripted UI runs (`TOASTTY_LINUX_SMOKE_SCRIPT`)
run as automation sessions with an isolated runtime home.
`TOASTTY_LINUX_REDUCER_STORE=1` keeps the old reducer-only binding.

App commands from `LinuxCommandTable` that need app-logic services go
through `logic.performAppCommand(_:windowID:)`: `app.reload-configuration`,
`navigation.back`/`forward`, `panel.focus-next-unread-or-active`,
`panel.process-watch.create`, `scratchpad.create`,
`scratchpad.show-current-session`, `app.config.manage`,
`terminal.profiles.manage`, `agent.profiles.manage` (open in a
local-document panel, like macOS), `agent.status-hooks.setup`,
`diagnostics.snippet.copy`.

End-to-end check on a private Broadway display:
`scripts/linux/e2e-app-logic.sh` (workspace creation over the socket + CLI,
`terminal.send-text`/`terminal.visible-text` through Ghostty, a fake managed
agent whose `session ingest-agent-event` makes its session working, layout
persistence across a SIGTERM restart, a scripted UI run whose
`scratchpad.create` window action reaches `performAppCommand` and opens a
Scratchpad panel, an agent Scratchpad's console messages and errors in
`panel.scratchpad.state` `recentDiagnostics`, the Claude launch staging the
shipped Toastty skills and
`toastty setup guide --topic workflows` naming an existing examples
directory, and background browser loading: after a restart, browser panels
in an unselected workspace load through `panel.browser.state` /
`panel.browser.reload` and report `finished`, or `failed` with WebKit's
error). `scripts/linux/e2e-install.sh` installs into a throwaway prefix,
checks the bundled skills, workflow examples and web panels, and runs the
same checks against the installed binaries (`TOASTTY_LINUX_E2E_BIN`).
`scripts/linux/socket-request.py` sends single raw socket requests (e.g.
`automation.dump_state`).

### Main loop integration (required)

`@MainActor` tasks, `DispatchQueue.main`, and `RunLoop.main` timers
(`debounce`, `Timer`) only run when something drains libdispatch's main
queue and runs CFRunLoop; `g_application_run` does neither. The frontend must
install, once, on the main thread:

```swift
if let fd = LinuxMainLoopIntegration.mainQueueFileDescriptor {
    g_unix_fd_add(fd, G_IO_IN) { LinuxMainLoopIntegration.drainMainQueue(); return true }
}
// Re-arm a GLib timeout for the returned date after every call:
let next = LinuxMainLoopIntegration.serviceRunLoop()
```

Without this the automation socket accepts connections but never answers
(its command executor hops to the main actor). `AppLogicMainLoop` in
`AppLogicStoreBinding.swift` installs exactly this (GIOChannel watch on the
eventfd, plus a ≤50 ms re-armed timeout for RunLoop timers). `Task { @MainActor }`
jobs are main-queue jobs, so the same watch runs them (the Broadway tests
exercise the coalesced-title tasks; a standalone check confirmed
`DispatchQueue.main.async`, `Task { @MainActor }` and `Timer` all fire). Swift
Testing parks the main thread in `dispatchMain()`, where the handle is
unavailable; the frontend must never call `dispatchMain()` or use an async
`main`.

Views coalesce redraws with `RenderScheduler` (`UI/GLib/RenderScheduler.swift`),
not a bare `G_PRIORITY_HIGH_IDLE` idle. A request from outside a render runs
at high idle priority, before GTK's layout and paint (`GDK_PRIORITY_REDRAW`).
A request made while a scheduled render runs waits at default idle priority,
after the paint. A render that changed published state its views observe
used to re-queue itself ahead of the paint forever: the Tasks list updated
only while the pointer moved over the window. Such a loop is now logged once
a minute ("A view keeps re-rendering itself", with the view's name) and
should be fixed at its source.

Spinners in rows that rebuild use `toastty_clock_spinner_new()` (CGtkShim
`ClockSpinner.c`), not `GtkSpinner`: its angle follows the frame clock's
time, so a spinner recreated by a rebuild keeps turning instead of jumping
back to 0°.

Edits app-logic made in other workstreams' files for the wiring:
`linux/Package.swift` gtk-shell block (`ToasttyLinuxUI` depends on
`ToasttyAppLogic`, defines `TOASTTY_LINUX_APP_LOGIC`),
`UI/App/ToasttyLinuxMain.swift` (app-logic path), new
`UI/App/AppLogicStoreBinding.swift`, `UI/Terminal/AppLogicTerminalRuntimeBridge.swift`
(runtime events and links through the facade), `UI/Desktop/DesktopNotifications.swift`
(drops notifications when the application has no session bus, which would
otherwise trip GIO CRITICALs in DBus-less test runs).

### Platform services (`LinuxPlatformServices`)

`linux/Sources/Shims/ToasttyAppKitShim/LinuxPlatformServices.swift`. Shared
code keeps calling AppKit/UserNotifications names; the shims forward to
`LinuxPlatform.services` (install with `LinuxPlatform.install(_:)` or
`LinuxAppLogic.Options.platformServices`, before bootstrap):

| Requirement | Used for (AppKit call it replaces) | GTK implementation |
|---|---|---|
| `isApplicationActive` | `NSApp.isActive` (notification suppression, focus restore) | any window `is-active` |
| `activateApplication()` | `NSApp.activate` | present the last active window |
| `openURL(_:) -> Bool` | `NSWorkspace.open` (links, config files, folders) | `gtk_uri_launcher_launch` / `g_app_info_launch_default_for_uri` |
| `runModalAlert(_:) -> Int` | `NSAlert.runModal()`; returns the 0-based button index, OR `LinuxAlertResponse.suppressionFlag` if the suppression checkbox was checked | `AdwAlertDialog` + nested main loop |
| `presentAlert(_:windowID:completion:)` | `NSAlert.beginSheetModal` | `AdwAlertDialog` on that window |
| `writeClipboardString` / `readClipboardString` | `NSPasteboard.general` | `GdkClipboard` (read may return the last known value) |
| `setApplicationBadgeCount(_:)` | dock badge | `com.canonical.Unity.LauncherEntry` `count`/`count-visible` |
| `windowSnapshots()` | `NSApp.windows`, `keyWindow`, `mainWindow` (window IDs are Toastty window UUIDs; `hasTextInputFocus` stops focus restoration stealing from text entries) | your windows |
| `presentWindow(id:makeKey:)` | `makeKeyAndOrderFront`/`orderFront` | `gtk_window_present` |
| `screenSnapshots()` | `NSScreen.screens` (layout profile selection) | `GdkMonitor`s; post `LinuxPlatform.postScreenParametersChanged()` on change |
| `captureWindowPNG(id:)` | automation screenshots | `gtk_widget_snapshot` → texture → PNG |
| `userIdleSeconds()`, `isScreenLocked()` | Remote Access push gating | default queries Mutter IdleMonitor (gdbus) and logind `LockedHint` |
| `notificationAuthorization()`, `requestNotificationAuthorization()`, `deliverNotification(_:)`, `removeNotifications(identifiers:)` | `UNUserNotificationCenter` | `GNotification` (`g_application_send_notification`, id = `identifier`) |

Callbacks into the app: `LinuxPlatform.handleNotificationActivation(identifier:userInfo:)`
when a notification is clicked (routes to the panel exactly like macOS),
`LinuxPlatform.postApplicationActivationChange(isActive:)`,
`postScreenParametersChanged()`, `postApplicationWillTerminate()`.

Codex questions (Linux-only, `ToasttyAppLogic/Agents/CodexPendingQuestionMonitor.swift`
and `Bootstrap/LinuxAppLogic+CodexQuestions.swift`): Codex 0.163+ asks with
the async `request_user_input_async` tool, which returns at once while the
turn keeps working, so hooks report "working" and the shared
`CodexSessionLogWatcher` (which knows the older blocking
`request_user_input` event) never sees the question. The monitor polls each
active Codex session's rollout (its captured resume record) once a second,
keeps unanswered questions until a `<send_user_message_question_reply>`
names their call or any other user message arrives, and the sidebar shows
the session as needing an answer ("question" chip, approval styling, the
question as its summary). A new question the user is not looking at also
marks the panel unread and posts a desktop notification (the shared
notification path suppresses those for managed sessions). macOS has the
same gap; the shared watcher would be the place to fix it there.

Dock badge: nothing calls `setApplicationBadgeCount` (macOS shows no Dock
badge). The number Ubuntu Dock shows is its own count of Toastty's
notifications in GNOME's message tray, which outlive the app. So the GTK
frontend withdraws a notification once its panel (or workspace) is no
longer unread, withdraws all of them at quit, and at startup withdraws
whatever a crashed run left (`UI/Desktop/UnreadAttention.swift`; the ledger
is `linux-desktop-notifications.json` in the runtime's config directory).
`SeenUnreadClearScheduler` there ports macOS `WorkspaceView`'s seen-unread
clear (the focused unread panel of a shown workspace is marked read 300 ms
after it is on screen while Toastty is active); `WorkspaceView.swift` is
not part of the Linux build.

Reading, as on macOS, also happens on a click and on activation:

- Every mouse press in a panel activates it, already focused or not, like
  macOS `TerminalHostView.mouseDown` / `BrowserPanelView` (both send
  `focusPanel` on each mouse down). That focus action is what reads the
  panel's unread mark and the workspace-scoped unread count that
  `toastty notify` without `--panel` records; before, a click in the
  focused pane did nothing and that sidebar dot stayed lit until the user
  switched workspaces away and back. `PanelFrame` (main area) and
  `WebPanelController` (right panel) send the action only when it changes
  something (`SeenUnreadPolicy.clickNeedsFocusAction`).
- `LinuxAppController` reports Toastty gaining or losing focus (window
  `is-active`, coalesced so moving between Toastty windows is not a
  resign/activate pair) to `LinuxAppLogic.applicationActivityDidChange`,
  which posts `NSApplication.didBecomeActiveNotification` /
  `didResignActiveNotification` through
  `LinuxPlatform.postApplicationActivationChange` (nothing posted them
  before) and acknowledges the visible program-status result, as macOS
  `AppWindowView` does on `didBecomeActive`.
- Sidebar session rows follow macOS `sessionRailState`: a ready session
  shows the ready dot only while its panel is unread
  (`SidebarSessionRowModel.dotClass`); before, the dot stayed after the
  user had seen the result.

`HeadlessLinuxPlatformServices` is the default: `xdg-open`, alerts answered
with their cancel button (`LinuxAlertRequest.safeDefaultButtonIndex`) and
logged to stderr, notifications recorded and logged, a process-local
clipboard. Tests use its `alertResponder`, `urlOpener`, `deliveredNotifications`.

### Terminal runtime seam

Shared terminal logic compiles on Linux without `TOASTTY_HAS_GHOSTTY_KIT`:
`TerminalRuntimeRegistry`, `TerminalWindowRuntimeStore`,
`TerminalWorkspaceRuntime`, `TerminalControllerStore`,
`TerminalWindowRuntime(Context)`, `PanelHostLifecycle`, the focus
coordinator, live-title and read-activity stores. Everything that needs an
AppKit view or `ghostty_surface_t` is excluded: `TerminalSurfaceController`,
`TerminalHostView`, `TerminalHostGhosttySupport`, `TerminalSurfaceScrollView`,
`GhosttyRuntimeManager`, `GhosttySurfaceSemanticState`,
`GhosttyClipboardBridge`, `TerminalSurfaceDiagnostics` (the Ghostty-only
`TerminalMetadataService`, `TerminalActionRouter`,
`TerminalStoreActionCoordinator`, `TerminalWorkspaceMaintenanceService`
compile to nothing).

`linux/Sources/ToasttyAppLogic/Terminal/LinuxTerminalSurface.swift` replaces
`TerminalSurfaceController` with the same registry-facing API and forwards to
a frontend object:

```swift
@MainActor public protocol LinuxTerminalSurface: AnyObject {
    var isReadyForInput: Bool { get }            // realized, mapped, surface exists
    func sendText(_ text: String)                // ghostty_surface_text (paste-style)
    func sendReturn() -> Bool                    // real Return key press
    func sendEscape() -> Bool                    // real Escape key press (agent interrupt)
    func readText(includeScrollback: Bool) -> String?   // viewport or whole screen
    func performBindingAction(_ action: String) -> Bool // "start_search", "search:<needle>",
                                                        // "navigate_search:next|previous", "end_search"
    func grabFocus() -> Bool
    var promptState: LinuxTerminalPromptState { get }   // .unavailable/.exited/.idleAtPrompt/.busy
    var needsCloseConfirmation: Bool? { get }    // ghostty_surface_needs_confirm_quit
    func invalidate()                            // panel removed; free the surface
}
```

Flow for each terminal panel the UI shows:

1. `logic.terminalLaunchConfiguration(panelID:)` → environment (Toastty
   socket, panel ID, CLI path, agent-shim `PATH`, pane journal, profile
   variables), working directory, `initialInput` (profile startup command or
   restored agent resume command), font size. Pass them to
   `ghostty_surface_config_s` (`env_vars`, `working_directory`,
   `initial_input`, `font_size`).
2. `logic.attachTerminalSurface(surface, panelID:)` once the widget is live,
   `logic.detachTerminalSurface(panelID:)` when it is destroyed or moved.
3. `logic.terminalSurfaceDidLaunch(panelID:)` after the shell spawns
   (restored managed agents submit their resume command after this).
4. Input reporting: `terminalDidReceiveLocalInput(panelID:isPaste:)` for every
   key/paste (closes remote-send drafts), `terminalDidReceiveInterruptKey(panelID:isEscape:)`.
5. Runtime actions: `logic.handleTerminalRuntimeEvent(panelID:event:)` with
   `LinuxTerminalRuntimeEvent` — `.title` (OSC 0/2), `.workingDirectory`
   (OSC 7), `.commandFinished(exitCode:durationNanoseconds:)`,
   `.childExited(exitCode:runtimeMilliseconds:)`, `.programStatus` (OSC 7501
   report/prompt/reset/exit), `.desktopNotification(title:body:)` (OSC 9/777),
   `.bell`. These run the macOS path: `TerminalMetadataService` (compiled on
   Linux; title coalescing and startup-command suppression into the live
   title store, cwd normalization, command-finished session lifecycle and
   pane journal, notification routing with unread marking and managed-session
   suppression through `SystemNotificationSender`), `SessionRuntimeStore`
   program status (sidebar rows), and exit state (close confirmation and prompt
   state). `.bell` is unhandled, as on macOS. `reportTerminalMetadata` is a
   shorthand for title/cwd.
6. Links: `logic.openTerminalLink(panelID:url:alternate:)` is macOS's
   `openCommandClickLink` (local documents and directories by routing
   preferences, local HTML in the browser panel, other URLs per URL routing).
7. Titles: live titles are display state (not persisted), as on macOS. Read
   `logic.terminalDisplayTitle(panelID:)`, or `logic.displayState` /
   `observeDisplayState(_:)`, which fold live titles into each terminal
   panel's `title` (the GTK store binding does this). A change of only a
   title does not run `observeDisplayState`: a working agent animates its
   title several times a second, and a full window render for each one made
   typing and the busy spinner stutter. `observeLiveTitles(_:)` reports the
   panel, and `LinuxWindowController.liveTitleChanged` updates the pane
   header, the tab and the window subtitle. A new place that shows a live
   title must be updated there too. Process-cwd fallback for
   shells without OSC 7 uses `/proc` (`linux/Sources/ToasttyAppLogic/Terminal/LinuxTerminalProcessWorkingDirectoryResolver.swift`),
   bound in `terminalLaunchConfiguration` / `terminalSurfaceDidLaunch`.
   `setGhosttyConfiguredFontPoints(_:)` after loading Ghostty config.
   Window font size: `AppState.effectiveTerminalFontPoints(for:)`.

The registry then provides, unchanged from macOS: `sendText`, managed-agent
command delivery, remote send/interrupt, `readVisibleText`, search state,
focus restore, file drops, close confirmation, and prompt state (two
`#elseif os(Linux)` branches in `TerminalRuntimeRegistry.swift` read the
surface's prompt and close state). The Ghostty host itself (keyboard/IME,
mouse, rendering, clipboard, search UI) is the GTK frontend's
`linux/Sources/ToasttyLinux/UI/Terminal` (`AppLogicTerminalRuntimeBridge`
implements `LinuxTerminalSurface` and forwards runtime events); the macOS
AppKit host files stay excluded.

#### Startup order

A restored terminal costs about 50 ms on the main thread (a shell and an
OpenGL context), so a start with dozens of them shows the window first:

1. `LinuxAppController.onFirstActivation` calls `logic.prepareRestoredAgents()`
   (`TerminalRuntimeRegistry.prepareRestoredManagedLaunches`). It plans the
   resume of each restored agent and starts its session, before any window,
   terminal or store observer. Without it, tasks and the sidebar would take an
   agent whose terminal does not exist yet for one that ended. Within this
   batch, the agents share one check of Toastty's skills on disk.
2. `WorkspaceContentController` makes only the selected workspace in its first
   render, and `present()` shows the window.
3. After the first frame it makes the other workspaces one at a time from an
   idle callback: the coordinator, then workspaces with an agent to resume,
   then the rest. Input and drawing run between two of them. A workspace is
   made at once when the user opens it, or when a running pane moves into it.
   `terminalLaunchConfiguration` then returns the prepared resume.

`LinuxAppController.hasRemainingWorkspaces` is true until step 3 ends.
Automation is reported ready, and automation scripts start, only after it.

A resume command goes to its terminal without asking for the keyboard: GTK
gives a widget the focus only in the active window and the visible workspace.
The login shell that finds the agents' `PATH` (`ManagedAgentBasePathResolver`)
runs in a session of its own: an interactive shell in the background of the
terminal that started Toastty would be stopped by the kernel.

### Web panel seam

`WebPanelRuntimeRegistry` is shared; `linux/Sources/ToasttyAppLogic/WebPanels/LinuxWebPanelRuntimes.swift`
replaces the three WKWebView runtimes with the same registry-facing API.
The pure models were split out of the macOS runtime files
(`BrowserPanelModels.swift`, `LocalDocumentPanelModels.swift`,
`ScratchpadPanelModels.swift`). Hosts the panels frontend implements:
`LinuxBrowserPanelHost` (load/back/forward/reload, location focus,
favicon PNG, screenshot PNG), `LinuxLocalDocumentPanelHost` (edit/save/cancel,
close confirmation, reveal line, search), `LinuxScratchpadPanelHost` (focus,
reload document). Attach with `logic.attachBrowserHost(_:panelID:)`,
`attachLocalDocumentHost`, `attachScratchpadHost` (and `detach…`); report
browser metadata with `browserDidUpdate(panelID:title:url:)`,
`browserDidRequestFocus`, `browserRequestsSecondaryOpen`.
`browserRequestsSecondaryOpen` follows `AppURLRouter` (URL routing
preferences, local documents with line numbers, external apps) except for
`file://` HTML pages and `toastty://` pages: macOS hands those to
`NSWorkspace`, which reopens them in a browser or in Toastty, while
`xdg-open` has no route back, so Linux opens them in a Toastty browser panel
(the same rule as a terminal click on a local HTML file). A browser panel
that was never shown (another workspace or tab, or restored unselected) has
no host: `panel.browser.state` and `panel.browser.reload` then have the
frontend build its `BrowserPanelController` off screen
(`LinuxAppLogic.setBrowserHostMaterializer`, `LinuxAppController.materializeWebPanel`),
so it loads in the background as macOS's runtime-owned WKWebView does; it
reports `detached` until it is in a window, and is reused when mounted and
closed with its panel. The host reports main-frame results with
`browserNavigationDidChange(panelID:event:)` (WebKitGTK `load-changed` /
`load-failed` / `web-process-terminated`; internal start, invalid-URL and
WebKit error pages and superseded loads are not results), which back
`navigationState` and `navigationError`; `observedURL`, `title` and
`runtimePageZoom` come from the web view. Without a host, other commands
return "not handled".
The local-document runtime does not yet load files, compute
`LocalDocumentPanelBootstrap`, or watch files itself (macOS does that inside
the WKWebView runtime); that logic belongs in the panels port.
It accepts the registry's Markdown view mode, appearance and link opener and
keeps the appearance in step across panels (`applyAppearance`), but the
WebKitGTK host has no view-mode toggle or appearance menu yet: Markdown
shows formatted, the bundle's default. The Scratchpad runtime applies
`adjustMagnification` to its attached view. The `panel.scratchpad.state`
query reports that view's `runtimeMagnification`, or 1 when detached.

### Remote Access on Linux

The gateway listens on 127.0.0.1 through `ToasttyNetworkShim`; WebSocket and
HTTP framing are the shared code. Tailscale Serve setup and tailnet origin
detection use the `tailscale` CLI from `/usr/bin`, `/usr/local/bin`,
`/usr/sbin`, or `/snap/bin` (`TOASTTY_TAILSCALE_CLI_PATH` in debug builds).
`tailscale serve` needs `tailscale set --operator=$USER` once on Linux.
Pairing QR codes come from a pure-Swift encoder
(`linux/Sources/ToasttyAppLogic/RemoteAccess/RemoteAccessPairingQRCode.swift`:
byte mode, ECC M, smallest version, 8 px modules, 4-module quiet zone) as an
RGBA bitmap/PNG. Push relay configuration comes from
`TOASTTY_PUSH_RELAY_URL`, `TOASTTY_PUSH_RELAY_ID`,
`TOASTTY_PUSH_APNS_ENVIRONMENT` (macOS reads Info.plist); unset disables push.

### App files not compiled on Linux

- SwiftUI views and scene plumbing (45 files incl. `ToasttyApp.swift`,
  `SidebarView`, `WorkspaceView`, `AppWindow*`, `Theme`, settings views):
  rewritten in GTK. `ToasttyApp`'s static helpers are ported in
  `LinuxAppConfiguration` (and forwarded by a Linux `enum ToasttyApp` so the
  shared tests check the Linux port).
- Ghostty host files (see terminal seam), WebKit runtimes and views
  (`BrowserPanelRuntime`, `LocalDocumentPanelRuntime`, `ScratchpadPanelRuntime`,
  `WebPanelContainerView`, `ToasttyPageSchemeHandler`, `BrowserLinkRoutingRules`,
  and the AppKit/SwiftUI annotation views plus the CoreGraphics
  `BrowserAnnotatedScreenshotRenderer`; the annotation model, geometry,
  session, payload builder, screenshot writer and send flow compile, see
  "Browser annotation mode").
- AppKit input/menu/window plumbing: `DisplayShortcutInterceptor`,
  `DisplayShortcutConfig`, `NavigationMouseInterceptor`,
  `WindowCommandController`, `CommandPalettePanel`, `WindowMovementSuppression`,
  `TextInputResponderPolicy`, `ToasttyApplicationIconPolicy`,
  `LocalDocumentOpenPanel`, `DiagnosticsPresenter`.
- Command palette catalog/view model/action handler (bound to the macOS
  menu controllers in `ToasttyCommandMenus`); gtk-shell has `LinuxCommandTable`.
  The fuzzy scorer, file search engine, file-open provider, usage tracker, and
  context compile.
- Sparkle updates; `RemoteAccessPairingQRCode` (Linux replacement).
- Tasks, Coordinator and Quick Entry views: the SwiftUI and AppKit views
  (`TasksView`, `TaskSetupCard`, `TaskWebhookApprovalViews`,
  `TaskContextMenuItems`, `TaskMarks`, the coordinator chat, composer, dock,
  mentions and panel chrome, `WhatsNewSheet`, the sidebar's task rows and
  coordinator row, `LiveColumnResize`, `ToastyIcon+Mac`, the quick entry
  panel, picker panel, text editor and Carbon hot key, the attachment chip
  and text view) and the macOS halves of the shared view models
  (`QuickEntryController+Mac`, `CoordinatorChatModel+Mac`,
  `DraftAttachments+Mac`), plus the AppKit key monitor
  `CoordinatorTerminalKeyLog`. GTK draws all of it; see "Tasks and the
  coordinator".
- `Sources/ConversationUI`: its SwiftUI views are not built. Its model files
  (rows, blocks, turns, send items, markdown chunks, mentions, the read
  point, `ToasttyTranscriptLayout`, `ToasttyTranscriptLabels`) build as a
  Linux `ConversationUI` module (manifest `include` list).
- Tiny pieces of excluded files that included logic needs are restated in
  `linux/Sources/ToasttyAppLogic/Compat/ExcludedViewStubs.swift`
  (`CursorDiagnostics`, `SessionStatusIndicatorState`, `ToastyTheme` metrics,
  `DisplayShortcutConfig` counts, `TerminalKeyPress`, and an inert
  `CoordinatorTerminalKeyLog`); keep them in step with macOS.

### Tasks and the coordinator

The task system runs on Linux as on macOS: `LinuxTaskStack`
(`linux/Sources/ToasttyAppLogic/Bootstrap`) builds what `ToasttyApp.init`
builds (`TaskCoordinator`, `TaskBoardStore`, `PullRequestStateCache`,
`TaskWebhookService`, `LiveTaskSessions`, `CoordinatorController` with its
`CoordinatorChatModel`, `QuickEntryController`, the session close and exit
controllers) and hands them to the automation socket and Remote Access, so
`toastty task …`, `toastty coordinator …` and the phone's task board work.

The GTK views (`linux/Sources/ToasttyLinux/UI/Tasks` and `UI/Coordinator`)
bind to the shared view models directly: `ToasttyAppLogic` and
`ConversationUI` build with `-enable-testing` (`linux/Package.swift`), and the
GTK files use `@testable import`. There is no mirrored public facade to keep
in step. A window gets the UI through `LinuxWindowFeature`
(`PanelHostRegistry.windowFeatureFactories`): a covering page, a column
before the content, rows above the sidebar, palette rows and commands.

| Surface | GTK | Shared logic |
|---|---|---|
| Tasks view (Ctrl+Shift+D, Esc, ↑/↓) | `TasksPage` | `TasksViewSections`, `TaskBoardPresentation`, `TaskActions`, `TaskStageMarkKind`, `TaskSetupCardPresentation`, `TaskWebhookApprovalPresentation` |
| Sidebar with tasks | `SidebarTasksView`, `SidebarTasksModel` | `SidebarBuckets`, `SidebarBucket`, `SidebarSubspacePresentation`, `SidebarRecentToShip`, `SidebarCoordinatorPresentation` |
| Coordinator chat, full view and dock (Ctrl+Shift+K) | `CoordinatorChatView`, `TranscriptView`, `MarkdownWidgets`, `MessageCardWidgets` (the coordinator's cards and offers), `InteractionCard`, `CoordinatorComposer`, `CoordinatorMentionPopover`, `CoordinatorWindowUI` | `CoordinatorChatModel`, `ToasttyTranscriptLayout`, `CoordinatorChatPresentation`, `CoordinatorDockPresentation`, `CoordinatorMentionRules`, `ToasttyMessageCardPresentation`, `ToasttyOfferSelections`, `CoordinatorMessageCardHost` |
| Quick entry (Alt+Shift+T) | `QuickEntryWindowFrontend`, `QuickEntryPickerPopover`, `GlobalShortcutPortal` | `QuickEntryController`, `QuickEntryModel`, `QuickEntryPicker`, `DraftAttachments` |
| What's new at a first launch | `WhatsNewDialog` | `CoordinatorStartOffer`, `WhatsNewPresentation`, `QuickEntryShortcutAnswer` |
| Palette rows, menus, New Task from Selection | `TasksWindowFeature.paletteItems`, `LinuxMenus`, `GhosttyTerminalHost` | `TaskBoardStore.currentTask`, `TaskBoardPresentation.detailActions` |
| Workspace page (a card's title; Linux-first) and the right panel's Keep in Workspace pin | `WorkspaceOverviewPage`, `TasksWindowFeature` (`toggleOverview`, `keepButton`) | `WorkspaceOverviewService`, `WorkspaceOverviewStore`, `WorkspaceOverviewModel` (in `linux/Sources/ToasttyAppLogic/WorkspaceOverview`, written to move to `Sources/App`) |

On Linux, opening a workspace or a tab takes you out of the Tasks view. The
tab strip still lets you close a tab while the Tasks view is open. If the
sidebar's **Needs you** filter has no entries, **Show all workspaces** returns
to the unfiltered list. New Workspace also shows that list so you can see the
workspace you just made.

Differences from macOS:

- A project card's title opens the workspace page: an About card with the
  synopsis, Recent and Past Tasks, and its kept Scratchpads. A workspace
  without a synopsis gets one from an agent when its page opens. The card
  shows it building. The command defaults to `claude -p` and can be set with
  `TOASTTY_WORKSPACE_SYNOPSIS_COMMAND` (`off` disables it). The command
  receives the workspace's title and folder, the opening of its README, its
  git remote, and its latest eight tasks with their requests and last
  replies. A failed build is not tried again until Toastty restarts or the
  synopsis is set or cleared.
  `task workspace-choices` includes the synopsis with each workspace's
  title to help agents place new tasks.
  On macOS the title selects the workspace's own tab. Kept Scratchpads,
  synopses, task outcomes and task contexts live in
  `workspace-overview.json`. A finished task offers **Continue as New Task**
  (detail pane, task menus, the page's task rows), which opens New Task
  with the task's context attached. The socket commands
  `workspace.overview`, `workspace.scratchpad.*`, `workspace.synopsis.set`
  and `workspace.task-context.set`/`workspace.task-context` exist only on
  Linux.
- Keys: Show Tasks is Ctrl+Shift+D (Ctrl+Shift+T is New Tab), the dock
  Ctrl+Shift+K, New Task Alt+Shift+T inside Toastty. The quick entry key in
  every app goes through the XDG GlobalShortcuts portal; the desktop asks the
  user before it binds it, and without the portal the key works in Toastty
  only. `QuickEntryShortcut.symbolLabel` reads `Alt+Shift+T` on Linux.
- Quick entry is a normal small window: Wayland gives no floating panel
  over other apps' full-screen windows.
- Task webhook keys are kept in `task-webhook-secrets.json` (mode 0600)
  beside `task-webhooks.json`, not in a keychain
  (`FileTaskWebhookSecretStore`). Another process of the user can read the
  file; GNOME Keyring would not isolate it either.
- Coordinator attachments: Files…, drop and paste (files or an image); no
  Photos picker. A mention shows as its `[title](toastty://task/<id>)` link
  in the field, not as a chip; the chat draws it as a chip.
- A card's Scratchpad shortcut opens the Scratchpad as a tab of the right
  panel of the window's selected workspace and ends focus mode: in the full
  view that is the Coordinator workspace's own panel, and from the dock the
  workspace beside it. macOS shows a preview over the workspace from the
  dock. Automation names: `coordinator.card.<id>.scratchpad.<i>`,
  `.scratchpads-more`, and `coordinator.chat.waiting-cards` for **N cards
  wait for you**, which `coordinator press` clicks.
- A merged task's task space closes at the first check after its agent's
  turn ends (checks run every 30 seconds), not 24 hours later as on macOS (`LinuxAppLogic` passes
  `taskSpaceCleanupHold: 0` to `WorkspaceMergeCoordinator`). The cleanup
  closes the task space's window or workspace even while it is shown, ends
  its agent and terminals, frees their Ghostty surfaces, removes the worktree
  and deletes the branch. **Close Task Space** and `cleanup.taskSpaceClosesAt`
  therefore never appear for a new merge. A 24-hour hold saved by an earlier
  version ends at the next check; a failed cleanup's retries keep their
  1, 5, 15 and 30 minute waits.
- The bucketed sidebar is assembled in `SidebarTasksModel` from the shared
  rules, since macOS builds it inside `SidebarView`. Merged children do not
  fold into a "N/M merged" line yet, and a held finished task space stays in
  its bucket rather than under the Done line.
- Markdown in the transcript comes from swift-markdown through the
  Foundation shim's `AttributedString(markdown:)`, which now gives Apple's
  presentation intents (`PresentationIntent`, `InlinePresentationIntent`).
- Automation runs ask nothing (no What's new), as on macOS.
  `TOASTTY_LINUX_TEST_START_OFFER=1` makes a scripted run ask, and `=0`
  keeps a normal session from asking (the restart tests).

`scripts/linux/e2e-tasks.sh` drives all of it on Broadway: CLI task and
coordinator commands, the Tasks view, the sidebar, the coordinator's chat
over its terminal and in the dock (with a fake Claude transcript), quick
entry, and the What's new question. Screenshots go to
`artifacts/manual/linux-tasks/`.

`scripts/linux/e2e-accessibility.sh` runs an accessibility client against the
coordinator's chat. GTK 4.24 crashes when a client lists its objects after a
label with links is gone, so make such labels with `Gtk.markupLabel`. GTK has
no accessibility on Broadway: the script uses a private headless sway display,
and reports SKIP when sway, the AT-SPI bus launcher or PyGObject is missing.

## Terminal integration (Ghostty)

Every terminal panel in `toastty-linux` is a real Ghostty terminal
(`ToasttyGhosttySurface` from `linux/ghostty`). Code:
`linux/Sources/ToasttyLinux/UI/Terminal/` (inside `ToasttyLinuxUI`, which
depends on the `GhosttyKit` system library from the
`// MARK: terminal-integration` block of `linux/Package.swift`). Binaries
find `libghostty.so` through an absolute rpath to `linux/.deps/ghostty/lib`
and `$ORIGIN/../lib` for an installed layout.

| Piece | File | Notes |
|---|---|---|
| GTK renderer | `App/GtkRendererSelection.swift` | `GDK_DISABLE=vulkan` around `gtk_init` only (restored after, so children never inherit it), like Ghostty's GTK app: GSK Vulkan re-imports every DMA-BUF frame, which on NVIDIA cost ~44% of a core and leaked hundreds of MB per hour; an explicit `GSK_RENDERER` wins. See `linux/ghostty/README.md` |
| One Ghostty app per process | `GhosttyRuntime.swift` | macOS config precedence (`TOASTTY_GHOSTTY_PARSE_CLI_ARGS`, `TOASTTY_GHOSTTY_CONFIG_PATH`, `$XDG_CONFIG_HOME/ghostty/config[.ghostty]`, `~/.config/ghostty/…`, Ghostty defaults), `TOASTTY_DEBUG_LOGIN_SHELL`, config diagnostics to stderr, `font-size` → `setConfiguredTerminalFont`, OSC 7501 enabled, `ghostty_app_set_color_scheme` follows `AdwStyleManager:dark`, app focus = any Toastty window active, panel-frame colors from Ghostty `background`/`foreground`, unfocused-split overlay from `unfocused-split-opacity`/`-fill`, `reload_config` |
| Terminal host | `GhosttyTerminalHost.swift` | `TerminalPanelHosting`; one surface per panel inside a `GtkOverlay` (search bar, unfocused dim, link-hover label), kept alive across re-layouts, tab and workspace switches |
| Surface operations | `GhosttyTerminalSurface.swift` | send text/keys, read viewport/scrollback, binding actions, prompt state (`ghostty_surface_is_at_prompt`), close confirmation (`ghostty_surface_needs_confirm_quit`); API matches app-logic's `LinuxTerminalSurface` |
| App seam | `TerminalRuntimeBridge.swift`, `AppLogicTerminalRuntimeBridge.swift` | see below |
| Find | `TerminalSearchBar.swift` | Ghostty `start_search`/`search:`/`navigate_search`/`end_search` and the `SEARCH_TOTAL`/`SEARCH_SELECTED` actions; "3 of 12" like macOS; needles under 3 characters wait 300 ms |
| Terminal profiles | `TerminalProfileShortcuts.swift` | Core `TerminalProfilesFile` + `ProfileShortcutRegistry` with Ctrl+Alt (split right) / Ctrl+Alt+Shift (split down); reserved keys are reported, not bound; palette entries "Split Right/Down with <profile>"; command IDs `terminal-profile.split-right.<id>` / `split-down.<id>` |
| Automation | `TerminalAutomation.swift` | smoke-script `terminal-*` commands and summary keys (see the file header) |

Behavior:

- **Keyboard.** Toastty shortcuts are matched by the window's capture-phase
  controller before the terminal sees the key, so Ghostty's default Linux
  bindings for the same chords (Ctrl+Shift+T/N/W/O/E/F, Ctrl+±/0, …) never
  fire twice. Keys Ghostty binds that Toastty does not (Ctrl+Alt+arrows
  `goto_split`, Ctrl+Shift+Enter `toggle_split_zoom`, `new_tab`, `goto_tab`,
  `close_window`, user keybinds …) arrive as Ghostty actions and run the
  matching Toastty command after focusing the source panel, like macOS
  `TerminalActionRouter`. Ctrl+Shift+C/V are Ghostty's own bindings;
  Shift+Insert pastes the clipboard (Toastty table). Every key reports local
  input / Ctrl+C / Escape interrupts to the bridge.
- **Font size.** Text-size commands change `AppState`'s per-window points;
  the host applies `set_font_size:<points>` to that window's terminals and
  creates new surfaces at that size.
- **Close.** `panel.close`, the frame's close button and closing a one-panel
  tab go through `PanelHostRegistry.requestClose`; a terminal whose process
  is still running asks first ("Close this terminal?", with the detected
  command from `/proc/<pid>/cmdline`). `exit` or Ctrl+D in the shell closes
  the pane without asking. As on macOS, Enter in the close, close-tab,
  close-workspace and quit prompts picks Close/Quit (Escape cancels).
- **Links.** Ctrl+click a printed `toastty://task/<id>` URL or an OSC 8
  task link to visit the task space or select the task in Tasks when
  its space is closed. This works even when an agent captures the mouse.
  Other `toastty:` URLs are ignored. Ordinary links follow the shared
  terminal routing preferences.
- **Drops.** File lists insert shell-escaped paths
  (`TerminalDropPayloadBuilder`); dropped images without a file are saved as
  PNG under `$XDG_CACHE_HOME/toastty/dropped-images/` and inserted as a path;
  `text/uri-list` strings of file URLs become paths, other text is pasted.
- **Attention.** Bell, OSC 9/777 desktop notifications and OSC 7501
  `done`/`blocked`/`error` in a panel that is not focused mark it unread
  (`recordDesktopNotification`). macOS does not mark bells; this is a Linux
  addition.
- **Focus.** First click into a pane while focus is in another terminal of
  the active window only focuses it (macOS `mouseDown` behavior). Mouse
  back/forward buttons run `navigation.back`/`forward`.
- **Context menu.** Copy, Paste, Select All, Split Right/Down, Find, Clear,
  Close Panel.
- **Keystroke latency.** libghostty patch `0007` stops a keystroke from
  rendering a frame identical to the previous one before the echo arrives
  (termio redrew after every pty write, and `keyCallback` queued a render);
  that frame was painted first and delayed every echoed character by one
  paint. Measure with `TOASTTY_GHOSTTY_LATENCY_TRACE=1` (see
  `linux/ghostty/README.md`).
- `TOASTTY_LINUX_TERMINAL=placeholder` keeps the placeholder host;
  `TOASTTY_LINUX_TERMINAL_DEBUG=1` logs Ghostty actions and bridge events.

### Bridge to the application layer

`TerminalRuntimeBridge` is what the host needs: launch spec (environment,
cwd, initial input, font), surface attach/detach/launch, runtime events
(title, cwd, bell, command finished, child exited, program status, desktop
notification), local input, configured font, link opening, panel close.

- `StandaloneTerminalRuntimeBridge` (default today, `ReducerStoreBinding`):
  applies title/cwd with `updateTerminalPanelMetadata`, sets
  `TOASTTY_PANEL_ID`, `TOASTTY_TERMINAL_PROFILE_ID`, `TOASTTY_LAUNCH_REASON`
  and the profile startup command, marks background attention unread. No
  automation socket or managed agents.
- `AppLogicTerminalRuntimeBridge` (`#if TOASTTY_LINUX_APP_LOGIC`) implements
  the app-logic terminal seam above: `terminalLaunchConfiguration`,
  `attach/detachTerminalSurface` with a `LinuxTerminalSurface` adapter,
  `terminalSurfaceDidLaunch`, `reportTerminalMetadata`,
  `terminalDidReceiveLocalInput`/`InterruptKey`,
  `setGhosttyConfiguredFontPoints`. To switch: make `ToasttyLinuxUI` depend
  on `ToasttyAppLogic`, add `swiftSettings: [.define("TOASTTY_LINUX_APP_LOGIC")]`,
  and call `app.installTerminals { app in AppLogicTerminalRuntimeBridge(logic: logic, store: app.store) }`
  instead of `app.installTerminals()`. It typechecks against the current
  `ToasttyAppLogic`; it has not run end to end yet.
- Still missing from the facade (the adapter falls back to reducer-level
  behavior for these): routing bell / OSC 9 desktop notifications / OSC 7501
  program status / command finished / child exited through
  `TerminalMetadataService` and `SessionRuntimeStore` (session rows, system
  notifications), and `TerminalRuntimeRegistry.openCommandClickLink` for
  local-document/directory link routing. A
  `handleTerminalRuntimeEvent(panelID:event:)` and
  `openTerminalLink(panelID:url:alternate:)` on `LinuxAppLogic` would close
  both gaps.

### Tests

- `linux/Tests/ToasttyLinuxTests/TerminalIntegrationTests.swift`: profile
  commands and accelerator collisions, search labels, standalone bridge
  (launch spec, metadata, unread, links), helpers.
- `linux/Tests/ToasttyLinuxTests/TerminalBroadwayTests.swift`: launches
  `toastty-linux` on a private Broadway display with an isolated HOME and
  bash; types into real shells and reads the screen back, splits, title/cwd
  in state and header, font size, find, Ghostty keybind routing, bell/OSC 9
  unread, close confirmation (answered through the dialog's real buttons,
  `dialog-click`), Ctrl+D and `exit`, profile split + environment, file drop,
  context menu, and quitting through the window's close button.
  Screenshots: `artifacts/manual/linux-terminal/`.
- The gtk-shell `BroadwaySmokeTests` now run with Ghostty terminals.
- `linux/Tests/ToasttyLinuxTests/UnreadBroadwayTests.swift`: the sidebar
  unread dot and session marks follow the user reading, with real senders
  (a managed session driven through the staged CLI, `toastty notify`): a
  background workspace's agent finishing, then selecting it; a
  workspace-scoped notification on screen, then a click in the focused pane
  (`panel-click`); the focused panel's agent finishing while another
  application has focus (`app-focus off`), then switching back, including
  the AppKit activation notifications (`appKitActivations`). Summary keys
  `sidebarUnread`, `unreadCounts`, `sidebarSessions`, `appActive`.
  `BROADWAY_TEST_DISPLAY` picks the display.

## Right panel, desktop integration, Remote Access UI (panels-remote)

Code: `linux/Sources/ToasttyLinux/UI/RightPanel/` (WebKitGTK panels),
`UI/Desktop/` (notifications, dock badge, `LinuxPlatformServices`),
`UI/RemoteAccess/` (Remote Access window and Preferences page),
`linux/Sources/CWebKitGtk` (system module, pkg-config `webkitgtk-6.0`),
`linux/Sources/CWebKitShim` (construct-only `WebKitWebView` properties),
`linux/data/` (desktop file, metainfo, hicolor icons), `scripts/linux/install.sh`, tests in
`linux/Tests/ToasttyLinuxPanelsTests`.

### Web panels (WebKitGTK 6.0)

`WebPanelHost` (installed by `LinuxAppController.installWebPanels()`, called
from `ToasttyLinuxMain`) is both `hosts.rightPanel` and `hosts.web`, so web
panels work in the right panel and in splits/tabs. Each panel ID has one
slot widget that stays its widget across re-parenting; the page itself (the
panel's controller and `WebKitWebView`, with its own web process) is built in
the slot only while it is shown:

- A page is built when its slot is mapped, so the right panel's other tabs
  build theirs when first selected.
- `WebPanelHost.releaseHiddenPages` (run after each state change and each
  task board change) releases the pages of every workspace that is not the
  selected workspace of its window. Showing the workspace builds them again
  from the panel's state. A browser reloads its URL and loses its page
  history; a Scratchpad or a local document reloads from its stored
  document or file. Pages are not cached.
  "Off the screen" is the panel's `unmap`, which libadwaita 1.5 (Ubuntu
  24.04) does not give a hidden side panel, so `LinuxWindowController` unmaps
  it there (`mapRightPanelWhileShown`).
- A page with unsaved work (a local document's draft) is never released.
- Automation can build a hidden panel's page off screen
  (`LinuxBrowserHostMaterializer`, `loadPage(offscreen:)`). That page stays
  while its task runs, so an agent can keep driving it.
- Once a task is done, merged or archived (`isWorkspaceFinished`), every
  page in its workspace is released except the one on screen: hidden
  workspace tabs, the right panel's other tabs, and pages built off screen.
  The page on screen goes when its slot unmaps (`onSlotUnmapped`).
- A page's controller must not be captured strongly by a handler on its
  own web view, or the web view, and its web process, outlive the release.
  The Broadway test `WebPageReleaseBroadwayTests` counts the app's
  `WebKitWebProcess` children to catch this.
- A page whose web process ends while it is shown (a crash, the memory
  limit, or an NVIDIA driver updated without a reboot, which fails every new
  web process with "NVRM: API mismatch") would stay blank. `toastty.log`
  records each end ("A web panel's page process ended", with the reason and
  what the panel did). A Scratchpad or a local document reloads by itself
  once a minute at most; when its new process ends again, or for a browser
  page (a reload could submit a form again), the panel shows a "stopped"
  banner with Reload. `WebProcessRecoveryBroadwayTests` kills the process to
  check both paths.
- The workspace page's Scratchpad preview is released when the page is
  hidden.
- The empty right panel offers, as macOS does, Open local file, New
  scratchpad, Open browser and a "Recently opened" menu. The header's +
  Add menu has the same items and a "Recently Opened" submenu. Both list the
  shared `AppStore` recent items, so a closed Scratchpad reopens with its
  stored document.

macOS still keeps every panel's `WKWebView` until the panel closes (see
`WebPanelRuntimeRegistry.synchronize`); that remains a Mac follow-up.

Renderer and video on NVIDIA (`WebKitRendererSelection.swift`): Ubuntu's
WebKitGTK turns its DMA-BUF (GPU) renderer off when the NVIDIA driver is
loaded, and web views then repaint through Cairo at ~80 ms a frame at 4K.
`WEBKIT_FORCE_DMABUF_RENDERER=1` is set only around the web context's
creation, so frames stay at 16 ms. With that renderer, WebKit's GStreamer GL
video sink draws H.264 and AV1 as a flat green box on NVIDIA, so
while `/sys/module/nvidia` exists `WEBKIT_GST_DISABLE_GL_SINK=1` stays set
for the app's life: the web processes read it, and WebKit launches them at
any time, including for a cross-site navigation. Children inherit it
harmlessly: another WebKit app on NVIDIA runs Ubuntu's unaccelerated
renderer, which never uses the GL sink. An explicit value of either variable,
or `WEBKIT_DISABLE_DMABUF_RENDERER`, wins. `scripts/linux/web-video-check.sh`
checks both in a real window: it plays H.264, VP9 and AV1 clips in a browser
panel and a Scratchpad, reads screenshots for green or frozen tiles, and
measures edit-to-frame and frame interval in a large local document.

- Browser (`BrowserPanelController`): location entry (Ctrl+L), back /
  forward / reload-stop (Ctrl+R, F5), progress bar, find (Ctrl+Shift+F, F3),
  page zoom from `WebPanelState.browserPageZoom` (Ctrl+plus/minus/0 route to
  the focused browser, including in the right panel), title + URL persisted
  through `updateWebPanelMetadata` (restores on relaunch), favicon and
  loading spinner on the right-panel tab, page menu (open in default
  browser, copy link, inspector). Link routing is the macOS
  `BrowserLinkRoutingRules` with Ctrl in Cmd's role: Ctrl/middle click and
  `target=_blank` open a new right-panel browser tab, non-http(s)/toastty
  links leave the browser, `window.open(about:blank)` popups are captured
  offscreen until they navigate. Unsupported MIME responses download to the
  XDG Downloads directory (unique names, toast when done). Cookies/storage
  persist in `$XDG_DATA_HOME/toastty/webkit` (an isolated runtime home uses
  `<runtime>/webkit`; `TOASTTY_LINUX_EPHEMERAL_BROWSER=1` for none).
  Annotation mode (Ctrl+Shift+A, see below). Mouse back/forward buttons
  (8/9) run Toastty's `navigation.back`/`forward` history, like macOS's
  `NavigationMouseInterceptor` (which intercepts them app-wide, browser
  included) and the Linux terminal; a capture-phase `GtkGestureClick` claims
  the press so WebKit never sees it. The page's own history stays on the
  toolbar arrows.
- `toastty://` URI scheme (registered on the default `WebKitWebContext`,
  secure + CORS-enabled) serves the generated bundles from
  `Sources/App/Resources/WebPanels`: `getting-started`, `local-document`,
  `scratchpad` (port of `ToasttyPageSchemeRouter`, traversal-safe, adds
  `application/wasm`). Bundles are found via `TOASTTY_APP_RESOURCES_PATH`,
  `<exe>/../share/toastty/Resources`, or the checkout.
- Getting Started: command `help.getting-started` (palette "Get Started")
  opens/reuses `toastty://getting-started/` in a right-panel browser;
  `toastty://action/<name>` links from that page only run
  `agent.profiles.manage`, `agent.toastty-skills.manage`, `app.shortcuts`.
- Local document (`LocalDocumentPanelController`): ports the macOS native
  side of contract 7: `LocalDocumentEditingSession`, bootstrap delivery on
  `bridgeReady`, `toasttyLocalDocumentPanel` messages (enterEdit, save,
  cancelEdit, draftDidChange, overwriteAfterConflict, copyFullPath,
  openInDefaultApp, renderReady, diagnostics), Ctrl+E / Ctrl+S / Escape,
  find bar (Ctrl+Shift+F) driving the page's search controller, window
  Markdown text scale (Ctrl+plus/minus/0 when a document has focus), light/
  dark from `AdwStyleManager`, GFileMonitor reload (debounced 150 ms; a
  dirty draft becomes an external conflict), close confirmation for dirty
  drafts on the right-panel tab close button, relative links resolved next
  to the document. "Open Local File" (`local-document.open`, `-tab`,
  `-split`) is a `GtkFileDialog` filtered by `LocalDocumentClassifier`;
  opened files go to GTK's recent files.
- Scratchpad (`ScratchpadPanelController`): `toasttyScratchpadPanel`
  bridge, a new `scratchpad.revision` in state reloads; trusted http(s) link
  clicks post to `toasttyScratchpadExternalLink` registered in an isolated
  script world (`toastty-scratchpad-links`) and open a browser tab;
  navigation is limited to the bundle and `about:`. Documents are read from
  `<config>/scratchpad` (the `ScratchpadDocumentStore` files).
  In a focused Scratchpad, Ctrl+plus or Ctrl+= magnifies the whole page,
  Ctrl+minus steps back down, and Ctrl+0 resets to 100%. The browser
  steps from 100% to 300% apply to the live view only. The generated
  iframe keeps its layout and scroll position.

### Browser automation (`toastty browser`)

Linux only: Playwright-like control of a browser panel so agents can load,
inspect and test local web apps (`toastty browser --help`; agent guidance in
the `toastty-capabilities` skill). Playwright itself cannot attach: it drives
Chromium over CDP and its own patched Firefox/WebKit builds, while the panel is
stock WebKitGTK.

- CLI: `linux/Sources/ToasttyCLIKit/BrowserCLICommand.swift` (mirrored into
  `ToasttyCLIKit` via `extraSources`), reached from a `#if os(Linux)` hook at
  the top of `ToasttyCLI.run`. It sends one socket command,
  `browser.automation` (`verb` plus arguments), with the caller terminal's
  `TOASTTY_PANEL_ID` as `callerPanelID` so a bare command targets a browser in
  the agent's own workspace.
- App logic: `linux/Sources/ToasttyAppLogic/WebPanels/LinuxBrowserAutomation.swift`
  resolves the panel like `panel.browser.state` (through a `#if os(Linux)`
  extension of `AppControlExecutor`), creates one for `open` when the
  workspace has none, waits for navigations with
  `BrowserPanelRuntime.navigationGeneration`, and retries page calls that
  report a retryable failure until `--timeout` (default 10s).
- Page library: `LinuxBrowserAutomationScript.swift`, evaluated with
  `webkit_web_view_call_async_javascript_function` in the isolated
  `toastty-automation` script world (shared DOM, separate globals). It builds
  the snapshot (implicit ARIA roles, accessible names, states, refs `eN` kept in
  a `WeakRef` map), resolves locators (ref, CSS, XPath, `text=`, `role=`,
  `label=`, `placeholder=`, `testid=`, `alt=`, `title=`, across open shadow
  roots and same-origin frames), checks actionability (visible, enabled,
  editable, hit target at the element's center), and dispatches synthetic
  pointer/mouse/keyboard/input events. Fills use `execCommand('insertText')`
  with a native value-setter fallback, so React's value tracker sees them.
  WebKit runs some defaults for untrusted key events (Enter submits a form);
  the library emulates Enter/Tab/Backspace/Space defaults only when the
  browser did not react itself. WebKit drops a named world nothing refers to,
  so the browser keeps a no-op user script in it; without that every call
  started a fresh library and refs were lost.
- Frontend: `BrowserAutomationRecorder` (`UI/RightPanel/BrowserAutomationSupport.swift`)
  records console messages and uncaught errors (a main-world document-start
  script posting to the `toasttyConsole` message handler), resource loads
  (`resource-load-started`, then each resource's `finished`/`failed`), and
  answers `script-dialog` by the automation policy once a command touched the
  panel (default accept, logged as `dialog` console entries). Screenshots use
  `webkit_web_view_get_snapshot` (visible region, or full document).
- Panels in unselected workspaces work (off-screen hosts keep their last size);
  a never-shown panel has no viewport, so geometry checks are skipped there.
- Tests: `BrowserAutomationBroadwayTests` (real app on Broadway, real CLI,
  `file://` fixture), `BrowserCLICommandTests` (`linux/Tests/ToasttyCLITests`,
  mirrored into `ToasttyCLITests`), `LinuxBrowserAutomationTests`.

### Browser annotation mode

macOS behavior (`docs/right-panel.md`, "Annotation mode"), ported for the
browser panel. Scratchpad annotation is not ported yet.

- Enter/leave with the pencil button in the browser toolbar (count badge;
  Send and Clear buttons appear while drafts exist outside the mode — while
  annotating the pill carries them, so the toolbar never widens the right
  panel and changes the viewport mid-annotation), **Ctrl+Shift+A** while
  the browser has focus (`browser.annotate.toggle`, panel-scoped so it never
  takes Ghostty's Ctrl+Shift+A from a terminal; palette "Annotate Browser
  Page"; macOS has no shortcut, only the header button), or the palette.
  Escape cancels a drag, then an open comment, then leaves the mode.
- While on: an accent frame, a crosshair cursor, and a floating pill at the
  top of the page ("Annotating" + count, Send to Agent, Clear, Done Esc;
  under 470 px wide it drops the two text labels). A
  `GtkDrawingArea` over the `WebKitWebView` (same `GtkOverlay`) takes all
  pointer input, so the page sees no clicks (the AppKit overlay's hit test);
  wheel/touchpad scrolling still scrolls the page (`window.scrollBy`, about
  40 px per wheel step) and marks follow.
- Click marks a point, drag marks a region. A `GtkPopover` anchored to the
  mark takes the comment (Enter saves, Shift+Enter newline, Esc cancels);
  the page snapshot is taken right after the gesture while the comment is
  typed. Clicking an existing mark opens its comment with Edit / Delete
  (deleting renumbers). An outside click on an open comment commits a
  non-empty comment and drops an empty one (macOS click-away rules; GTK's
  autohide popover consumes that click). macOS lets the comment popover be
  dragged away; GTK popovers cannot be moved.
- Send to Agent lists live managed sessions visible in the browser's
  workspace tab (blocked ones disabled with the reason: awaiting approval,
  error, unavailable). Sending renders one annotated PNG per scroll position
  into `$TMPDIR/toastty-browser-annotations/`, types the macOS payload
  (preamble, screenshot path, page title, URL, viewport, numbered comments)
  into that agent's terminal, submits it, focuses the agent panel, clears
  the drafts and leaves the mode; the outcome shows as an `AdwToast`.
  Navigating to another page (commit, or a same-document URL change) clears
  drafts like macOS.

Code: the shared files `BrowserAnnotationModel.swift`,
`BrowserAnnotationDisplayGeometry.swift`, `WebPanelAnnotationSession.swift`,
`BrowserAnnotationPayloadBuilder.swift`, `BrowserAnnotationSendFlow.swift`,
`BrowserPanelScreenshotWriter.swift`, `ScratchpadAgentBindCandidates.swift`
compile into `ToasttyAppLogic`; the Linux `BrowserPanelRuntime` conforms to
`WebPanelAnnotationRuntime` (`LinuxWebPanelRuntimes.swift`; the host adds
`pageZoom`, `viewportSize`, `pageScrollOffset()`).
`linux/Sources/ToasttyAppLogic/WebPanels/LinuxWebPanelAnnotation.swift` holds
`LinuxWebPanelAnnotationController` (the AppKit overlay's state machine:
gestures, pending draft and capture, popover purposes and click-away rules,
hover, scroll tracking) and a stand-in `BrowserAnnotatedScreenshotRenderer`
that calls the renderer the frontend installs
(`LinuxAppLogic.installAnnotationScreenshotRenderer`). The facade
(`LinuxAppLogic+BrowserAnnotations.swift`) adds
`browserAnnotationController(panelID:)`, `browserDidCommitNavigation`,
`browserDidObserveURL`, and the `WorkspaceView` send closures (candidates,
send gate, `terminalRuntimeRegistry.sendText(submit: true)` + focus). GTK:
`UI/RightPanel/BrowserAnnotationOverlay.swift` (overlay, pill, toolbar
buttons, popovers, clear confirmation), `BrowserAnnotationPainter.swift`
(cairo + Pango marks shared by the overlay and the screenshot renderer, so
sent PNGs match the overlay), `BrowserAnnotationAutomation.swift`.

Tests: the shared `Tests/App/BrowserAnnotationModelTests.swift` (19 XCTest
cases) run on Linux; `linux/Tests/ToasttyAppLogicTests/LinuxBrowserAnnotationTests.swift`
covers the controller (click/drag, click-away, detail edit/delete and
renumbering, Escape ladder, scroll tracking, page-change clearing, capture
failure, send success/blocked/failed/no renderer) with a fake host, plus the
facade end to end (session candidate → payload typed into a recording
terminal surface → agent panel focused);
`linux/Tests/ToasttyLinuxPanelsTests/BrowserAnnotationTests.swift` checks the
cairo renderer's pixels and scale, the mouse-button mapping and the
shortcut scope, and runs a Broadway session (bash terminal registers a
managed session and runs `cat > handoff.txt`; the browser annotates a point
and a region through the popover, opens a detail popover, and sends; the
test reads the handoff file, the annotated PNG and a mark pixel).
Screenshots: `artifacts/manual/linux-annotation/`.

Entry points for other workstreams:

- `app.webPanelHost?.openURL(url, windowID:)`: open a link the Toastty way
  (web → right-panel browser tab, supported local file → local-document
  panel, else the desktop handler). Terminal link clicks should call this
  when the app-logic `AppURLRouter` is not used.
  `openURLInRightPanelBrowser(_:workspaceID:)` forces a browser tab;
  `openLocalDocument(path:windowID:placement:)` opens a document.
- `webPanelHost.attach(logic:)` (`#if TOASTTY_LINUX_APP_LOGIC`): registers the
  live panels as `LinuxBrowserPanelHost` / `LinuxLocalDocumentPanelHost` /
  `LinuxScratchpadPanelHost`, routes browser metadata and secondary opens
  through `LinuxAppLogic` (AppURLRouter). Call after constructing the logic.
- `GtkPlatformServices(app:)` (`#if TOASTTY_LINUX_APP_LOGIC`): the
  `LinuxPlatformServices` implementation (AdwAlertDialog alerts incl. a
  blocking `runModal`, launchers, GDK clipboard, window/screen snapshots,
  GNotification notifications whose click routes through
  `LinuxPlatform.handleNotificationActivation`, Ubuntu Dock badge). Pass it as
  `LinuxAppLogic.Options.platformServices`.
- `app.installRemoteAccessUI(logic:)` (`#if TOASTTY_LINUX_APP_LOGIC`):
  `app.remote-access.open` opens the Remote Access window; Preferences gets
  the real Remote Access page (`PreferencesDialog.remoteAccessPage`).

Automation (`TOASTTY_LINUX_SMOKE_SCRIPT`) gains `browser-open`, `doc-open`,
`scratchpad-open`, `web-wait ready|text …`, `web-eval`, `web-expect <js> =>
<json>`, `web-command`, `web-snapshot`, `doc-search`, `file-write`, and
summary keys `webKind`, `webURI`, `webTitle`, `webBridgeReady`, `webEditing`,
`webDirty`, `webSearchMatches`, `webZoom` (see `WebPanelAutomation.swift`),
and for annotation mode `annotate-mode on|off`, `annotate-click x y`,
`annotate-drag x1 y1 x2 y2` (through the overlay's gesture handlers),
`annotate-comment <text>` / `annotate-save` (the popover's real text view and
button), `annotate-escape`, `annotate-wait`, `annotate-send first|<session>`,
`annotate-copy-screenshot`, `annotate-popover-screenshot` (window
screenshots do not include popovers), `annotate-expect-pixel x y r g b`,
`annotate-expect-payload <text>`, with summary keys `annotationMode`,
`annotationDrafts`, `annotationComments`, `annotationPopover`,
`annotationModeBar`, `annotationNotice`, `annotationSentTo`,
`annotationSentScreenshots`, `annotationCandidates`
(`BrowserAnnotationAutomation.swift`).
Script lines cannot contain `#` (comment character).

Note: GLib's main loop does not drain the libdispatch main queue, so panel
code hops back to the main thread with `MainLoop.dispatch` (g_idle_add), not
`Task { @MainActor }` / `DispatchQueue.main`.

### Desktop integration

- `DesktopNotifications`: `GNotification` via `g_application_send_notification`
  with default action and a "Show" button targeting
  `app.notification-activate` (identifier + userInfo JSON).
  `NotificationRoute.actions(userInfo:state:)` focuses the notification's
  workspace/panel when app-logic routing is not attached. GNOME shows
  notifications only for apps with an installed desktop file.
- `LauncherBadge`: `com.canonical.Unity.LauncherEntry.Update` on the session
  bus for `application://com.GiantThings.toastty.desktop` (`count`,
  `count-visible`), shown by the Ubuntu Dock.
- `scripts/linux/install.sh [--prefix ~/.local] [--debug] [--no-build]
  [--build-dir DIR] [--uninstall] [--dry-run]`: installs under
  `PREFIX/lib/toastty/{bin,lib,share}` (Ghostty libs + the Swift runtime in
  `lib`, the Swift crash backtracer and `toastty-crash-backtrace` in
  `libexec/swift/linux` so crashes save a backtrace (see Runtime paths), `Resources` incl. WebPanels, the Toastty agent skills as
  `ToasttyAgentPluginBundle/{.agents/plugins/marketplace.json,plugins/toastty}`
  laid out as on macOS, Ghostty
  `share/{ghostty,terminfo}`),
  symlinks `PREFIX/bin/{toastty-linux,toastty}`, installs the desktop file
  (absolute Exec), metainfo and hicolor icons, and refreshes the desktop
  database / icon cache. No root needed. `--destdir DIR` stages the same
  layout under `DIR/PREFIX` for packaging, with the desktop entry still
  pointing at `PREFIX`.
- `scripts/linux/package.sh --version X.Y.Z [--build-number N] [--format
  deb|appimage|snap|flatpak]`: release packages in
  `artifacts/release/linux/<version>-<build>/`. The `.deb`, AppImage and
  snap wrap the `--destdir` stage; the Flatpak builds from source inside the
  GNOME SDK. It writes
  `lib/toastty/share/toastty/version`, which the About dialog shows. The
  default formats are `deb` and `appimage`; `scripts/linux/fetch-appimagetool.sh`
  installs the pinned, checksum-verified appimagetool.
- WebKit runs each page's web process in a `bwrap` sandbox, which needs an
  unprivileged user namespace. Ubuntu 24.04's AppArmor refuses those to
  programs without a profile, and WebKit then aborts the app. The `.deb`
  installs a profile that allows it, `/etc/apparmor.d/toastty`
  (`linux/packaging/deb/`), as Ubuntu does for its own apps with a web view.
  The AppImage and `install.sh` cannot install one, so `WebSandbox` tries the
  sandbox before the first page. While it fails, web panels show
  `WebSandboxNotice` with the command that allows it, and Try Again. Toastty
  never turns the sandbox off. `WebSandboxTests` covers both.
- `scripts/linux/test-package.sh`: launches the built `.deb` and AppImage on
  Broadway (or `--real-window`), runs a terminal command, opens a web panel,
  starts Claude Code and Codex with a one-word prompt, and writes screenshots,
  transcripts and `report.md` under `artifacts/package-tests/`. `scripts/linux/check.sh` runs
  it with `--agents none`.
- `scripts/release/publish-linux-release.sh`: attaches the packages to the
  `v<version>` GitHub Release after the macOS publish created it.

- App icon: `scripts/linux/render-app-icon.py` renders `linux/data/icons/hicolor`
  (scalable SVG + 16–512 PNGs) from macOS's
  `Assets.xcassets/AppIcon.appiconset/terminal-toast-1024.svg`. macOS clips
  that full-bleed artwork to its icon shape; GNOME does not, so the script
  clips it to GNOME's square app-icon shape (768px rounded square, radius
  128, on the 1024 canvas) with transparent surroundings. Rerun it when the
  macOS icon changes; `--check` (run by `e2e-app-logic.sh`) fails when the
  SVG is stale. `AppIcon.install()` (startup) adds `linux/data/icons` (checkout)
  or `<prefix>/lib/toastty/share/icons` (install) to the icon theme and sets
  it as the default window icon; the About dialog uses it. GNOME's dock and
  Alt+Tab icon on Wayland come from the installed desktop file, matched by
  the application ID.

### Remote Access UI

`RemoteAccessDialog` mirrors `RemoteAccessSettingsView` on
`LinuxAppLogic.remoteAccessStatus`: enable switch, status row (indicator,
title, detail), connected clients and port, tailnet origin entry, "Set Up
Tailscale Serve" retry, pairing (QR from `remoteAccessPairingQRCodePNG` in a
`GtkPicture`, selectable fallback code, expiry countdown, copy / cancel),
paired devices with Revoke and Revoke All, and a push relay row
(`isPushRelayConfigured`). It polls the status every 500 ms while open and
rebuilds only on change; `RemoteAccessDialog.current` holds the open dialog
strongly so the poll keeps running.

Scripted runs (`TOASTTY_LINUX_SMOKE_SCRIPT`) can drive pairing without the
real tailnet: `TOASTTY_LINUX_FAKE_TAILNET_ORIGIN` replaces the Tailscale
Serve step with that origin (`LinuxAppLogic.Options.simulateTailnet`) and
`TOASTTY_LINUX_FAKE_TAILNET_PORT` picks the gateway port. Script commands
`remote-access enable|pair`, and through the open window's widgets
`remote-access switch on|off` and `remote-access origin <origin>`; summary
keys `remoteAccess`, `remotePairing`, `remoteQRCode`, `remoteEnabled`,
`remoteOrigin`. `scripts/linux/e2e-app-logic.sh` runs this path;
`RemoteAccessPersistenceTests` (panels tests) checks that the enable switch
and tailnet origin survive a window-close / Quit restart.
`PreferencesPersistenceTests` does the same for the Preferences dialog
(script command `preferences style|ask-before-quitting|shortcut-hints|font-size <value>`
on the open dialog; summary keys `prefStyle`, `appliedStyle`,
`prefAskBeforeQuitting`, `sharedAskBeforeQuitting`, `prefShortcutHints`,
`prefTabBarAutohide`, `defaultFontSize`, and `prefsDialog*` for the rows).
Both use `RestartTestHarness` (non-automation launches sharing one isolated
home on a private Broadway display).

### gtk-shell files edited by panels-remote

`Panels/PanelHosting.swift` (`RightPanelContentHosting` tab decorations and
close confirmation, `WindowCommandHandling`, `PanelHostRegistry.windowCommandHandlers`),
`Window/RightPanelController.swift` (decorations, close confirmation),
`Window/TabViewSync.swift` (`TabItem.decoration`, `adw_tab_page_set_loading/icon`),
`Window/LinuxWindowController.swift` (window command handlers run first),
`Commands/CommandRouter.swift` (panel commands and text size target the
focused right-panel tab; local documents use Markdown text scale),
`Commands/LinuxCommandTable.swift` (`help.getting-started`),
`Debug/AutomationScript.swift` (`extensionCommands`, `summaryContributors`),
`App/ToasttyLinuxMain.swift` (`app.installWebPanels()`),
`Dialogs/PreferencesDialog.swift` (`remoteAccessPage` provider),
`linux/Package.swift` (`CWebKitGtk`/`CWebKitShim` deps of `ToasttyLinuxUI`,
the `panels-remote` block). No shared macOS sources were changed.

## Shared files with Linux guards

macOS cannot be built from Linux hosts. Each file below has `#if os(Linux)`
code (macOS branches unchanged); run a macOS build
(`./scripts/automation/check.sh`) before merging.

| File | Reason |
|---|---|
| `Sources/Core/Runtime/ToasttyRuntimePaths.swift` | XDG state dir for the user-home log; `$XDG_RUNTIME_DIR` socket base (`socketBaseDirectoryPath`, `linuxXDGRuntimeDirectoryPath`), then `$TMPDIR`, then `~/.toastty/run` instead of `/tmp` |
| `Sources/Core/Automation/AutomationSocketLocator.swift` | `socketDirectoryURL` uses `$XDG_RUNTIME_DIR/toastty`, otherwise `socketBaseDirectoryPath`; made `public` for the CLI probe and tests |
| `Sources/App/Automation/AutomationSocketServer.swift` | The GTK launcher still uses the per-process fallback for an occupied default socket. Linux does not use the Darwin listener PID lookup for the Mac state-folder lock. |
| `Sources/Core/Automation/AutomationSocketDirectory.swift` (new; used by `AutomationSocketLocator`, `AutomationSocketServer` and `ToasttySocketClient`) | (unguarded, applies to macOS too) the server never binds in another user's socket directory; clients ignore discovery data in a directory that is not theirs or that others can write to, and refuse sockets owned by another user. Linux needed it because the socket directory could fall back to the shared `/tmp`. New file: `tuist generate` on macOS |
| `Sources/CLIKit/DiagnosticsSocketProbe.swift` | socket directory comes from `AutomationSocketLocator` on Linux |
| `Sources/Core/RemoteAccess/RemotePreviewFileReader.swift` | no `/private` aliases for `/tmp`, `/var`, `/etc`; descriptor path via `/proc/self/fd` instead of `F_GETPATH` |
| `Sources/App/FileItemMetadata.swift` | Linux uses `lstat` to read metadata without resolving owner and group names through NSS. Like Foundation, it inspects the link itself and uses inode change time for the creation date. |
| `Sources/App/RemoteAccess/RemotePanelMetadataCache.swift` | walk Linux's actual `/tmp`, `/var`, and `/etc` directories without following symlinks; only macOS expands its system aliases |
| `Sources/Core/RemoteAccess/RemoteCoordinatorAttachmentImageReader.swift` | no ImageIO on Linux: `image(atRecordedPath:…)` throws `unsupported`, so a device shows coordinator-chat image attachments without a thumbnail; `encodedImage` is macOS-only |
| `Sources/App/Tasks/TaskCommandRunner.swift` | Glibc spawn types are structs; `posix_spawn_file_actions_addchdir_np` and `addclosefrom_np(3)` stand in for `addchdir` and `POSIX_SPAWN_CLOEXEC_DEFAULT`; signal sets come from `sigfillset`/`sigemptyset` |
| `Sources/App/Tasks/TaskActions.swift` | the archive alert's two checkboxes go to the Linux alert's `accessoryCheckboxes` (drawn in the `AdwAlertDialog`'s extra child) instead of an `NSStackView` accessory |
| `Sources/App/ModalDialogQueue.swift` | GTK pumps the queued run-loop blocks without AppKit's `modalWindow` check. The headless libdispatch test runner schedules the blocks on its main actor instead. |
| `Sources/App/Tasks/TaskBoard.swift`, `TaskCoordinator+Merge.swift`, `Sources/App/AppControl/AppControlExecutor+Tasks.swift` | Linux requires an agent waiting at its prompt for Mark Done, including on the CLI and after completion confirmation. Apply the same rule to the Mac task UI and its close-task-space confirmation when that work is implemented. |
| `Sources/Core/Tasks/QuickEntryShortcut.swift` | `symbolLabel` reads `Alt+Shift+T` on Linux (GTK's form; Command is Super) |
| `Sources/App/Tasks/QuickEntry/QuickEntryController.swift` | no `willTerminate` observer on Linux: `LinuxTaskStack.prepareForTermination` calls `handleTermination()` from the shutdown (a `queue: .main` observer deadlocked the shutdown under Swift Testing, see Known issues) |
| `Sources/ConversationUI/ToasttyMarkdownChunking.swift` | the parsed-text cache has its own key type on Linux: Foundation there can give equal `NSString`s different hashes, and `NSCache` then ends the process. Both Tuist graphs build this file |
| `Sources/App/Tasks/QuickEntry/QuickEntryModel.swift` | `QuickEntryKeyLabels`: the picker keys read Ctrl+1/Ctrl+2/Ctrl+→ on Linux; the two `NSPasteboard` methods are macOS-only (GTK reads its clipboard and drops itself) |
| `Sources/App/Coordinator/CoordinatorComposerDelivery.swift` (new, from `CoordinatorComposerView.swift`) | the send button's help names Ctrl+Return on Linux |
| `Sources/App/Tasks/TaskWebhookApprovalPresentation.swift` (new) | the sheet names Toastty's key file and "this computer" on Linux, the Keychain and "this Mac" on macOS |
| `Sources/App/Coordinator/WhatsNewPresentation.swift` (new, from `WhatsNewSheet.swift`) | three lines name the Linux menu and file manager |
| View/logic splits for the tasks UI (no behaviour change; new files: `tuist generate` on macOS) | `QuickEntryController.swift` (shared core) + `QuickEntryController+Mac.swift` (panels, Carbon hot key, focus handoff, toast) through a per-platform `QuickEntryPresentation`; `QuickEntryShortcutAnswer.swift` (from `QuickEntryHotKey.swift`); `DraftAttachments.swift` + `DraftAttachments+Mac.swift` (pasteboard, promised files, Photos, ImageIO previews, open panel, `AttachmentDropTarget`); `CoordinatorChatModel.swift` + `CoordinatorChatModel+Mac.swift` (composer text views, drop targets, Files…, keyboard) through a per-platform `CoordinatorChatPlatform`; `TaskStageMarkKind.swift` (the mark `TaskStageMark` draws); `TaskSetupCardPresentation.swift`; `CoordinatorChatPresentation.swift` (notices, introduction, placeholder, `CoordinatorChatLinks`); `SidebarCoordinatorPresentation.swift` (from `SidebarCoordinatorRow.swift`; `iconStatus` stays); in `Sources/ConversationUI`: `ToasttyInteractionAnswerState`, `ToasttyNewMessagesMarker`, `ToasttyTurnPresentation` (fold states, working line and indicator, the work strip's summary), `ToasttyToolCall`, `ToasttyMarkdownSegment`, `ConversationHostModels`, `ToasttyAttachedImage`, `ToasttyTranscriptDisplayItem`, `ToasttyTranscriptLayout` (display items, now called by `ToasttyTranscriptView`), `ToasttyTranscriptLabels`. ConversationUI is in both Tuist graphs: build iOS too |
| `Tests/App/GettingStartedPageDriftTests.swift`, `Tests/Core/QuickEntryShortcutTests.swift` | the page names the macOS key, so its assertion is macOS-only; the label tests expect each platform's form |
| `Tests/Core/RemoteAccess/ClaudeStreamSessionTests.swift` | the orphan-guard fixture resets the child's SIGTERM mask and disposition before exercising graceful termination and escalation |
| `Sources/App/Coordinator/ClaudeConfigTrustEdit.swift` | the check of the edited `~/.claude.json` compares the parsed objects itself on Linux, matching keys by Unicode scalars: corelibs `NSDictionary` finds a non-ASCII `NSString` key only for some hash seeds (a folder path with `é` failed about one run in three); `isBoolean` reads `objCType` (no `CFGetTypeID`) |
| `Sources/App/Coordinator/ClaudeFolderTrust.swift` | (mirror `textRewrites`) Linux `stat` has no birth time: the lock directory's identity uses `st_ctim` with its inode |
| `Sources/App/HoverTipModels.swift`, `CoordinatorDockPresentation.swift`, `SidebarStatusSections.swift`, `Tasks/TasksViewSections.swift`, `Tasks/TaskContextMenuItems.swift`, `Tasks/TaskMarks.swift` | (unguarded moves, no behaviour change) logic split from SwiftUI view files so Linux compiles it without the views: the hover tip models (`StatusDotColorKind.color` stays in `HoverTipPresenter.swift`), `CoordinatorDockPresentation` (from `CoordinatorDock.swift`; `toggleIconStatus` stays), `SidebarStatusSections`/`SidebarRecentToShip`/`TaskAge` (from `SidebarStatusSegment.swift`; `toShipLabel` stays), `TasksViewSections` (from `TasksView.swift`); the views `TaskContextMenuItems` (from `TaskActions.swift`) and the task glyphs and marks (from `TaskBoardPresentation.swift`) moved out instead. New files: `tuist generate` on macOS |
| `Sources/App/Tasks/PullRequestStateCache.swift` | stores its `objectWillChange` on Linux: OpenCombine's default for an `ObservableObject` without `@Published` properties returns a new publisher on each read, so the cache's own `objectWillChange.send()` reached no subscriber |
| `Sources/RemoteProtocol/AgentPasteText.swift` | (unguarded, same result on macOS) splits a paste into lines on the newline scalar: corelibs `components(separatedBy: "\n")` keeps `\r\n` text in one line, since Swift reads CRLF as one character |
| `Sources/App/Tasks/TaskWebhookSecretStore.swift`, `TaskWebhookService.swift` | no Keychain (`Security`) on Linux: `KeychainTaskWebhookSecretStore` and `TaskWebhookService.init(runtimePaths:)` are macOS-only; Linux uses `FileTaskWebhookSecretStore` |
| `Sources/App/AppControl/AppControlCatalog.swift`, `Sources/App/AppControl/AppControlExecutor.swift` | the workspace page's commands (`workspace.overview`, `workspace.scratchpad.keep/list/open/export/delete`, `workspace.synopsis.set`, `workspace.task-context.set`, `workspace.task-context`) are listed and dispatched only on Linux, to the handlers in `linux/Sources/ToasttyAppLogic/WorkspaceOverview/`; internal doors at the end of the executor reach its file-private argument helpers |
| `Sources/App/Tasks/TaskBoardPresentation.swift`, `TaskActions.swift`, `TaskBoard.swift`, `RemoteAccess/RemoteTaskBoardProjection.swift`, `Tests/App/TaskLifecyclePresentationTests.swift` | Continue as New Task (Linux-first): the `MenuItem.continueAsNewTask` case, `canContinueAsNewTask`, and `TaskBoardStore.continueAsNewTask` (set by `LinuxAppLogic`) are Linux-only; the iPhone projection leaves the item out; the menu test expects it on Linux. Also unguarded, unused on macOS: `QuickEntryPrefill.continuation`, `QuickEntryContinuation`, `QuickEntryModel.continuesTaskTitle` and `QuickEntryController.presentContinuation`. `ownOrVisibleTask` in `AppControlExecutor+Tasks.swift` is no longer `private`, for `workspace.task-context*` |
| The coordinator's cards (`Sources/ConversationUI/ToasttyMessageCardModels.swift`, `ToasttyQuestionCardModels.swift`, `Sources/App/Coordinator/CoordinatorMessageCardHost+Records.swift`) | logic split from SwiftUI view files so the Linux chat draws `toastty-cards` blocks: what each card shows (`ToasttyMessageCardPresentation` and its review, stopped, released, note, closed and question cards), `ToasttyMessageCardTone` (its colors as components; the SwiftUI `Color`s stay in `ToasttyMessageCards.swift`), `ToasttyMessageCardShortcutList`, `ToasttyMessageCardTextFold` (the fold rule that `ToasttyMessageCardText` used to hold), `ToasttyOfferCards`/`ToasttyOfferActions` (into `ToasttyOfferModels.swift`), and the card host's records and checks (`summaries`, `showTerminal`, `answer`, `actionCheck`, `refusalTitle`; the Mac's `cards` and `run` stay in `CoordinatorMessageCardHost.swift`). `ToasttyMessageCards.lastCardGroup` reads the parser's cached blocks, whose kinds the SwiftUI styling never changes. Guards: GTK keeps the waiting-card count and a jump to the oldest loaded card, while macOS shows the conversation-wide waiting rows. A stopped card's Show Terminal is `#if os(macOS) \|\| os(Linux)` (the phone keeps its hint); `Tests/ConversationUI/ToasttyMessageCardsTests.swift` skips its spoken-label test on Linux (`ToasttyOfferGroupView` is a SwiftUI view) and expects Show Terminal on Linux as on the Mac. New files: `tuist generate` on macOS; ConversationUI is in both Tuist graphs: build iOS too |
| `Sources/Core/RemoteAccess/RemoteMessageAttachmentStore.swift` | `discard` compares paths: corelibs URL equality is trailing-slash sensitive |
| `Sources/Core/Diagnostics/DiagnosticsChecks.swift` | parent PID from `/proc/<pid>/stat` instead of `proc_pidinfo` |
| `Sources/Core/Diagnostics/DiagnosticsCollector.swift` | hardware model from DMI/device tree instead of `sysctlbyname("hw.model")` |
| `Tests/Core/ToasttyLogConfigurationTests.swift` | Linux default log path expectation |
| `Tests/Core/ToasttyRuntimePathsTests.swift` | Linux default log path expectation; Linux-only XDG path test |
| `Tests/Core/ManagedAgentPathResolverTests.swift` | (unguarded, platform-neutral) expectation accounts for merged-/usr systems where `/bin` -> `/usr/bin` |
| `Sources/App/Terminal/TerminalRuntimeRegistry.swift` | `#elseif os(Linux)` prompt state and close confirmation read the Linux surface; `#if TOASTTY_HAS_GHOSTTY_KIT \|\| os(Linux)` exposes `workspaceID(containing:)` and the launch-configuration / restored-launch logic (`surfaceLaunchConfiguration`, `markInitialSurfaceLaunchCompleted`) without GhosttyKit; a restored agent's resume command never asks for keyboard focus on Linux. Unguarded, called only on Linux: `prepareRestoredManagedLaunches` (see Startup order) |
| `Sources/Core/Sessions/ManagedAgentBasePathResolver.swift`, `Tests/Core/ManagedAgentBasePathResolverTests.swift` | the login-shell `PATH` probe runs with `posix_spawn` in its own session on Linux (Glibc's `POSIX_SPAWN_SETSID`), and its timeout kills the shell's process group; three tests cover it |
| `Sources/App/Agents/ManagedAgentLaunchPlanner.swift`, `AgentLaunchService.swift`, `CodexManagedLaunchSkillsResolver.swift` | (unguarded, called only by `prepareRestoredManagedLaunches`) `sharingRestoredSkillsPreparation` lets the restored agents share one check of Toastty's skills on disk |
| `Sources/App/Tasks/TaskBoard.swift` | (unguarded, applies to macOS too) a terminal's title or folder report no longer syncs the task records, which do not hold either |
| `Sources/App/Terminal/Runtime/TerminalMetadataService.swift` | compiled on Linux (`#if TOASTTY_HAS_GHOSTTY_KIT \|\| os(Linux)`); a Linux-only `handleDesktopNotification(title:body:workspaceID:panelID:state:)` entry routes notifications by panel instead of Ghostty surface handle |
| `Sources/App/Terminal/GhosttyRuntimeAction.swift` | mechanical split of the `GhosttyRuntimeAction` value type out of `GhosttyRuntimeManager.swift`, compiled for `TOASTTY_HAS_GHOSTTY_KIT \|\| os(Linux)` |
| `Sources/App/Persistence/WorkspaceLayoutPersistence.swift` | no `#selector` on Linux: the display-change observer uses a block observer (no target queue, see `SystemNotificationSender.swift`) |
| `Sources/App/Notifications/SystemNotificationSender.swift` | the notification-guidance `didBecomeActive` observer has no target queue on Linux: corelibs `NotificationCenter` enqueues a queue-targeted observer and waits for it, which deadlocks a main-actor poster that is not `OperationQueue.current` (Swift Testing's main actor under `dispatchMain`); the handler already hops to the main actor |
| `Sources/App/RemoteAccess/TailscaleTailnetOriginDetector.swift` | Linux `tailscale` CLI locations |
| `Sources/App/Preferences/ToasttyAppDefaults.swift` | the app defaults are a `LinuxWriteThroughUserDefaults` that calls `synchronize()` after every `set`/`removeObject`: corelibs only writes the plist on `synchronize()`, so every preference was lost on restart |
| `Sources/App/Routing/LocalFileLinkResolver.swift` | `isPackageDirectory` is false on Linux (corelibs reports any directory with an extension as a package) |
| Mechanical splits (no behavior change; new files need `tuist generate` on macOS) | `TerminalAutomationInputDelivery.swift` (from `TerminalSurfaceController.swift`), `WebPanels/BrowserPanelModels.swift`, `LocalDocumentPanelModels.swift`, `ScratchpadPanelModels.swift` (from the three WebKit runtimes), `HoverTipModels.swift` (from `HoverTipPresenter.swift`; the SwiftUI `color` mapping stays there as an extension), `Agents/ToasttySkillsManagementModels.swift` (from `ToasttySkillsManagementSheet.swift`), `DiagnosticsSkillHandoffGenerator.swift` (from `DiagnosticsPresenter.swift`), `RemoteAccess/RemoteAccessConnectionStatusPresentation.swift` (from `RemoteAccessSettingsView.swift`), `WebPanels/BrowserAnnotationPayloadBuilder.swift` (`BrowserAnnotationRenderedSection`, `BrowserAnnotationPayloadBuilder`, `BrowserAnnotationScreenshotWriter` from `BrowserAnnotatedScreenshotRenderer.swift`), `WebPanels/BrowserAnnotationSendFlow.swift` (`BrowserAnnotationSendAvailability`, `BrowserAnnotationSendGate`, `BrowserAnnotationCopy`, `BrowserAnnotationSendFlow` from `BrowserAnnotationModeToolbar.swift`), `WebPanels/ScratchpadAgentBindCandidates.swift` (`ScratchpadAgentBindCandidate` + `ScratchpadAgentBindCandidateBuilder` from `WorkspaceView.swift`; adds `import RemoteProtocol` for `AgentKind`), `Tests/App/BrowserAnnotationModelTests.swift` (send gate, draft state, display geometry, coordinate mapper, annotation session, payload builder test classes from `BrowserAnnotationTests.swift`; `BrowserAnnotationTestImage` stays there on macOS, Linux defines its own) |
| `Tests/App/CodexManagedLaunchIntegrationResolverTests.swift`, `CodexPluginCLIClientTests.swift`, `AgentShimExecutableTests.swift` | (unguarded, platform-neutral) merged-/usr PATH expectations |
| `Tests/App/ProfileShellIntegrationInstallerTests.swift` | (unguarded) skips shell tests whose shell is not installed (`/bin/zsh` is absent on stock Ubuntu) |
| `Tests/App/WorkspaceMergeEndToEndTests.swift` | Linux CLI path next to the test runner; the pull-request script comes from the resolved app resources (the test runner has no bundle resources) |
| `Sources/App/Agents/ToasttyAgentPluginBundle.swift` | `bundleRootURL(bundle:)` (macOS value unchanged: `<resources>/ToasttyAgentPluginBundle`) backs `bundledPluginURL`; on Linux, for `Bundle.main`, `linuxBundleRootURL` looks in `TOASTTY_APP_RESOURCES_PATH` (install) and then the checkout root (same layout) |
| `Sources/App/Agents/ManagedAgentHelperInstaller.swift` | staging the CLI and agent shim into a runtime home also links the `lib*.so*` files beside the source executables: an installed helper finds the Swift runtime only through `$ORIGIN` |
| `Tests/App/TerminalRuntimeRegistryManagedAgentResumeTests.swift` | the tests that send Ghostty runtime actions, and the one for a queued pane that moves ahead on selection, are macOS-only |
| `Tests/App/ManagedAgentResumeResolverTests.swift` | (unguarded, platform-neutral) the transcript-path assertion compares symlink-resolved paths (`/var` vs `/private/var` on macOS) |
| `Sources/App/Agents/CodexSkillsManager.swift` | (unguarded, same path on macOS) the default marketplace source is `ToasttyAgentPluginBundle.bundleRootURL()` instead of a restated `Bundle.main.resourceURL` path |
| `Sources/CLIKit/ToasttyCLI.swift` | `#if os(Linux)` hook at the top of `run` hands `toastty browser …` to `BrowserCLICommand` |
| `Sources/App/Automation/AutomationCommandExecutor.swift` | `#if os(Linux)` `browser.automation` command case runs `LinuxBrowserAutomation` |
| `Sources/App/AppControl/AppControlExecutor.swift` | `#if os(Linux)` extension at the end exposes browser target/workspace resolution, placement parsing and the `panel.browser.state` snapshot (file-private there) to `LinuxBrowserAutomation` |
| `Sources/App/WebPanels/WebPanelRuntimeRegistry.swift` | macOS reconciles `WKWebView` lifetime with workspace visibility and task completion. Linux keeps runtime bookkeeping until the panel closes because its GTK frontend releases hidden WebKit pages independently. |
| `plugins/toastty/skills/toastty-capabilities/SKILL.md` | (text, ships on macOS too) "Testing A Web App In A Browser Panel (Linux)" section for `toastty browser` |
| `Sources/App/Agents/BundledResourceCopier.swift` (new; used by `ClaudeSkillsBundleManager.swift` and `CodexSkillsManager.swift` to stage the bundled agent plugin) | on Linux, copies a directory tree without keeping ownership: corelibs `copyItem` calls `fchown` on each copied directory, which fails with `EPERM` for the root-owned resources of an AppImage or an installed `.deb`, so Claude and Codex launched without Toastty's skills. macOS still calls `copyItem`. New file: `tuist generate` on macOS |
| `Sources/App/Agents/CodexDaemonOptOutProbe.swift` (new), `AgentLaunchInstrumentation.swift`, `CodexManagedLaunchSkillsResolver.swift`, `ManagedAgentLaunchPlanner.swift` | (unguarded, applies to macOS too) managed Codex launches pass `--no-daemon` when `codex --help` lists it, so Codex 0.157+ cannot run the session in its shared app-server daemon, whose hooks carry the environment of whichever session started it. On macOS the `--profile` Toastty adds kept Codex in-process whenever skills were delivered; this also covers launches without the profile. New file: `tuist generate` on macOS |
| `plugins/toastty/skills/toastty-read-terminal/SKILL.md` | (text, ships on macOS too) the pane-by-number example says "pane 3" (Option+Shift+3; Alt+Shift+3 on Linux) instead of "⌘3", which switches tabs on macOS |
| `WebPanels/LocalDocumentApp/src/{LocalDocumentPanelApp.tsx,styles.css}` + regenerated `Sources/App/Resources/WebPanels/local-document-panel/*` | Edit button shows `Ctrl+E` outside Apple platforms; editor text uses `--pre-text` (light theme previously drew dark text on the dark editor background, macOS included). `npm test` in `WebPanels/LocalDocumentApp` passes (71) |

## Tests guarded off on Linux

Shared-core: `Tests/Core/RemoteAccess/RemoteCoordinatorAttachmentImageGatewayTests.swift` is not mirrored (`CoreStateTests` `exclude`): it builds and decodes its images with ImageIO, which the Linux reader does not use. All other shared tests run on Linux.

App layer (`ToasttyAppLogicTests`). Test files for code that is not compiled
on Linux are not mirrored (SwiftUI views and scenes, Ghostty host views and
Ghostty-only terminal services, WebKit runtimes, AppKit input/menu plumbing,
the command palette catalog/view model, Sparkle; see the manifest `include`
list). Inside mirrored files, these are guarded (`#if os(macOS)` or
`.disabled(if:)` with the reason next to them):

| Test | Why |
|---|---|
| `AppStoreUnreadNavigation{SpatialOrder,StateChange}Tests` (3 assertions), `SessionRuntimeStoreCodexSubagentCorrelationTests` (hover-tip assertion), `SidebarSubspacePresentationTests.testWorkspaceMoveIndicesSkipSubspacesInTheWindowOrder`, `SidebarSessionPresentationTests.testDurationTextStaysWithinTheReservedElapsedTemplate`, 7 banner/sheet-copy tests in `CodexSkillsManagementSheetTests` | call into SwiftUI view types (`ToasttyCommandMenus`, `AppWindowView`, `SidebarView`, the skills sheet) |
| `ToasttyAppDefaultsTests` (3), `ToasttySettingsStoreTests` (1), `GettingStartedEligibilityTests` (1) | `AppKitDefaultPreferences` (AppKit tooltip/window-restoration defaults) |
| `TerminalCommandClickTargetResolverTests` app-bundle tests (2) | macOS app bundles; Linux has no package directories |
| `SidebarSessionPresentationTests` (2 assertions) | swift-foundation `AttributedString` has no presentation intents |
| `ProfileShellIntegrationInstallerTests` HISTCMD assertion; zsh tests skip without `/bin/zsh` | macOS `/bin/bash` 3.2 quirk; zsh is not installed on stock Ubuntu |
| `AgentHookDispatcherTests.realProcessHonoringSIGTERMReportsTimeoutWithoutForceKill` | corelibs `Process` reports exit only after every inheritor of its monitor descriptor exits (the orphaned `sleep` hides it) |
| `RemotePushRelayClientTests` redirect section | corelibs traps when a custom `URLProtocol` reports a redirect |
| `RemoteAccessGatewayServerTests`: `webSocketSubscribeReceivesBroadcasts`, `disconnectingDeviceSweepsAllMatchingSocketsAndIsolatesOtherDevice`, `disconnectAllSweepsEveryDeviceSocket`, `sendScopeDowngradeKeepsReadSocketAliveAndRejectsSendImmediately` | corelibs `URLSessionWebSocketTask.receive()` never completes after a server close; covered by `LinuxGatewayWebSocketTests` and the Remote Access integration test instead |
| `ManagedAgentNativeSessionObserverTests.observerCapturesCodexSessionFromShellSnapshot` | backdates a file's mtime; Linux birth times cannot move earlier |
| `AgentLaunchServiceTests.launchQuotesDirectLaunchEnvironmentAndArgv` | disabled only when the host has `/tmp/.git` (its fixture path is a literal `/tmp` path) |
| `AutomationSocketServerBrowserPanelTargetingTests` (2), `AutomationSocketServerLocalDocumentPanelTests` (4) | pending the WebKitGTK panel runtimes (need a live browser host / local-document loading) |
| `WebPanelRuntimeRegistryTests`: `testMarkdownPanelLinkOpensLinkedDocumentAndViewChoiceCarriesToLaterPanels`, `testAppearanceChoiceAppliesToEveryDocumentPanel` | drive the WKWebView local-document runtime (bridge messages, `NSAppearance`, the appearance menu); the WebKitGTK runtime has no view-mode toggle or appearance menu yet |

## Known issues

- App layer, swift-testing: run `ToasttyAppLogicTests` through `test.sh`
  (isolated defaults); tests in one process share `UserDefaults`, and a test
  that leaves Remote Access preferences behind changes later suites.
- corelibs `NotificationCenter.addObserver(forName:object:queue: .main)`
  blocks the poster until the main queue runs the observer. In the app every
  post comes from the main thread (no wait); a post from a background thread
  waits for the main loop, and one from main-actor code running off the main
  thread (Swift Testing) deadlocks, which is why the Linux-compiled
  observers use no target queue (or, for quick entry's termination
  cleanup, none at all). A test that hangs with no output after its last
  CLI call is usually this, in its teardown.
- `RemoteAccessGatewayServerTests.stopAndRestartKeepsExistingCredentialValid`
  can fail when other gateway tests run concurrently: corelibs
  `URLSession.shared` merges its cookie jar (keyed by host, not port) into
  the explicit `Cookie` header.
- The WebKitGTK local-document panel loads, renders, edits and watches
  files itself; the app-logic `LocalDocumentPanelRuntime` only forwards
  commands to it, so `panel.localDocument.state` over the socket reports file
  and format from the panel state, and the 6 socket tests listed above stay
  disabled.
- `automation.capture_screenshot` forces a layout pass before snapshotting
  (without a viewer a Broadway display draws one frame a second, so a window
  whose state just changed can have no allocation yet). Under Broadway the Ghostty texture
  in the capture can lag the terminal contents; on a real display it is
  current. `scripts/linux/e2e-app-logic.sh` checks that a PNG is written.
- The command palette catalog and `CommandPaletteActionHandler` are not
  compiled; gtk-shell's `LinuxCommandTable` drives the palette.

- `toastty diagnostics collect` with very large logs is slow on Linux
  (`diagnosticsCollectFitsOversizedLogsWithinSubmissionLimit` takes ~30 s):
  corelibs `NSRegularExpression` redaction over ~20 MB is much slower than on
  macOS.
- `SetupResourceResolver` looks for resources at `<executable>/../Resources`
  (the macOS bundle layout). Linux packaging must either install them there or
  set `TOASTTY_APP_RESOURCES_PATH` (e.g. `Sources/App/Resources` in a
  checkout); `toastty setup guide` fails without one of them.
- `main.swift` mirrors keep their name (SwiftPM requires it), so the CLI and
  agent shim targets each print one `#fileID` conflict warning.
