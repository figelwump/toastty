# Toastty CLI Reference

Toastty bundles a `toastty` CLI that communicates with the running app over its automation Unix socket. The CLI is used both for agent/session reporting and for machine-first app control of a normal running Toastty instance.

When Toastty launches an agent it injects `TOASTTY_CLI_PATH` into the environment, pointing at that app instance's executable copy. Runtime-isolated builds stage an immutable per-instance copy; ordinary installed builds use the bundled executable directly. All examples below assume you invoke the CLI through that path.

In a terminal or agent session that Toastty manages, the same CLI is also on `PATH` as `toastty`: Toastty puts its helper directory on `PATH` (unless `enable-agent-command-shims = false`), and the shipped skills run `toastty …` so that one allow rule covers them (see [Approval prompts](tasks.md#approval-prompts)). `--json` and `--socket-path` work anywhere after `toastty`; the skills write `--json` after the command words, such as `toastty task get --json`.

## Global options

| Option | Description |
|---|---|
| `--json` | Return structured JSON instead of human-readable text |
| `--socket-path <path>` | Override the automation socket path |
| `-h`, `--help` | Print usage information |

**Socket resolution order:** `--socket-path` flag > `TOASTTY_SOCKET_PATH` env var > app-resolved default socket path. For runtime-isolated launches, that default starts from the stable runtime-home-derived socket path and can resolve to a per-process sibling such as `events-v1-<pid>.sock` if the stable path is already owned by a live listener.

## Smoke test

For a one-command local validation of the CLI's default live-control surface against a normal Toastty launch, run:

```bash
./scripts/automation/smoke-cli-live-control.sh
```

This smoke builds the app, launches a runtime-isolated non-automation instance, reads that run's `instance.json`, and validates the CLI against the matching live socket. It also strips inherited `TOASTTY_*` launch context first so an existing managed-agent shell session does not accidentally target some other running Toastty instance.

## Commands

### `doctor`

Run local checks for common Toastty troubleshooting issues.

```
toastty [--json] [--socket-path <path>] doctor
```

`doctor` checks the resolved automation socket, runtime metadata, shell
integration, managed agent shims, and log readability. For shell integration,
it first looks for the runtime marker exported by Toastty's managed interactive
shell snippet and confirms that the recorded shell is still in the invoking
process chain. This works when `doctor` runs beneath Codex, Claude Code, or
another child process. When no runtime marker is present, it falls back to
checking standard shell init files for direct Toastty references; custom startup
chains cannot be confirmed by that static fallback alone.

The command reads local state and actively connects to the local Toastty
automation socket for a ping when one is present. Human output is a
pass/warn/fail checklist with remediation hints. With `--json`, the CLI returns
the same structured check report for agents and scripts.

The command does not write a diagnostics bundle, upload anything, or attempt
automatic fixes. It exits non-zero only when at least one check fails.

### `setup guide`

Print a bundled guide for an agent to follow.

```
toastty setup guide [--topic onboarding|workflows] [--format text|md]
```

The default `onboarding` topic is the agent-guided Getting Started guide. The
`workflows` topic explains how to turn a user's way of working into a workflow
skill: the Toastty building blocks, example workflows, how the built-in task
lifecycle starts and merges tasks, and rules for writing one. The onboarding
guide's "Pick a workflow" step reads it.

The default `text` format is optimized for terminal reading. Use `--format md`
when another agent or tool should preserve Markdown headings and code fences.
With `--json`, the response contains `topic`, `format`, and `content`.

```bash
"$TOASTTY_CLI_PATH" setup guide
"$TOASTTY_CLI_PATH" setup guide --format md
"$TOASTTY_CLI_PATH" setup guide --topic workflows --format md
```

### `setup skills list`

List the skills Toastty can make available to new supported managed agent launches.

```
toastty setup skills list
```

The read-only inventory includes Toastty's eight shipped skills and accepted
user-authored packages under `~/.toastty/skills`. Invalid user packages appear
in an excluded section with the same diagnostic used by `Toastty > Manage
Toastty Skills…`. A missing user-skills directory is an empty catalog and is
not created by this command.

Running sessions keep the skills they launched with. Supported managed Codex,
Claude Code, Cursor, Grok Build, OpenCode, MiMo Code, and Pi launches receive the current inventory
when they start; unsupported launch shapes or provisioning failures proceed
without Toastty skills.

```bash
"$TOASTTY_CLI_PATH" setup skills list
```

With `--json`, the response is a versioned object containing
`schemaVersion`, `userSkillsRoot`, `skills`, and `globalDiagnostics`. Every
skill entry includes `name`, `source` (`shipped` or `user`), and `inclusion`
(`included` or `excluded`). Shipped entries include `summary`; excluded user
entries include `diagnosticCode` and `diagnosticMessage`. Exclusions do not
change the successful exit status. Text output is intended for people and is
not a stable parsing contract.

### `setup install-shell-integration`

Dry-run or install Toastty's shell integration for zsh, bash, or fish.

```
toastty setup install-shell-integration [--shell zsh|bash|fish] [--dry-run | --apply]
```

Without `--apply`, the command reports planned file writes only; `--dry-run`
names that default explicitly so agent-composed commands carry visible
read-only intent, and it is a usage error combined with `--apply`. With
`--apply`, it writes Toastty's managed shell snippet and updates the selected
shell init file. Run this from a Toastty terminal pane so the CLI can verify the
Toastty launch context.

### `setup install-hooks`

Dry-run or install agent status hooks. Codex is the only agent that needs a
global hook file; other supported agents receive status integration through
Toastty-managed launches.

```
toastty setup install-hooks --agent codex [--dry-run | --apply]
```

Without `--apply`, the command reports planned writes to the Codex hooks file
and Toastty forwarder script; `--dry-run` names that default explicitly and is
a usage error combined with `--apply`. With `--apply`, it writes those files
directly.
Codex may ask the user to trust updated hooks the next time it starts.

### `diagnostics collect`

Collect a local redacted diagnostics JSON bundle. This command reads local disk
state and probes the Toastty socket; collection itself does not upload anything.

```
toastty diagnostics collect [--shell-probe <file>] [--note <text>] [--out <file>]
```

The JSON includes recent, complete-line tails of embedded redacted logs,
app/runtime metadata, shell integration status, system metadata, socket probe
details, and a sanitized
in-memory audit of recent automation socket requests when the running app can
provide it. The automation audit records command/action/query IDs, caller and
selector IDs, safe boolean flags, outcome, and duration; it omits freeform
payload text such as terminal input, pasted content, argv, environment values,
file lists, and file contents. If `--out` is omitted, the CLI writes to a
temporary path. The printed summary includes the same shared check counts used
by `toastty doctor`, the final bundle size, and whether either embedded log was
truncated. Collection preserves the original log files and automatically
reduces embedded log tails when necessary so the reviewed JSON remains below
the diagnostics upload limit.

### `diagnostics submit`

Submit an already-collected diagnostics JSON bundle to the configured Toastty
diagnostics Worker.

```
toastty diagnostics submit --file <file> [--contact <text>] [--endpoint <url>] [--yes] [--dry-run] [--allow-secret-scan-warning]
```

Without `--yes`, the command validates the file and prints the upload summary
without sending anything. `--dry-run` also validates and previews without
uploading, even when `--yes` is present. With `--yes` and no `--dry-run` or
`--contact`, it uploads the exact JSON bytes from `--file`; it does not rebuild
or re-redact the bundle.

When `--contact <text>` is provided, the source file is left unchanged. The
submit command appends `Contact: <text>` to the diagnostics note in the in-memory
upload payload, then validates and secret-scans that final payload before any
upload. Contact text remains cleartext in the submitted diagnostics note.

Endpoint resolution order is `--endpoint`, `TOASTTY_DIAGNOSTICS_ENDPOINT`, then
the endpoint embedded at build time. The upload key is read from
`TOASTTY_DIAGNOSTICS_UPLOAD_KEY`, `TOASTTY_DIAGNOSTICS_UPLOAD_KEY_FILE`, or a
build-injected value.

The submit command refuses bundles that are missing redaction metadata, use an
old schema/redaction version, exceed the upload size limit, or still appear to
contain high-confidence secret patterns. Use `--allow-secret-scan-warning` only
after manually reviewing a false positive.

On success, the Worker returns a `reportID`. Operators can fetch the stored
report through the diagnostics Worker admin endpoint, or from an agent session
with:

```bash
sv exec -- .agents/skills/toastty-diagnostics/scripts/fetch-diagnostics-report.py
sv exec -- .agents/skills/toastty-diagnostics/scripts/fetch-diagnostics-report.py <reportID>
```

The no-argument form lists recent submissions. The report-ID form fetches and
saves the selected report envelope for deeper analysis.

Managed agents can use the shipped `toastty-send-diagnostics` skill when the
user says “send Toastty diagnostics.” `Toastty > Send Diagnostics…` copies a
direct handoff containing the runtime-resolved bundled skill and CLI paths, so
the same workflow remains available when skill discovery did not load it.

### `action list`

List the always-on app-control actions exposed by the running app.

```
toastty action list
```

Human-readable output prints one command per line as `id<TAB>summary`. With `--json`, the CLI returns the raw socket response, including each command descriptor's `id`, `summary`, `selectors`, `parameters`, and `aliases`.

```bash
"$TOASTTY_CLI_PATH" action list
"$TOASTTY_CLI_PATH" --json action list
```

### `action run`

Run an app action against a live Toastty instance. This surface is available in normal launches by default; it does not require automation mode.

```
toastty action run <id> [--window <id>] [--workspace <id>] [--panel <id>] [--stdin <key>] [key=value ...]
```

Selectors map directly to the socket request's `windowID`, `workspaceID`, and `panelID` arguments. Additional `key=value` arguments are passed through as action arguments. Repeating the same key produces an array, which is how repeatable arguments such as `files=... files=...` are encoded.

The CLI sends `key=value` arguments as strings. The app-control executor coerces supported argument types such as booleans (`true`, `false`, `1`, `0`, `yes`, `no`), integers, UUIDs, and string arrays.

`--stdin <key>` reads UTF-8 stdin and sends it as the named argument. Use it for payloads that are awkward to pass as a shell argument, such as Scratchpad HTML content or Scratchpad patch JSON.

```bash
"$TOASTTY_CLI_PATH" action run window.sidebar.toggle --window "$WINDOW_ID"
"$TOASTTY_CLI_PATH" action run workspace.rename --workspace "$WORKSPACE_ID" title="Infra"
"$TOASTTY_CLI_PATH" action run workspace.set-annotation \
  --workspace "$WORKSPACE_ID" \
  key=github-pr \
  text="PR #4512" \
  url=https://github.com/example/repo/pull/4512
"$TOASTTY_CLI_PATH" action run workspace.clear-annotation --workspace "$WORKSPACE_ID" key=github-pr
"$TOASTTY_CLI_PATH" action run panel.create.local-document \
  --workspace "$WORKSPACE_ID" \
  filePath=/tmp/README.md \
  placement=newTab
"$TOASTTY_CLI_PATH" action run terminal.drop-image-files \
  --panel "$PANEL_ID" \
  files=/tmp/README.md \
  files=/tmp/installer.dmg \
  allowUnavailable=true
"$TOASTTY_CLI_PATH" --json action run workspace.create \
  --window "$WINDOW_ID" \
  title=background-worktree \
  activate=false
"$TOASTTY_CLI_PATH" action run workspace.select \
  --window "$WINDOW_ID" \
  index=2 \
  focusUnreadSessionPanel=true
"$TOASTTY_CLI_PATH" action run workspace.move \
  --window "$WINDOW_ID" \
  index=3 \
  toIndex=1
"$TOASTTY_CLI_PATH" action run workspace.tab.move \
  --workspace "$WORKSPACE_ID" \
  index=2 \
  toIndex=1
"$TOASTTY_CLI_PATH" action run panel.scratchpad.set-content \
  sessionID="$TOASTTY_SESSION_ID" \
  filePath=artifacts/scratchpad.html \
  title="Review notes"
printf '%s' "$html" | "$TOASTTY_CLI_PATH" action run panel.scratchpad.set-content \
  --stdin content \
  sessionID="$TOASTTY_SESSION_ID" \
  createPolicy=additional \
  purpose="Independent comparison" \
  title="Separate artifact"
"$TOASTTY_CLI_PATH" --json query run panel.scratchpad.list \
  sessionID="$TOASTTY_SESSION_ID"
printf '%s' "$html" | "$TOASTTY_CLI_PATH" action run panel.scratchpad.set-content \
  --stdin content \
  sessionID="$TOASTTY_SESSION_ID" \
  documentID="$DOCUMENT_ID"
printf '%s' "$patch" | "$TOASTTY_CLI_PATH" --json action run panel.scratchpad.patch-content \
  --stdin patch \
  sessionID="$TOASTTY_SESSION_ID" \
  documentID="$DOCUMENT_ID" \
  expectedRevision=3
"$TOASTTY_CLI_PATH" --json action run panel.scratchpad.export \
  sessionID="$TOASTTY_SESSION_ID" \
  documentID="$DOCUMENT_ID"
```

Set `DOCUMENT_ID` from the `documentID` returned by the creation action or
from the matching entry in `panel.scratchpad.list`.

`workspace.create` accepts optional `title`, `activate`, and `parent`
arguments. When `activate=false`, Toastty appends the workspace without
changing the currently visible selection, returns the created `workspaceID`,
`windowID`, and `parentWorkspaceID`, and marks the background workspace as
`New` in the sidebar until the user visits it once.

When a managed agent session calls `workspace.create`, the new workspace nests
under the caller's workspace as a **task space** and records the caller as its
spawning session. Pass `parent=none` for a top-level workspace, or
`parent=<workspaceID>` to nest under a specific workspace in the same window.
Task spaces do not appear as their own sidebar cards; they render as compact rows
in a Task Spaces group inside the parent card, in the window's workspace order.
A task space started by another task's agent draws right under that task's
row. Status shows in each row's mark and badge and never moves a row: rows
move only when a task space opens or leaves the group. Jump to Next Active
visits task spaces in the same order. The spawning
session's row shows a ⑂ chip that filters the group to its task spaces. Nesting stays one level deep, so a parent that is
itself a task space resolves to its root. Closing a parent keeps its
task spaces open as top-level workspaces.

An explicit `parent` that is not a workspace in the target window is rejected
before anything is created. A scoped caller needs automation access to the
requested parent and to the root it resolves to.

`workspace.set-parent` nests an existing workspace under a top-level workspace
in the same window (`parent=<workspaceID>`) or detaches it (`parent=none`);
`parent` is required. The caller needs automation access to the workspace, the
requested parent, and the root it resolves to. Reparenting keeps the workspace's
original spawning session; a workspace that had none records the caller. The
sidebar offers the same detach through "Move to top level" on a task space row.

`workspace.snapshot` reports `parentWorkspaceID`, `spawningSessionID`, and
`subspaceWorkspaceIDs`. The parent ID is returned even when the parent is
outside the caller's scope; `null` means the workspace has no parent. Knowing
the parent ID does not grant automation access to that workspace.
`subspaceWorkspaceIDs` omits workspaces outside the caller's scope.

`workspace.set-done` marks a task space's task done, and `workspace.clear-done`
clears the mark. With no `workspaceID` or `windowID`, a managed agent's call
targets its own workspace rather than the selected one; a caller whose session
Toastty no longer runs must name the workspace. Only subspaces and a task's
task space hold the mark: `workspace.set-done` rejects any other top-level
workspace, and moving a subspace that is not a task's task space to top level
drops it. It also rejects a task with an open pull request, or one GitHub has
not answered for yet, and a task with a merge under way: such a task finishes
when you merge or archive it, as the sidebar's box and Toastty Mobile already
require. The sidebar shows a done task space with a check in place of its
idle box and keeps its place; the box also toggles the mark by click. The mark
clears itself when an agent in the workspace starts new work: a newly launched
agent, or a turn that begins from idle, ready, or error after new input reached
the agent's terminal, typed, pasted, or sent by Toastty or Toastty Mobile. A
turn that the agent starts on its own, such as when a background command it
started finishes, does not count. The rest of the turn
that set the mark, including its end, keeps it, and restored sessions and
process watches do not count. While a merge waits for checks, new work keeps
the mark, because the merge is of the commit that was accepted. `workspace.list` and `workspace.snapshot` report
it as `done`.

```bash
"$TOASTTY_CLI_PATH" action run workspace.set-done
```

`workspace.select` accepts a `workspaceID` selector or a 1-based `index`
argument. The index counts every workspace in the window's order, including
task spaces; the sidebar's numbered shortcuts count only top-level cards, so
prefer `workspaceID` for task spaces. By default it changes only the selected
workspace and preserves that workspace's selected tab and focused panel. Set `focusUnreadSessionPanel=true`
when foreground navigation should also focus the newest unread managed-session
panel visible in the selected workspace tab.

`workspace.move` and `workspace.tab.move` use 1-based `index` and `toIndex`
arguments. Reordering keeps the selected workspace or tab selected, but changes
which item each numeric shortcut targets because shortcuts follow the current
visual order.

`workspace.set-annotation` sets or updates one structured `key -> (text, url?)`
chip rendered under the workspace name in the sidebar, and
`workspace.clear-annotation` removes one by key. Set and clear require
`--workspace` for the `github-pr` key. A managed session in a release task's
own space can set this key to its preparation pull request. A link saved by
an earlier version stays visible. To enable its merge controls, the release
agent sets the annotation again with the verified URL.
The caller chooses the key;
Toastty never derives it from the displayed text. Use a stable semantic identity
for the annotation kind rather than copying its current value into the key. For
example:

- Linear issue: `key=linear`, `text=LIN-030`, plus its verified canonical URL
  when available.
- GitHub pull request: `key=github-pr`, `text="PR #1931"`, plus its verified pull
  URL when available. Use `PR #<number>` for all pull request chips, including
  primary annotations in task space rows.
- GitHub issue: `key=github-issue`, `text="Issue #482"`, plus its verified issue
  URL when available.
- Git branch: `key=git-branch`, `text=feat/hooks-chips`; a URL is usually
  omitted.

Before choosing a key, callers can run:

```bash
"$TOASTTY_CLI_PATH" --json query run annotation.keys
```

The query returns `{"keys": [...]}` in bytewise key order. It is
runtime-global and intentionally available to workspace-scoped callers, so it
can include historical keys and keys registered from workspaces outside the
caller's scope. Keys are caller-authored and may themselves contain sensitive
semantic labels. The response does not include colors, workspace IDs, usage
counts, chip text, or URLs.

Reuse an exact catalog key only when its semantic meaning clearly matches. Do
not fuzzy-match ambiguous keys. Before setting the annotation, also query the
target `workspace.snapshot`: setting a key already present in that workspace
replaces that chip's text and URL. Omit `color` when reusing a catalog key so
its existing global claim remains authoritative.

The same exact key updates one chip within a workspace. Multiple annotations of
the same kind therefore need distinct stable keys. Include a URL only when it
was supplied or verified; do not guess one from the label. Validation rules:

- `key` is trimmed, lowercased, and must be 1-32 characters of ASCII letters,
  digits, `.`, `_`, and `-`. Invalid or overlong keys are rejected, never
  truncated.
- `text` is trimmed, NFC-normalized, must be non-empty, and is limited to 80
  user-perceived characters. Control characters, newlines, Unicode
  line/paragraph separators, and bidi override/isolate controls are rejected;
  emoji, including zero-width-joiner sequences, are allowed.
- `url` is optional and must be an absolute `http` or `https` URL. Chips with
  a URL render as clickable links routed through Toastty's URL-opening
  preferences.
- `color` is optional: one of `neutral`, `green`, `amber`, `red`, `violet`,
  `blue`, or `#RRGGBB`. The first annotation for a key claims its global color
  across all workspaces and layout profiles. Omitting `color` records a stable
  automatic `#RRGGBB` claim; automatic claims avoid every color already
  recorded for another key as well as reserved error red and Toastty amber.
- While at least one annotation with that key exists, later calls may omit
  `color` or repeat the claimed color, but cannot replace it. A conflict fails
  with `ANNOTATION_COLOR_LOCKED` and leaves both the annotation and style
  unchanged. Explicitly requested colors may intentionally duplicate semantic
  colors used by other keys.
- If Toastty cannot read inactive layout profiles while checking an unlocked
  replacement, the call fails closed with `ANNOTATION_USAGE_UNAVAILABLE` and
  changes nothing.
- Clearing the last annotation unlocks the claim. A later colorless annotation
  reuses it; a later first-use call with an explicit color replaces it. Saved
  annotations in inactive layout profiles count as existing uses.
- Existing keys without a recorded claim are assigned and persisted once during
  startup migration. Automatic colors may therefore change once when upgrading
  from the earlier unrecorded fallback behavior. Existing explicit colors stay
  unchanged.
- A workspace holds at most 12 annotations. Updating an existing key remains
  allowed at the limit.
- Setting an identical annotation again reports `didMutateState=false`, unless
  `primary` changes which annotation is primary.

A task space's row in its parent's Task Spaces group shows one annotation chip:
the workspace's primary annotation, or its `github-pr` annotation when
none is marked primary. Pass `primary=true` to make an annotation primary; a
workspace has at most one, so this replaces any earlier choice. `primary=false`
removes the role only when this key holds it, and omitting `primary` leaves it
unchanged. Clearing the primary annotation clears the role. The row chip
truncates past about 12 characters, so keep primary text short, such as
`PR #1234` or `ENG-512`; the chip's tooltip shows the full text.

When all working sessions in a task space are waiting on background work, its row
shows a `waiting` status pill. At narrow widths, the row drops the annotation
before the waiting pill to keep room for the title. The hover card keeps both
the session's waiting status and every annotation.

Prefer `action list --json` to discover the current canonical IDs. Common actions include:

- `window.create`
- `window.sidebar.toggle`
- `workspace.create`
- `workspace.select`
- `workspace.move`
- `workspace.rename`
- `workspace.set-annotation`
- `workspace.clear-annotation`
- `workspace.set-parent`
- `workspace.set-done`
- `workspace.clear-done`
- `workspace.close`
- `workspace.tab.create`
- `workspace.tab.select`
- `workspace.tab.move`
- `workspace.tab.rename`
- `workspace.tab.close`
- `workspace.split.horizontal`
- `workspace.split.vertical`
- `workspace.split.right`
- `workspace.split.down`
- `workspace.split.left`
- `workspace.split.up`
- `workspace.split.right.with-profile`
- `workspace.split.down.with-profile`
- `panel.close`
- `panel.create.browser`
- `panel.create.local-document`
- `panel.scratchpad.set-content`
- `panel.scratchpad.patch-content`
- `panel.scratchpad.update-metadata`
- `panel.scratchpad.make-default`
- `panel.scratchpad.unbind`
- `panel.scratchpad.rebind`
- `panel.scratchpad.export`
- `panel.focus-mode.toggle`
- `agent.launch`
- `config.reload`
- `terminal.send-text`
- `session.exit-after-turn`
- `terminal.drop-image-files` (historical name; drops local file paths of any type)
- `task.create`, `task.start-work`, `task.retry`, `task.delete`, `task.set-workspace` (see [`task`](#task))

Explicit foreground navigation through workspace/tab selection and
`workspace.focus-panel` participates in Toastty's session navigation history.
Focusing a panel selects its containing workspace/tab and restores its window.
A new visit after Back clears Forward. Background creation, metadata updates,
and read-only queries do not create visits; use panel-targeted queries when
inspecting another terminal without changing the user's location.

Descriptors can also advertise compatibility aliases. Those aliases are accepted by the socket executor, but canonical IDs are preferred for new integrations.

Successful `workspace.split.*` actions return the target `workspaceID` and the
new terminal `panelID`. Use that `panelID` for a subsequent `agent.launch`
instead of inferring the target from workspace focus or a snapshot.

`panel.close` is non-interactive when invoked through the CLI. It closes the
focused panel in the selected workspace without presenting an AppKit alert. If
the terminal still has a running process, the command fails with
`CONFIRMATION_REQUIRED`; pass `terminateRunningProcess=true` to explicitly
terminate that process and close the panel:

```bash
"$TOASTTY_CLI_PATH" action run panel.close \
  --workspace "$TOASTTY_WORKSPACE_ID" \
  terminateRunningProcess=true
```

That parameter applies only to running terminal processes. It never discards
an unsaved local-document draft or interrupts a document save. Those states
return `CONFIRMATION_REQUIRED` or `CLOSE_BLOCKED` without showing a modal. If
Toastty cannot assess the terminal runtime, the default close also fails closed
with `CLOSE_BLOCKED`; explicit process termination remains available.

Scratchpad actions are intended for agent and automation integrations. A managed session can bind several open Scratchpads in its workspace tab, while each document belongs to at most one live session. Closing a panel removes its active binding but preserves its content for later reopening. Closed documents are not available to agent actions.

- `panel.scratchpad.set-content` requires `sessionID` plus either `filePath` or `content`. It accepts optional `title`, `purpose`, `expectedRevision`, `documentID`, and `createPolicy`, resolves relative `filePath` values from the active session's `cwd` when available, and returns `windowID`, `workspaceID`, `panelID`, `documentID`, `revision`, and `created`. A supplied `documentID` selects an open document bound to the same session and tab; it cannot be combined with `createPolicy=new` or `additional`. `createPolicy=reuse` updates the explicit default or sole bound document, or creates one when the session has no bindings. `createPolicy=additional` creates another bound Scratchpad without changing the default. Legacy `createPolicy=new` creates a fresh default and unbinds only the previous default, preserving other bindings and documents. Updates without a document ID fail if several documents are bound with no explicit default; `additional` creation still works. New Scratchpads open the source session's right panel without activating another window, workspace, or tab or moving keyboard focus to the Scratchpad.
- `panel.scratchpad.patch-content` requires `sessionID`, `expectedRevision`, and `patch` as a JSON string, and accepts optional `documentID` to select a bound document. It returns `windowID`, `workspaceID`, `panelID`, `documentID`, `previousRevision`, `revision`, `appliedEdits`, and `created=false`, and never creates a Scratchpad. Patch JSON is limited to 262,144 UTF-8 bytes. The top-level object only accepts nonempty `replacements`; each replacement only accepts `oldText` and `newText`. Replacements apply sequentially; each `oldText` must be non-empty and occur exactly once in the current intermediate HTML. Successful patches reload the generated iframe.
- `panel.scratchpad.update-metadata` requires `sessionID`, `documentID`, and at least one of `title` or `purpose`; it accepts optional `expectedRevision`. Omitted fields stay unchanged, empty `purpose` clears it, and empty `title` becomes `Scratchpad`. A successful metadata change increments the document revision.
- `panel.scratchpad.make-default` requires `sessionID` and a bound `documentID`. The first binding becomes default automatically; after the default is removed, the sole remaining binding becomes default. With several remaining bindings, call this action to choose one explicitly.
- `panel.scratchpad.unbind` requires `sessionID` and `documentID`. It removes the binding while keeping the open panel and its persisted content.
- `panel.scratchpad.rebind` binds an existing open Scratchpad panel to another active managed session in the same workspace tab. It requires destination `sessionID` and targets the Scratchpad by `--panel`, workspace/window selectors, or the focused/active Scratchpad. Existing destination bindings remain intact.
- `panel.scratchpad.export` writes an open Scratchpad document to an app-chosen local HTML file and returns `filePath`, `workspaceID`, `panelID`, `documentID`, `revision`, and `title`. With `sessionID`, optional `documentID` or `panelID` selects a member of that session's bindings rather than asserting the default. Panel-only export also works for an open unbound Scratchpad.
- `agent.launch` starts a managed agent profile in a resolved terminal panel. It
  requires `profileID` and accepts optional `cwd`, repeatable
  `initialCommands=<command>`, repeatable `env.NAME=value`, `model`,
  `reasoningEffort`, `initialPrompt`, `forkFromSessionID`, and repeatable
  `additionalDirectories` arguments. `cwd` must be absolute or
  `~`-expanded and becomes both the launch
  directory and the session working directory; `initialCommands` are raw
  single-line shell snippets rendered after `cd <cwd>` and before the final
  agent command; `env.NAME` entries are injected before Toastty's managed launch
  context on the final agent command and are not exported to
  `initialCommands`; `model` selects a model for `codex`, `claude`, `cursor`, `grok`,
  `opencode`, `mimocode`, or `pi`; `reasoningEffort` selects reasoning for
  `codex`, `claude`, `grok`, or `pi`; and `initialPrompt` is appended only for supported profiles.
  OpenCode and MiMo Code reject `reasoningEffort` atomically and do not map it
  to `variant`. Omit either selection to retain the configured argv/provider
  default. Explicit selections replace safely parseable equivalent profile
  flags; ambiguous executable, wrapper, or flag shapes fail without launch.
  Explicit `--workspace` and `--panel` selectors must be UUIDs. Async
  app-control launches briefly wait when the selected terminal surface has not
  mounted yet, while terminals reported as busy or exited still fail
  immediately.
  Values are syntax-checked (nonblank, at most 256 UTF-8 bytes, no control
  characters, and no leading dash), while the provider CLI makes the final
  upstream validity decision after delivery.
  Callers own side effects and trust changes in `initialCommands`, such as
  `direnv allow`. Built-in `codex`, `claude`, `cursor`, `grok`, `opencode`, `mimocode`, and `pi` automation launches work
  even when the user has not created `~/.toastty/agents.toml`. CLI/app-control
  `agent.launch` preserves the current AppKit first responder; focus the target
  workspace or panel separately when it should become the interactive keyboard
  target. When an active managed session invokes `agent.launch`, Toastty records
  that caller as the new session's parent. Same-workspace sessions with their
  own terminal panels have normal sidebar rows, with parent context in hover
  details. Background agents without their own panels remain nested;
  cross-workspace child sessions can also appear as navigation rows under the parent.
  The result's `command` is the composed invocation evidence, including managed
  instrumentation and environment assignments; inspect it without printing or
  logging unrelated environment values.

  For Codex and Claude, `forkFromSessionID` names an active **Toastty managed
  session**, not a provider-native ID. Toastty checks access to its workspace,
  resolves its current confirmed native conversation, and requires the same
  provider, a different target panel and an explicit existing `cwd`. Missing,
  stale or unsupported source metadata fails without launching a fresh session.
  The child inherits the saved conversation and gets a distinct identity; later
  parent messages do not transfer. `initialCommands` cannot be combined with a
  fork. Use direct first-party interactive profiles; ambiguous wrappers, existing
  resume/fork/cwd options and positional prompts are rejected.

  Codex uses its native `fork` command with an explicit working-directory option.
  Claude uses the confirmed transcript path with `--resume`, `--fork-session`,
  and `--system-prompt-snapshot off` to refresh directory context (requires Claude
  Code 2.1.257 or later). Successful command delivery is not proof the provider
  accepted those options; check the resulting native identity and cwd.

  `additionalDirectories` grants Codex/Claude access to explicitly named existing
  directories using `--add-dir`. It does not change the primary cwd or Toastty
  workspace scope. Pass only needed directories, such as a shared artifact
  directory the task reads. These options preserve selected model and effort.

```bash
"$TOASTTY_CLI_PATH" action run agent.launch \
  --workspace "$WORKSPACE_ID" \
  profileID=codex \
  model=gpt-5.6-codex \
  reasoningEffort=high \
  cwd="$HOME/new-work-tree" \
  "initialCommands=direnv allow" \
  env.TOASTTY_DEV_WORKTREE_ROOT="$HOME/new-work-tree" \
  initialPrompt="/work-on POP-1234"
```

`terminal.send-text` writes directly to the resolved terminal surface and does
not move AppKit keyboard focus. This lets automation prepare or start work in a
background workspace without causing the user's next physical keystrokes to go
to that hidden terminal. To make a terminal the interactive keyboard target,
select/focus the workspace or panel separately before sending text. Pass
`expectedSessionID=<id>` when the caller knows which managed session owns the
panel; Toastty rejects the request before delivery if that active session is
missing, ended, or replaced. This check is independent of the selected
workspace tab and is not bypassed by `allowUnavailable=true`.

`session.exit-after-turn` asks Toastty to type the agent's native `/exit` when
the running turn of the panel's managed Claude Code or Codex session completes.
It requires `expectedSessionID`, and the session must be in a running turn in a
top-level workspace; a session in a task space is refused, because a task space is
marked done when its work is finished instead. The
exit is skipped if anyone typed into the panel or sent it a phone message during
the turn, if the turn ends without completing, or if a new turn starts first.
After Toastty delivers the exit and confirms exit status 0, Jump to Next Active
skips that session's completion notice unless the panel has another unread
notice. The unread badge and final terminal output stay available. Failed or
skipped exits keep the completion eligible for navigation.
An agent calls it as its last tool action and then gives its final answer:

```bash
toastty action run session.exit-after-turn --panel "$TOASTTY_PANEL_ID" \
  "expectedSessionID=$TOASTTY_SESSION_ID"
```

Patch JSON uses exact text replacements:

```json
{
  "replacements": [
    {
      "oldText": "<section id=\"risk\">Old copy</section>",
      "newText": "<section id=\"risk\">New copy</section>"
    }
  ]
}
```

### `query list`

List the always-on app-control queries exposed by the running app.

```
toastty query list
```

Like `action list`, human-readable output prints `id<TAB>summary`, and `--json` returns the full descriptor payload.

```bash
"$TOASTTY_CLI_PATH" query list
"$TOASTTY_CLI_PATH" --json query list
```

### `query run`

Query a live Toastty instance without changing workspace/tab selection or
keyboard focus. Some queries initialize runtime state: `panel.browser.state`
can create a browser runtime and start loading its configured destination.

```
toastty query run <id> [--window <id>] [--workspace <id>] [--panel <id>] [key=value ...]
```

Query selectors and `key=value` argument handling follow the same rules as `action run`.

Use explicit workspace/panel IDs for discovery, inspection, status reporting,
and verification. Do not select a workspace/tab or focus a panel for those
tasks. `workspace.select` changes the user's visible workspace; selection and
focus actions are appropriate only for user-authorized navigation.

```bash
"$TOASTTY_CLI_PATH" query run annotation.keys
"$TOASTTY_CLI_PATH" query run agent.profile.state profileID=codex
"$TOASTTY_CLI_PATH" query run workspace.snapshot --workspace "$WORKSPACE_ID"
"$TOASTTY_CLI_PATH" query run terminal.visible-text --panel "$PANEL_ID" contains="ready"
"$TOASTTY_CLI_PATH" query run terminal.visible-text --panel "$OTHER_PANEL_ID" tail=80 includeScrollback=true
```

Prefer `query list --json` to discover the current canonical IDs. Common queries include:

- `annotation.keys`
- `agent.profile.state`
- `workspace.list`
- `workspace.snapshot`
- `terminal.state` (returns `windowID`, `workspaceID`, `panelID`, and terminal metadata)
- `terminal.visible-text` (accepts `contains`, `tail`, and `includeScrollback`;
  returns `text`, `lineCount`, `truncated`, and `includesScrollback`)
- `panel.local-document.state`
- `panel.browser.state`
- `panel.scratchpad.lookup`
- `panel.scratchpad.list`
- `panel.scratchpad.state`
- `task.get`, `task.list`, `task.workspace-choices`, `task.watches` (see [`task`](#task))

`agent.profile.state` requires `profileID` and reports the executable that
profile would run in Toastty's launch environment, skipping Toastty's command
shims. Use it before checking a provider CLI's native launch or fork support.
It reads configuration and filesystem metadata without launching an agent,
starting a shell, or changing selection or focus. It takes no workspace or
panel selector and is available to workspace-scoped callers.

The result includes `profileID`, `displayName`, `command` (the profile's first
argv entry), `argumentCount`, `source` (`configured` or `implicit`),
`commandIsExplicitPath`, nullable `executablePath`, `resolved`,
`fallbackProbeUsed`, `directExecutableProbeUsed`, and nullable `failure`.
Profile arguments and environment values are not returned. If `resolved` is
false, `failure` is `command_not_found`, `explicit_path_not_executable`, or
`explicit_path_not_absolute`. Absolute paths are checked directly; relative
and `~` paths are not resolved. The query does not run a new login-shell path
probe. `fallbackProbeUsed` and `directExecutableProbeUsed` are diagnostic
flags for those probes and are false on this query path. An unknown or
unavailable profile fails the query. A wrapper profile reports the wrapper
executable, not a provider hidden inside it.

`terminal.visible-text` may target any terminal panel in a workspace the
caller can automate, not only the caller's own panel. Reads by another session
are shown in the read panel's header, and a panel the user marked private
returns `PANEL_READ_DENIED` to every session except its own.

`workspace.list` returns `workspaces`, one entry per workspace in window
order, without selecting or focusing anything. Each entry has `windowID`,
`workspaceID`, 1-based `index` within its window, `title`, `isSelected`,
`annotations` (the same shape as `workspace.snapshot`), `done` (the task space
done mark), and `terminalCwds`,
the sorted working directories of the workspace's terminal panels across all
tabs. `activeSessions` lists each managed agent session in the workspace as
`{sessionID, agent, panelID}`, `busyTerminalCount` counts terminals running a
command, and `unsavedDocumentCount` counts local documents with unsaved or saving
changes. `workspace.close` does not ask before discarding them, so tooling should
check these fields first. The top-level `callerIsScoped` is true when the caller's
workspace scope filtered the list. `--window` limits the list to one window. A workspace-scoped caller sees
only workspaces in its scope.

`workspace.snapshot` describes the selected tab's main-area slots in
`slotMappings`. Terminal entries carry `title`, `cwd`, `shell`, `profileID`,
`shortcutNumber`, `promptState`, `isBusy`, `sessionID`, `agent`, and
`readable`, so an agent can pick a sibling terminal by name or state without
reading its text.

`workspace.snapshot` includes the selected workspace tab's right-panel tabs at
`rightPanel.tabs`. Each tab includes `panelID`, `panelKind`, `webDefinition`,
and `title`, plus `filePath` for local documents, `url` for browsers, and
`scratchpadDocumentID`, `scratchpadRevision`, and `scratchpadSessionID` for
Scratchpads. Fields that do not apply are null. Right-panel tabs belonging to
unselected workspace tabs are not included. Query a known panel ID directly
rather than selecting a tab to discover it; report missing identity as a
discovery limit when the supported queries cannot supply it.

`workspace.snapshot` also returns `annotations` as an array of
`{key, text, url, color, primary}` objects sorted by key in bytewise order. `url` is
null for text-only chips, `color` is the effective token for the key —
the explicit global color when one was set, otherwise the stable automatic
`#RRGGBB` fallback — and `primary` is true for the workspace's primary
annotation.

`annotation.keys` takes no selector and returns `keys`, the bytewise-sorted
array of annotation keys previously registered in the current runtime. The
catalog is historical rather than an active-usage listing and is intentionally
runtime-global even for workspace-scoped callers.

`panel.browser.state --panel "$PANEL_ID"` returns browser navigation and host
attachment state. It can start a hidden panel's first load; repeated queries
for an unchanged destination do not restart navigation. Browser creation and
app restoration do not eagerly load every hidden panel. Background pages still
consume memory and can perform ongoing work, so query only needed panels.

- `stateRestorableURL` is the configured/persisted destination. `observedURL`
  is the actual WebKit URL or null, with no requested-URL fallback; a pending
  or failed load may leave the previous document's URL visible.
- `navigationState` is `idle`, `loading`, `finished`, or `failed`. `idle` means
  no observed document-navigation result, including the internal start page
  and same-document history changes that produce no navigation callbacks.
  `finished` requires WebKit's completion callback for the current navigation;
  it does not establish HTTP success, SPA readiness, visual correctness, or
  video playback. An invalid destination reports `failed`.
- `title` is WebKit's current title or null. `isLoading` reports WebKit loading
  activity; false alone does not establish success. `navigationError` is null
  or `{domain, code, message}` for the current failed navigation; starting a
  new navigation clears the old error.
- `hostLifecycleState` is `detached`, `attached`, or `ready` and describes UI
  attachment independently. `ready` means attached to a window. A detached
  browser can finish navigation, though screenshot requests remain unsupported
  while detached.

For background verification, poll the explicit panel with a bounded deadline
(for example once per second for up to 30 seconds). Stop on a query error,
`finished`, or `failed`, and check the observed destination against the expected
page and any known redirect. A timeout or missing navigation fields on an older
app leaves verification incomplete. Preserve the last state and report the
limit; do not change selection or focus to obtain a stronger result.

`panel.scratchpad.state` returns Scratchpad panel metadata, including the document ID, revision, linked session ID when present, host lifecycle state, current bootstrap diagnostics, and content hashes for automation checks.

`panel.scratchpad.list` requires `sessionID` and returns metadata for all open
Scratchpads bound to that active session: `sessionID`, `defaultDocumentID` (or
null), and `scratchpads`. Each entry includes `windowID`, `workspaceID`,
`tabID`, `panelID`, `documentID`, `sessionID`, `title`, `purpose` (or null),
`revision`, `updatedAt`, and `isDefault`. This query does not create, export,
focus, or expose document content. Use `documentID` from the list to select
an artifact for subsequent actions.

`panel.scratchpad.lookup` requires `sessionID` and accepts optional
`documentID`. It preserves its single-object shape and returns metadata for
the selected bound document, including `purpose`, `updatedAt`, `isDefault`,
`bindingCount`, and `defaultDocumentID`. Without `documentID`, it returns the
explicit default or sole bound document, or `linked: false` when none are bound. If several documents
are bound without a default, session-only lookup fails instead of choosing an
arbitrary document. It does not infer a link from focus state.

### Internal managed-agent commands

These commands are used by Toastty-owned command shims and app integration code.
They are not intended as third-party agent integration APIs. Custom agents should
use `session start`, `session status`, `session update-files`, and
`session stop` directly.

```
toastty agent prepare-managed-launch --agent <id> --panel <id> --arg <value> [--arg <value> ...] [--cwd <path>] [--preflight-policy skip|interactive] [--resolved-codex-executable <path>] [--codex-home <path>]
toastty agent managed-launch-preflight-decision --token <id>
```

`agent prepare-managed-launch` asks the running app to build the managed launch
plan for a built-in agent command. `--arg` is repeatable and supplies the exact
agent command argv. `--preflight-policy` defaults to `skip`; `interactive`
allows the app to pause a Codex launch for status-hook setup guidance.
Unsupported, untrusted, or unresolvable hooks can continue with Toastty's
notify/session-recording fallback; skills preparation remains automatic and
fail-open.

Toastty's own command shim may add `--resolved-codex-executable` and
`--codex-home` after resolving a direct `codex` or `cdx` launch. These optional
hints let the app prepare skills against the same executable and Codex home
without guessing. Older shims omit them, and opaque wrappers still launch with
fallback telemetry but without managed skills.

When interactive preflight is required, the response reports
`kind: "preflightRequired"` with a token. The shim then calls
`agent managed-launch-preflight-decision --token <id>` and either continues with
the returned decision or exits before starting the real agent command.

### `task`

Create and manage tasks. See [Tasks](tasks.md) for what setup does and for
`~/.toastty/tasks.toml`.

```
toastty task create [<text>] [--file <path> ...] [--workspace <id> | --root <dir> | --new-project <dir>] [--external-ref <id> [--external-url <url>]] [--agent <id>] [--model <id>] [--effort <level>] [--prompt <text> | --prompt-file <path>] [--title <text>] [--slug <slug>] [--request-id <id>] [--start-work [--base <ref>] [--branch-prefix <prefix>]] [--fork] [--wait [--timeout <seconds>]]
toastty task start-work [--base <ref>] [--branch-prefix <prefix>] [--title <text>] [--slug <slug>]
toastty task get [<task-id>]
toastty task retry|delete <task-id>
toastty task restart-agent <task-id> [--conversation <provider-conversation-id>]
toastty task set-workspace <task-id> (--workspace <id> | --recent <id> | --root <dir>)
toastty task set-release [<task-id>] (--after-merge | --clear)
toastty task list [--changed-since <cursor>] [--include-reply] [--parent <task-id>]
toastty task workspace-choices [<task-id>] [--name <project>]
toastty task send <task-id> (<text> | --text <text> | --text-file <path>) [--queue] [--from <name>]
toastty task watch <task-id> --until <condition> [--notify <task-id> | --wait [--timeout <seconds>]]
toastty task unwatch <watch-id>
toastty task watches [--task <task-id>] [--notify <task-id>]
toastty task adopt [--workspace <id>]
toastty task merge [<task-id>] [--head <commit>]
toastty task request-merge <task-id>
toastty task cancel-merge [<task-id>]
toastty task clean-up <task-id>
toastty task ready-for-review [<task-id>]
toastty task needs-reply [<task-id>] [--question <text>] [--approval]
toastty task needs-reply --fleet-version <version> --fleet-targets <id,id>
toastty task answer <task-id> <question-id> <approve|decline> --webhook <id> < signature.txt
toastty task waiting [<task-id>] (--on <text> [--wake <ISO time>] | --clear)
toastty task production-down [<task-id>] (--service <name> | --clear)
toastty task mark-done <task-id>
toastty task archive <task-id> [--close-pr] [--delete-unpushed] [--discard-changes] [--dry-run]
toastty task release [--workspace <id>] [--agent <id>] [--model <id>] [--effort <level>]
toastty task release-complete --text-file <report.json>
```

`task create` returns once the task is saved; `--wait` polls `task.get` until
the agent has started (exit 0), or setup failed, the task waits for a
workspace, or the wait timed out (exit 1). Relative `--file` and
`--prompt-file` paths resolve against the current directory, and the CLI reads
`--prompt-file` itself. With `--start-work`, setup makes a git worktree and
starts the agent there; it needs a workspace. With `--fork`, from a Claude Code
or Codex session, the agent starts as a fork of that session's conversation
after its current turn ends, and the calling session keeps running; `--wait`
cannot be used with it. See
[Fork the conversation into new tasks](tasks.md#fork-the-conversation-into-new-tasks).

`--root <dir>` names the project by its directory instead of `--workspace`:
Toastty uses the open workspace on it, or opens the project once every other
check passed. A relative path resolves against the current directory.
`--new-project <dir>` is `--root` for a project that does not exist yet:
Toastty makes the folder, in a parent folder that exists, with an empty git
repository and a first empty commit, so that `--start-work` can make a
worktree. The folder must be missing or empty. Toastty never writes into a
folder with files, and refuses a folder that is already a git repository;
pass such a folder with `--root`. If the create then fails, Toastty removes
what it made.
`--external-ref` names the issue or report the task came from, such as
`github:owner/repo#123` (printable ASCII, no spaces, at most 128
characters), and `--external-url` gives its page; `task get` and `task list`
return them as `externalRef`.

Without `--workspace` or `--root`, and outside an agent session, the task
waits in Needs you for a workspace. `[defaults]` in `tasks.toml` fills an agent, model or
effort you leave out; optional [triage](tasks.md#optional-triage) fills them
first when `[triage]` is set up.
`task set-workspace` places a task that waits for a workspace, in an open one,
in a recently closed one from `task workspace-choices`, which Toastty reopens,
or in a project directory (`--root`), which Toastty opens as a new workspace.
With triage on, `task workspace-choices <task-id>` also shows the project
triage suggested for that task, if any. `--name <project>` also lists the
project directories with that name under `matches`: the ones Toastty knows
(open, recent, in tasks.toml or in a task), then git repositories next to
them that Toastty never opened, as `source: "sibling"`. See
[`task.workspace-choices`](socket-protocol.md) for the fields.

`task start-work` runs from an agent session and moves its task into a git
worktree; see [Work in a git worktree](tasks.md#work-in-a-git-worktree). It
returns once the move is saved, and the agent should then end its turn: the
move forks the conversation after the turn ends. `task get` reports the move
under `worktree`, and `task retry` continues a move that failed.

`task get` and `task list` report each task's `stage`: its `group`
(`needsYou`, `running`, `idle`, `toShip`, `done` or `archived`), `needsUser`, and for
Needs you the `attention` and `reason`. A task that is starting reports
`running`. Its `setup` and `worktree` say how far it got. When Toastty relaunches
and resumes a saved agent, `agentState.state` is `starting` and messages wait for its prompt.
A task that reached
`toShip` or `done` because its child tasks finished also reports
`finishedThroughChildren: true`; its record has no merge or done time of its
own. See [Stages](tasks.md#stages).
They also report how long the task has been in its state: `stage.changedAt`,
`agentState.changedAt`, `agentState.interruptedAtQuit` (the agent was in a turn
when Toastty quit or crashed, and has not started one since),
`agentState.lastOutputAt`, `lastUserInputAt`, and `pullRequest` with `checks`
(`pending`, `failing` or `passing`), `checksPendingSince` and
`mergeStateStatus`. While GitHub has not answered about the pull request
because the request failed, `pullRequestLookupError` gives the `problem`
(`ghMissing`, `notSignedIn` or `other`) and a `message` that says what to do. `task list --changed-since` does not list a task when only
`lastOutputAt` or `lastUserInputAt` changed. See
[How long a task has been in its state](tasks.md#how-long-a-task-has-been-in-its-state).
`task adopt` gives a task space without a record one; it defaults to the
calling agent's task space.

`task send`, `task watch` and `task list --changed-since` let an agent follow
and talk to other tasks by task ID; see
[Coordinate tasks](tasks.md#coordinate-tasks). `task send` and
`coordinator send` take the message in exactly one way: as one argument, with
`--text`, or from a UTF-8 file with `--text-file`. Both put a first line
before the message that names the sender; see `send` under
[`coordinator`](#coordinator). The coordinator's own `task send` gets a line
that makes its approvals and decisions count as yours in the task; see
[Approvals and decisions from the coordinator](tasks.md#approvals-and-decisions-from-the-coordinator).
`task send` gives its message to the agent as soon as the agent can read it:
at the agent's open prompt, or into the running turn of a Claude Code or
Codex agent. It types nothing while a permission prompt, a question or a
dialog waits there, while text that someone typed since the agent's latest
turn started can still be in the prompt, or while Toastty cannot tell what
the agent does. Toastty then saves the message on the task and types it at
the agent's next open prompt, also after a relaunch. The result's `delivery`
is `sent`, `steered` or `queued`; see
[Coordinate tasks](tasks.md#coordinate-tasks). `--steer` is an older name
for this default: Toastty accepts it, and it changes nothing.
With `--queue`, Toastty never types into a running turn: it saves the message
on the task and types it at the agent's next open prompt, also after a
relaunch. `task get` lists it under `queuedMessages` with its outcome.
`task watch` tells the calling
agent's own task, or the `--notify` task, once with a one-line message when the
condition holds. With `--wait`, it blocks instead and exits 0 when the condition
held, or 1 when it can never hold or `--timeout` ran out. `--until to-ship` or
`--until done` on a parent task also holds when the parent finishes through
its child tasks.

`task merge` is what a merge skill runs once its checks pass; without a task
ID it merges the calling agent's own task. It runs only from an agent session
in the task's task space or its parent task's; elsewhere, including a shell,
it refuses and names `task request-merge`. It waits up to 8 seconds for
Toastty's first answer. When Toastty refuses the merge, for example because
the worktree has uncommitted or untracked files, or the merge fails, the
command fails with the reason. Otherwise `merge` in its answer is
`waitingForChecks`, `cleaningUp` (merged), or `merging` when no answer came
in time; `task get` reads it again.
`task request-merge <task-id>` accepts the merge from outside the task, as
the Merge button does: the task's agent checks the pull request and then
merges it, also in a project with `merge = "direct"`. It refuses where the
Merge button is not offered. Toastty merges at the checkout's
commit, refuses with `--head` when the checkout moved past the checked commit,
waits for checks that still run, and cleans up 24 hours after the merge,
once the agent's turn has ended; `task get` reports that time as
`cleanup.taskSpaceClosesAt` while the task space waits.
`task cancel-merge` stops a merge the user accepted. `task archive` closes a
task without merging; it refuses with the reason, and `--close-pr`,
`--delete-unpushed` and `--discard-changes` allow what it would otherwise
refuse or leave. With `--dry-run` it changes nothing and prints `summary`,
what the archive would close, remove and keep, and `refusal`, the reason it
would refuse or `null`. `task clean-up` retries a cleanup that stopped.
`task needs-reply` is what an agent runs just before it ends a turn with a
question: the task stays in Needs you, showing `--question`, after the user
reads the turn, until the task's agent starts its next turn. A later
`task ready-for-review` replaces it.
`task waiting --on` is what an agent runs before it ends a turn to wait on
something outside Toastty, such as an email reply or a date: the task rests in
Idle with a clock and the `--on` text, and a task with child tasks does not
finish through them. The mark stays across turns. At `--wake`, an ISO 8601
time in the future such as `2026-12-01T17:00:00Z`, Toastty sends the task's
agent one `[Toastty wake]` line at its open prompt, and the mark clears when
that turn starts. `--clear`, a new `--on`, `task ready-for-review`, Done and
Archive end it. See [Wait outside Toastty](tasks.md#wait-outside-toastty).
`task production-down --service <name>` marks that a production service that
the task changed or uses is down: the task is critical until `--clear`, Done
or Archive. Its stage does not change. `task get` and `task list` report
`critical` (`{reason, service, since}`) next to `stage`, and the mark as
`productionDown` with `setBy`. The task's own agent marks its own task
without a task ID; the coordinator names any task; a caller outside every
agent session, such as you at a terminal, can only clear it. Setting it
wakes the coordinator. See
[Production outage](tasks.md#production-outage-the-critical-level).
`task ready-for-review` marks work without a pull request ready, and
`task mark-done` finishes it. On Linux, the agent must be back at its
prompt. A running turn, a pending approval, an agent error, or no running
agent prevents it. `task release` starts a release task for a
project with `release_skill` or `release_prompt`. `--agent`, `--model` and
`--effort` choose its agent as for `task create`; `[defaults]` fills what
they leave out. See [Merge a task](tasks.md#merge-a-task),
[Archive a task](tasks.md#archive-a-task) and [Release](tasks.md#release).
The release task's own agent runs `task release-complete` after all approved
lanes pass verification. Save the report outside the release worktree. Its
format is `{"tags":[{"tag":"v1.2.3","taskIDs":[]}]}`. Each entry names an exact
remote tag and the UUIDs of the tasks it ships. An empty list means that
tag ships no tracked task. Repeating the same report returns the saved
confirmation. `task get` shows it as `release.completion`. The task stays
open while its agent works or it has an outstanding wait.
`task set-release --after-merge` saves the user's request to release one task
right after it merges; `--clear` removes it. Without a task ID, it applies to
the calling agent's own task. Toastty starts no release because of it:
`task get` and `task list` report it as `releaseAfterMerge` with `requestedAt`,
for the agent that starts releases. Toastty refuses the request on a Done or
archived task and on a release task. See
[Release one task right after it merges](tasks.md#release-one-task-right-after-it-merges).
`task list --parent` lists the tasks one task started.

These commands are short forms of
`action run task.create|task.start-work|task.retry|task.delete|task.set-workspace|task.set-release|task.adopt|task.send|task.watch|task.unwatch|task.merge|task.request-merge|task.cancel-merge|task.clean-up|task.ready-for-review|task.needs-reply|task.waiting|task.production-down|task.mark-done|task.archive|task.release|task.release-complete`
and `query run task.get|task.list|task.workspace-choices|task.watches`. The
Tasks view and the sidebar segment have actions too: `window.tasks.show`,
`window.tasks.hide`, and `window.sidebar.set-segment segment=all|needsYou`
(the earlier names `projects` and `status` still work).

```bash
"$TOASTTY_CLI_PATH" task create "Fix the unread dot" --agent codex --effort high --wait
```

### `coordinator`

```text
toastty coordinator open [--window <id>] [--no-select]
toastty coordinator restart [--window <id>]
toastty coordinator status
toastty coordinator send (<text> | --text <text> | --text-file <path>) [--from <name>]
toastty coordinator reply <message-id> (<text> | --text <text> | --text-file <path>)
toastty coordinator replies [--message <message-id>] [--since <cursor>]
toastty coordinator wake (--in <duration> | --at <ISO time> | --clear) [--quiet]
toastty coordinator watch (--task <task-id> | --workspace <id>) [--remove]
```

The coordinator is one long-lived agent session in its own pinned workspace;
see [The coordinator](tasks.md#the-coordinator). It is not a task.

- `open` creates the workspace on first use, selects it unless `--no-select`
  is given, and starts the agent when none runs. It returns after the start
  attempt, with the `status` fields, `createdWorkspace` and `startedAgent`.
  `--window` names the window that gets a new coordinator; without it, the
  selected window does. Before the agent starts, `open` and `restart` make
  sure that the coordinator's folder holds its instruction files, `policy.md`,
  `ledger.md`, `friction.md` and `decisions.md`, in a git repository; see
  [The coordinator's folder](tasks.md#the-coordinators-folder). They fail
  when Toastty cannot write the instructions.
- `restart` starts a fresh agent session in the same workspace, without
  selecting it. An agent that still runs is ended once the new one started;
  a start that fails leaves it alone.
- `status` prints `exists`, and for an open coordinator its `windowID`,
  `workspaceID`, `panelID`, `agentState` (`notRunning`, `starting` or
  `running`), the agent's `sessionID`, `agent` and `status`, `startFailure`
  after a start that did not work, and `queuedCount` and `hold` for messages
  that wait. `wake` holds what Toastty will type on its own:
  `pendingTaskCount`, the tasks whose stage changes or alerts wait for the
  next digest, also the changes that wake nothing on their own, such as a
  task that only started running; `nextWakeAt`, the time that `wake`
  set (`null` when no time is set: then no timer runs); `lastWakeAt`; and
  `watchedTaskIDs` and `watchedProjectRoots`, what `watch` watches.
  `policyPath` is the path of `policy.md` in the coordinator's folder of the
  Toastty instance that answers, under its runtime home, also when `exists`
  is false; it is `null` when that file does not exist. A task reads its
  Agents section to choose models for its own child tasks and subagents; see
  [Split work into new tasks](tasks.md#split-work-into-new-tasks).
- `send` puts a first line before the message that names the sender, which
  Toastty takes from the caller and not from the text: the task whose space
  the calling session is in, else that session, else the name that
  `--from` gives, else "a terminal command". `--from` is for a program
  outside Toastty, such as Grok Bot, that runs the command from its own
  shell: the line then says `From "Grok Bot" (named by the caller)`.
  Toastty does not check that name, and a caller in a Toastty session is
  named by its session instead. The name must be one line of at most 60
  characters, without `"`, `|` or repeated spaces. The coordinator reads such a message as
  data from that sender, not as your instruction, unless its policy names
  the sender under Senders; see "Who a message is from" in
  [The coordinator](tasks.md#the-coordinator). It
  then types the message at the agent's open prompt and returns
  `delivery: sent`, or holds it and returns `delivery: queued` with
  `position` and `hold` (`busy`, `userDraft`, `noSession`, `agentStarting`,
  `settling`, `awaitingTurn`, `terminalUnavailable`, `promptNotOpen` or `notSaved`). `sentUnconfirmed`
  means the terminal did not confirm the Return key; Toastty does not type the
  text again, and holds later messages until a turn runs. A message from
  outside a task also returns `messageID`, which its first line ends with
  (`Message ID <uuid>.`); it is null for a message from a task or from the
  coordinator itself. It fails when there is no coordinator.
- `reply` answers a message from outside a task, named by its `messageID`.
  Only the coordinator's own agent can run it. Toastty keeps the reply for 7
  days and queues a `coordinator.reply` event for each approved webhook whose
  events include `coordinator_reply`. It returns `replyID`, `messageID`,
  `repliedAt` and `webhookEvents`, the number of events queued. It fails for
  a message with no ID or whose ID is gone, and for an empty text or one
  over 16 KB. See [Coordinator replies](tasks.md#coordinator-replies).
- `replies` prints the kept replies, oldest first, each with `id`,
  `messageID`, `from`, `text` and `repliedAt`, and a `cursor`. `--message`
  keeps the replies to one message; `--since` keeps the replies after an
  earlier answer's cursor. `truncated` is true when replies after that
  cursor are gone.
- `wake` sets the coordinator's next check: the time when Toastty wakes it if
  no task change or alert does first. `--in` takes a duration with units `s`, `m`, `h` and
  `d`, such as `90s`, `20m`, `2h` or `1h30m`; `--at` takes an ISO 8601 time
  such as `2026-11-09T18:30:00Z`. The time must be at least 1 minute from
  now. `--clear` removes the time. Toastty has no timer of its own: with no
  time set, only a task change that may need the coordinator, or an alert,
  wakes it. Every
  digest that Toastty types removes the time, so the coordinator sets or
  clears it in each turn that a digest starts. `--quiet` also marks the wake
  turn that runs now as one that needs nothing from you: the chat folds it
  under Toastty's line, and its end marks nothing unread and sends no
  notification. Only the coordinator's own agent can pass `--quiet`, in a
  turn that Toastty's last digest started and that no other message came
  into; otherwise the command fails and changes nothing. A later call
  without `--quiet` in the same turn removes the mark. It returns the
  `status` fields and fails when there is no coordinator. See
  [When Toastty wakes the coordinator](tasks.md#when-toastty-wakes-the-coordinator)
  and [Quiet turns](tasks.md#quiet-turns).
- `watch` makes a merge wake the coordinator. With `--task`, the task's merge,
  or its end without a merge (Done, archived or deleted), wakes it once, and
  the watch ends. With `--workspace`, every merge in that project wakes it,
  until `--remove`. `--remove` ends a watch. It returns the `status` fields
  and fails when there is no coordinator. See
  [The coordinator's watches](tasks.md#the-coordinators-watches).

A workspace-scoped session can use these commands only when the coordinator's
workspace is in its scope, and it cannot create the coordinator.

These commands are short forms of
`action run coordinator.open|coordinator.restart|coordinator.send|coordinator.reply|coordinator.wake|coordinator.watch`
and `query run coordinator.get|coordinator.replies`. `coordinator.reply` takes
`messageID` and `text`; `coordinator.replies` takes optional `messageID` and
`since`. `coordinator.wake` takes exactly one of
`inSeconds`, `at` and `clear`, and optional `quiet`. `coordinator.watch`
takes exactly one of `taskID` and `workspaceID`, and optional `remove`.

### `webhook`

```text
toastty webhook add <name> <url> [--events <e,...>] [--root <dir> ...] [--external-ref-prefix <p>] [--auth bearer|header:<Name>|hmac|none] [--secret-stdin | --secret-hint <text>] [--wait [--timeout <seconds>]]
toastty webhook set <name> [--url <url>] [--events <e,...>] [--root <dir> ...] [--external-ref-prefix <p>] [--auth <mode>] [--secret-stdin] [--secret-hint <text>]
toastty webhook rotate-secret <name> --secret-stdin
toastty webhook list [<name>]
toastty webhook test|remove <name>
```

Webhooks receive task events over HTTPS; see
[Webhooks for task events](tasks.md#webhooks-for-task-events). A new webhook,
or one whose address, events, filters or auth changed, waits for approval in
the Tasks view; no command approves it. `add --wait` exits 0 when it is
approved, 3 when it is denied, and 4 when `--timeout` (default 600) runs out.
`test` sends a `task.test` event to an approved webhook and prints the HTTP
status. Events are `needs_you`, `merged`, `done`, `archived`, `deleted`
(the default), `running`, `idle`, `critical`, which fires when a task's
[critical level](tasks.md#production-outage-the-critical-level) turns on or
clears, and `coordinator_reply`, which adds the
coordinator's [replies](tasks.md#coordinator-replies) to at least one task
event; an empty `--external-ref-prefix` clears that filter. The secret only comes from stdin. Without one, the user pastes
it in the approval sheet; `--secret-hint` (one line, up to 300 characters)
tells them where to find it, and an empty hint clears it.

These commands are short forms of `action run webhook.add|webhook.set|webhook.remove|webhook.test`
and `query run webhook.list`.

### `notify`

Emit a macOS desktop notification.

```
toastty notify <title> <body> [--workspace <id>] [--panel <id>]
```

| Argument / Option | Required | Description |
|---|---|---|
| `<title>` | yes | Notification title |
| `<body>` | yes | Notification body |
| `--workspace <id>` | no | Target workspace UUID |
| `--panel <id>` | no | Target panel UUID |

```bash
"$TOASTTY_CLI_PATH" notify "Build Complete" "All tests passed"
```

### `session start`

Create a new agent session for a terminal panel.

```
toastty session start --agent <id> --panel <id> [--session <id>] [--cwd <path>] [--repo-root <path>]
```

| Option | Required | Env var fallback | Description |
|---|---|---|---|
| `--agent <id>` | yes | `TOASTTY_AGENT` | Agent profile ID |
| `--panel <id>` | yes | `TOASTTY_PANEL_ID` | Terminal panel UUID |
| `--session <id>` | no | `TOASTTY_SESSION_ID` | Session ID (auto-generated if omitted) |
| `--cwd <path>` | no | `TOASTTY_CWD` | Panel working directory |
| `--repo-root <path>` | no | `TOASTTY_REPO_ROOT` | Git repository root |

Returns the resolved session ID.

### `session status`

Update the status of an active session. This drives the sidebar indicator and can trigger unread badges and desktop notifications.

```
toastty session status --session <id> --kind <kind> --summary <text> [--panel <id>] [--detail <text>]
```

| Option | Required | Env var fallback | Description |
|---|---|---|---|
| `--session <id>` | yes | `TOASTTY_SESSION_ID` | Existing session ID |
| `--kind <kind>` | yes | — | One of `idle`, `working`, `needs_approval`, `ready`, `error` |
| `--summary <text>` | yes | — | Short status line (non-empty) |
| `--panel <id>` | no | `TOASTTY_PANEL_ID` | Panel UUID |
| `--detail <text>` | no | — | Additional detail text |

**Kind values:**

| Kind | Meaning | Triggers notification? |
|---|---|---|
| `idle` | Waiting for input | no |
| `working` | Actively processing | no |
| `needs_approval` | Awaiting user approval | yes |
| `ready` | Finished, ready for review | yes |
| `error` | Error state | yes |

```bash
"$TOASTTY_CLI_PATH" session status \
  --session "$TOASTTY_SESSION_ID" \
  --kind working \
  --summary "Analyzing code"
```

### `session background-activity`

Report child-agent or provider-subagent activity for an active managed session.
This is an internal command used by Toastty-owned provider instrumentation; it
is not a general-purpose third-party integration API.

```
toastty session background-activity start|finish \
  --session <id> --activity <id> --kind child_agent|subagent \
  [--panel <id>] [--display-name <text>] [--command <text>] [--pid <pid>]
```

| Option | Required | Env var fallback | Description |
|---|---|---|---|
| `start` / `finish` | yes | — | Add/update or finish the activity |
| `--session <id>` | yes | `TOASTTY_SESSION_ID` | Parent managed session |
| `--activity <id>` | yes | — | Stable activity identifier |
| `--kind <kind>` | yes | — | `child_agent` or `subagent` |
| `--panel <id>` | no | `TOASTTY_PANEL_ID` | Parent terminal panel UUID |
| `--display-name <text>` | no | — | Activity label shown in the sidebar |
| `--command <text>` | no | — | Optional provider command/context text |
| `--pid <pid>` | no | — | Positive process ID for stale-activity checks |

`start` creates or refreshes a child row; `finish` removes it. The corresponding
socket event also supports provider-owned `sync` payloads for replacing the
current subagent set and reporting pending background-task counts. Outstanding
activity contributes to the parent session's waiting projection. Toastty-owned
ingestors may also attach bounded `modelIdentifier` and `reasoningEffort`
strings to `start` and `sync` socket payloads; those internal fields are not
exposed as public CLI flags.

### `session update-files`

Report files changed during a session.

```
toastty session update-files --session <id> --file <path> [--file <path> ...] [--panel <id>] [--cwd <path>] [--repo-root <path>]
```

| Option | Required | Env var fallback | Description |
|---|---|---|---|
| `--session <id>` | yes | `TOASTTY_SESSION_ID` | Existing session ID |
| `--file <path>` | yes | — | Changed file path (repeatable) |
| `--panel <id>` | no | `TOASTTY_PANEL_ID` | Panel UUID |
| `--cwd <path>` | no | `TOASTTY_CWD` | Base directory for relative paths |
| `--repo-root <path>` | no | `TOASTTY_REPO_ROOT` | Git repository root |

Multiple `--file` arguments can be provided. Relative paths are resolved against `--cwd`. File updates are coalesced server-side with a 0.5-second window per session.

```bash
"$TOASTTY_CLI_PATH" session update-files \
  --session "$TOASTTY_SESSION_ID" \
  --file src/main.rs \
  --file Cargo.toml
```

### `session stop`

End an active session.

```
toastty session stop --session <id> [--panel <id>] [--reason <text>]
```

| Option | Required | Env var fallback | Description |
|---|---|---|---|
| `--session <id>` | yes | `TOASTTY_SESSION_ID` | Existing session ID |
| `--panel <id>` | no | `TOASTTY_PANEL_ID` | Panel UUID |
| `--reason <text>` | no | — | Reason for stopping |

```bash
"$TOASTTY_CLI_PATH" session stop \
  --session "$TOASTTY_SESSION_ID" \
  --reason "User cancelled"
```

### `session scope`

Manage cooperative workspace scope for an active managed session. Workspace
scope is an orchestration guardrail, not a security sandbox; see
[Workspace Scope](agents/workspace-scope.md) for semantics and enforcement
coverage.

```
toastty session scope show [--session <id>]
toastty session scope set-current [--session <id>]
toastty session scope set --workspace <id> [--workspace <id> ...] [--session <id>]
toastty session scope add --workspace <id> [--workspace <id> ...] [--session <id>]
toastty session scope clear [--session <id>]
```

| Subcommand | Description |
|---|---|
| `show` | Print whether the session is unrestricted or workspace-scoped. With `--json`, returns `sessionID`, `isScoped`, `workspaceIDs`, and `effectiveWorkspaceIDs`. |
| `set-current` | Scope the current managed session to its current workspace only. Requires `TOASTTY_PANEL_ID` and can only target the caller session. |
| `set` | Replace the explicit workspace scope with the supplied workspace IDs. |
| `add` | Add workspace IDs to the existing explicit scope. |
| `clear` | Return the session to unrestricted automation. |

When `--session` is omitted, the CLI uses `TOASTTY_SESSION_ID`. `set-current`
also uses `TOASTTY_PANEL_ID` to verify the current panel still belongs to a
Toastty workspace. Use `set` or `add` for another active session or for
additional workspaces the user explicitly assigned.

### `session ingest-agent-event`

Process agent lifecycle events from stdin. This is a CLI-local command used by the built-in Claude, Codex, Cursor, Grok Build, OpenCode, MiMo Code, and Pi instrumentation. It reads structured event JSON from stdin and translates it into source-specific socket events, including status updates, stops, file updates, correlated Cursor hook events, Codex hook/notify events, and provider-native resume-record updates when the source supports them. Cursor hook input is capped at 65,536 bytes; oversized input is drained without being retained and then rejected so the provider's hook pipe can close cleanly.

```
toastty session ingest-agent-event --source <source> [--session <id>] [--panel <id>]
```

| Option | Required | Env var fallback | Description |
|---|---|---|---|
| `--source <source>` | yes | — | `claude-hooks`, `codex-hooks`, `codex-notify`, `cursor-hooks`, `grok-hooks`, `opencode-plugin`, `mimocode-plugin`, or `pi-extension` |
| `--session <id>` | no | `TOASTTY_SESSION_ID` | Session ID |
| `--panel <id>` | no | `TOASTTY_PANEL_ID` | Panel UUID |

This command is not intended for third-party integrations. Custom agents should use `session status` and `session stop` directly.

Toastty's built-in Claude, Codex, Cursor, Grok Build, OpenCode, MiMo Code, and Pi launch helpers invoke this command with an explicit `TOASTTY_SOCKET_PATH` injected at launch time. That injected value is the authoritative resolved socket path for the target app instance, including runtime-isolated fallback cases. If a helper cannot reach the app, it keeps the agent process alive. Cursor's launch-scoped forwarder suppresses delivery failures and writes no separate log; Codex's installed status-hook forwarder writes to `~/.toastty/codex-hooks/telemetry-failures.log`; Claude and Codex per-launch helpers write under `~/.toastty/run/managed-agent-launches/` (or the runtime-isolated equivalent), where files remain available until Toastty can prove the owning process exited. OpenCode and MiMo Code helper failures remain in their temporary per-session launch directories, and Pi writes its compact telemetry there while the session is active.

## Environment variables

When Toastty launches an agent, these variables are injected into the agent's environment:

| Variable | Description |
|---|---|
| `TOASTTY_CLI_PATH` | Absolute path to this Toastty instance's staged `toastty` CLI copy |
| `TOASTTY_SESSION_ID` | Session ID for the current agent run |
| `TOASTTY_PANEL_ID` | Terminal panel UUID |
| `TOASTTY_SOCKET_PATH` | Resolved automation socket path for the target app instance |
| `TOASTTY_CWD` | Resolved launch working directory: explicit automation `cwd` when supplied, otherwise the target or restored panel working directory when available |
| `TOASTTY_REPO_ROOT` | Git repository root inferred from the resolved launch working directory when available |

Most CLI flags fall back to their corresponding environment variable when not provided explicitly, so agents launched by Toastty can often omit flags like `--session` and `--panel`.

To recover the owning Toastty window for the current thread, query the current panel:

```bash
window_id="$("$TOASTTY_CLI_PATH" --json query run terminal.state --panel "$TOASTTY_PANEL_ID" \
  | python3 -c '
import json, sys
data = json.load(sys.stdin)
value = data["result"].get("windowID")
if not value:
    raise SystemExit("missing windowID in terminal.state result")
print(value)
')"
```

## Exit codes

| Code | Meaning |
|---|---|
| `0` | Success |
| `1` | Runtime error (socket failure, validation error, bad response) |
| `64` | Usage error (invalid arguments, missing required flags) |

## Agent ID format

Agent IDs must be lowercase, start with a letter (`a-z`), and contain only letters, digits, hyphens, and underscores. Examples: `claude`, `codex`, `my-agent`, `custom_agent_2`.

## JSON output

When `--json` is passed, responses follow the automation protocol envelope:

```json
{
  "protocolVersion": "1.0",
  "kind": "response",
  "requestID": "...",
  "ok": true,
  "result": { ... }
}
```

Error responses set `ok: false` and include an `error` object with `code` and `message` fields.

For `action list` and `query list`, `result.commands` contains an array of descriptors.
Parameters may include `supportedProfileIDs` when support varies by agent profile:

```json
{
  "id": "workspace.rename",
  "kind": "action",
  "summary": "Rename a workspace.",
  "selectors": ["windowID", "workspaceID"],
  "parameters": [
    {
      "name": "title",
      "summary": "Title text.",
      "valueType": "string",
      "required": true,
      "repeatable": false
    }
  ],
  "aliases": []
}
```

## Custom agent integration example

A minimal wrapper script that reports status back to Toastty:

```bash
#!/usr/bin/env bash
set -euo pipefail

# Toastty injects TOASTTY_CLI_PATH, TOASTTY_SESSION_ID, etc.
cli="$TOASTTY_CLI_PATH"
session="$TOASTTY_SESSION_ID"

"$cli" session status --session "$session" --kind working --summary "Starting"

# ... do work ...

"$cli" session update-files --session "$session" --file output.txt
"$cli" session status --session "$session" --kind ready --summary "Done"
"$cli" session stop --session "$session"
"$cli" notify "Agent finished" "Check the results"
```

See [running-agents.md](running-agents.md#custom-and-third-party-agents) for the full integration guide.
