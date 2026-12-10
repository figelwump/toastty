# Running Agents

Toastty can launch coding agents directly into terminal panels, with built-in session telemetry that drives sidebar status, unread badges, and desktop notifications.

## Quick start

1. If you want to type `codex`, `cdx`, `claude`, `cursor-agent`, `grok`, `opencode`, `mimo`, `mimocode`, `pi`, or supported wrappers directly into Toastty terminals, open the Getting Started panel with the top-bar `Get Started…` button, then use `Toastty > Install Shell Integration…` for automatic setup or copy the panel's manual setup command. Toastty never intercepts Cursor's generic `agent` alias.
2. Toastty automatically exposes eight session-only skills to supported managed Codex, Claude Code, Cursor, Grok Build, OpenCode, MiMo Code, and Pi launches; no skills setup is required. You can also add your own skills under `~/.toastty/skills` (see [User-created skills](#user-created-skills))
3. If you use Codex and want the most complete status updates, choose `Toastty > Set Up Agent Status Hooks…`; it opens the Getting Started panel's Codex hooks section
4. If you want dedicated header buttons, Agent menu entries, command palette results, and optional keyboard shortcuts, open `Agent > Manage Agents...` inside Toastty or use the Getting Started panel's `Open agents.toml` link
5. Uncomment or add a profile in `~/.toastty/agents.toml`
6. Use `Toastty > Reload Configuration` to load the updated profiles without relaunching
7. Click the agent name in the `Agent` menu, top bar, or command palette, or press its keyboard shortcut

Toastty sends the configured command into the focused terminal panel and starts tracking the session automatically.

To hand an agent a piece of work instead, press `Option+Shift+T` from any app and create a task: Toastty starts the agent in a task space of its own, and the shipped skills take the work to a pull request and Merge. See [Your first task](tasks.md#your-first-task).

Automation can also launch managed `codex`, `claude`, `cursor`, `grok`, `opencode`, `mimocode`, or `pi` sessions through
`agent.launch` without an `agents.toml` profile. While `agents.toml` has no
profile, [tasks](tasks.md) also offer the installed built-in agents that take a
first message (Claude Code, Codex, Cursor, Grok Build and Pi), and Toastty
Mobile the installed ones whose sessions it can show. Configure `agents.toml` when
you want manual UI launch entries, shortcuts, custom argv, wrapper shim names,
or custom initial-prompt support. When it has a profile, tasks and Toastty
Mobile use those configured profiles.

The Mac task picker also offers installed [Google Antigravity](tasks.md#google-antigravity).

## agents.toml

Agent profiles live in `~/.toastty/agents.toml`. `Agent > Manage Agents…` and the Getting Started panel's `Open agents.toml` link open the file inside Toastty, creating a commented template first if it does not exist yet. Each TOML table defines one launchable profile:

```toml
[codex]
displayName = "Codex"
argv = ["codex"]
shortcutKey = "c"

[claude]
displayName = "Claude Code"
argv = ["claude"]

[cursor]
displayName = "Cursor"
argv = ["cursor-agent"]

[grok]
displayName = "Grok Build"
argv = ["grok"]

[opencode]
displayName = "OpenCode"
argv = ["opencode"]

[mimocode]
displayName = "MiMo Code"
argv = ["mimo"]

[pi]
displayName = "Pi"
argv = ["pi"]
```

### Fields

Top-level options:

| Option | Default | Description |
|---|---|---|
| `showTopBarButtons` | `true` | Set to `false` to hide dedicated agent launch buttons from the top bar. Agent menu entries, command palette results, keyboard shortcuts, and typed-command shims still work. |

Profile fields:

| Field | Required | Description |
|---|---|---|
| `displayName` | yes | Label shown in the Agent menu, command palette, and top-bar buttons when enabled |
| `argv` | yes | The exact command Toastty executes, as a JSON-style string array |
| `manualCommandNames` | no | For built-in `[codex]` / `[claude]` / `[cursor]` / `[grok]` / `[opencode]` / `[mimocode]` / `[pi]` profiles only, the extra executable basenames Toastty should shim for manual typed wrapper launches. Entries must be basenames with no paths or spaces. Cursor's generic `agent` name is reserved and rejected. |
| `initialPromptPlacement` | no | Set to `"trailing"` only for profiles whose command accepts the first prompt as the final argv argument. Automation `agent.launch initialPrompt=...` uses this to opt custom profiles or shell-helper profiles into prompt passing. |
| `shortcutKey` | no | Single ASCII letter or digit; registers `Cmd+Opt+<key>` |

### Automation launch options

`--workspace <id>`, `--tab <id>`, and `--panel <id>` select the destination.
`--tab` is shorthand for `tabID=<id>`; supply the tab only once.
An explicit panel identifies its workspace and tab. Supplied IDs must agree; invalid or closed targets fail.
Without an explicit workspace, tab, panel, or window, a managed caller uses
its own workspace and tab. In the caller's workspace, an omitted tab also
means the caller's tab. Other explicit workspaces use their selected tab.
A caller without a managed session retains the selected-workspace default.
The destination panel is fixed before launch waits for the terminal to be ready.

The `agent.launch` app-control action accepts optional structured launch
arguments for automation:

- App-control delivery preserves the current AppKit first responder, so a
  background launch does not reroute the user's next physical keystrokes.
  Manual launches from the Agent menu, top bar, command palette, or shortcut use
  the normal focused-target behavior.
- `cwd` must be an existing directory. Toastty starts the terminal command with
  `cd <cwd> && ...`, records the managed session in that directory, and uses it
  for repository-root inference. Pass an absolute path or a `~`-expanded path;
  relative paths are rejected.
- `initialCommands=<command>` runs one or more raw single-line shell snippets
  after `cwd` setup and before the final agent command, in the same shell,
  joined with `&&`. Use this for explicit caller-owned setup such as
  `direnv allow`. A failing initial command stops the later agent command in
  the terminal, but `agent.launch` has already succeeded once the command line
  is delivered. Commands such as `direnv allow` change trust for files in the
  target tree; pass them only when the caller explicitly requested that trust
  change. Structured `env.NAME=value` assignments apply to the final agent
  command, not to `initialCommands`; export values inside `initialCommands` when
  setup commands need them.
- `env.NAME=value` injects caller-provided environment values before Toastty's
  managed launch context. Environment keys must use shell variable syntax,
  values must not contain NUL bytes, and duplicate definitions across
  `env.NAME`, `env`, and `environment` payloads are rejected. Toastty also
  rejects exact-key collisions with its managed context and provider
  instrumentation keys: `TOASTTY_SESSION_ID`, `TOASTTY_PANEL_ID`,
  `TOASTTY_SOCKET_PATH`, `TOASTTY_CLI_PATH`, `TOASTTY_CWD`,
  `TOASTTY_REPO_ROOT`, `TOASTTY_AGENT`, `TOASTTY_SKILLS_ROOT`,
  `TOASTTY_USER_SKILLS_ROOT`, `TOASTTY_MANAGED_AGENT_SHIM_BYPASS`,
  `CODEX_TUI_DISABLE_KEYBOARD_ENHANCEMENT`, `CODEX_TUI_RECORD_SESSION`,
  `CODEX_TUI_SESSION_LOG_PATH`, and `TOASTTY_PI_TELEMETRY_LOG_PATH`.
- `model=<value>` makes an explicit, action-local model selection for Codex,
  Claude Code, Cursor, Grok Build, OpenCode, MiMo Code, or Pi. Omit it to use the
  exact configured profile argv and any provider defaults. Toastty translates
  an explicit value to `--model` for each provider.
- `reasoningEffort=<value>` makes an explicit, action-local reasoning selection
  for Codex (`--config model_reasoning_effort=<TOML string>`), Claude Code
  (`--effort`), Grok Build (`--reasoning-effort`), or Pi (`--thinking`). OpenCode
  and MiMo Code do not support this parameter; Toastty rejects the whole launch
  before changing the target panel or managed-session state and never maps it to an OpenCode-family `variant`.
- `initialPrompt` appends the first prompt as a trailing argv argument only when
  the resolved profile supports it. Blank values are ignored; nonblank prompts
  must not contain NUL bytes and are limited to 65,536 UTF-8 bytes.

Model and reasoning values are syntax-checked without a built-in catalog: each
must be nonblank, no more than 256 UTF-8 bytes, contain no control characters,
and not begin with `-`. The provider CLI remains authoritative for whether a
delivered model or reasoning value exists and is valid upstream. Explicit
selections replace equivalent, safely parseable settings already present in a
configured profile while preserving unrelated flags and Toastty's managed
instrumentation. Toastty fails the launch clearly when a wrapper, executable,
or equivalent flag shape is ambiguous instead of risking a conflicting argv.
The live `agent.launch` action descriptor advertises `supportedProfileIDs` on
both parameters so automation can feature-detect this support.

To create a terminal in the background, use `activate=false` with
`workspace.split.right` (or another split direction) or `workspace.tab.create`.
Split actions accept `--workspace`, `--tab`, and an optional `--panel` that
identifies the panel to split. Without a panel, they split the target tab's
focused slot. Managed callers use the same workspace and tab defaults as
`agent.launch`. Tab creation accepts a workspace or window target and defaults
to the managed caller's workspace.

Both creation paths return `workspaceID`, `tabID`, and the new terminal's
`panelID`. Check that the response succeeded, then pass those IDs to
`agent.launch`. Do not find the new terminal by reading the current UI selection.

```bash
created=$("$TOASTTY_CLI_PATH" --json action run workspace.split.right \
  --workspace "$workspace_id" --tab "$tab_id" activate=false) || exit 1
printf '%s' "$created" | jq -e '.ok == true' >/dev/null || exit 1

"$TOASTTY_CLI_PATH" --json action run agent.launch \
  --workspace "$(printf '%s' "$created" | jq -r '.result.workspaceID')" \
  --tab "$(printf '%s' "$created" | jq -r '.result.tabID')" \
  --panel "$(printf '%s' "$created" | jq -r '.result.panelID')" \
  profileID=codex
```

`activate=false` preserves the selected tab, panel focus, and right-panel focus.
The default, `activate=true`, selects the new tab or focuses the new panel within
the target workspace. Neither setting selects another workspace or window.
`agent.launch` always preserves selection and keyboard focus. A new terminal can
take time to start; launch waits briefly for its shell prompt and fails if the
terminal is still unavailable or busy. Preserve that error and retry the same
panel when appropriate. Never redirect a failed launch to a different panel.

Built-in Codex, Claude, Cursor, Grok, and Pi automation launches support
`initialPrompt` when the resolved argv is exactly one direct first-party
command (`codex`, `cdx`, `claude`, `cursor-agent`, `grok`, or `pi`). Implicit automation
profiles for `codex`, `claude`, `cursor`, `grok`, and `pi` also support it when no
`agents.toml` profile exists. Profiles with extra arguments,
subcommands, wrappers, shell helpers such as `argv = ["scodex"]`, and custom
profiles such as `[gemini]`, must declare
`initialPromptPlacement = "trailing"` before `initialPrompt` is accepted. Direct
Pi profiles need no explicit setting to start a session from Toastty Mobile.
Pi treats a positional message that begins with `@` as a file input, including
after `--`; this follows Pi's CLI syntax.
When the prompt begins with `-` and the profile's command
is a first-party one (`codex`, `cdx`, `claude`, `cursor-agent`, `grok`, or `pi`, with or
without configured arguments), Toastty inserts the standard `--` option
boundary, so prompt text is not mistaken for a CLI flag. For a wrapper or
custom command Toastty cannot know the boundary and passes the prompt as
written; a session started from Toastty Mobile refuses such a message
instead.

### Profile ID rules

The TOML table name (the value in `[brackets]`) becomes the profile's internal ID. IDs must be lowercase, start with a letter, and contain only `a-z`, `0-9`, `-`, and `_`.

IDs are used in session telemetry, the automation socket protocol, and — critically — to decide whether Toastty applies agent-specific instrumentation at launch time.

### Shortcut conflicts

If two agent profiles share the same `shortcutKey`, or an agent shortcut conflicts with a terminal-profile shortcut, Toastty disables the conflicting binding and logs a warning on startup or config reload.

## Well-known profile IDs

Toastty recognizes seven well-known profile IDs that receive first-party instrumentation: `codex`, `claude`, `cursor`, `grok`, `opencode`, `mimocode`, and `pi`. Any other ID launches the configured command without agent-specific wiring.

### How matching works

The special handling is keyed on **the profile ID (table name)**, not on the command in `argv`. This is an important distinction:

```toml
[codex]                      # gets Codex instrumentation (ID is "codex")
argv = ["codex"]

[codex]                      # still gets Codex instrumentation (ID is "codex")
argv = ["/usr/local/bin/my-codex-wrapper"]

[my-codex]                   # no special handling (ID is "my-codex")
argv = ["codex"]
```

The profile ID is stored as an `AgentKind` internally. When a launch resolves to `AgentKind.codex`, `AgentKind.claude`, `AgentKind.cursor`, `AgentKind.grok`, `AgentKind.opencode`, `AgentKind.mimocode`, or `AgentKind.pi`, Toastty activates the corresponding instrumentation path. When the ID is anything else, the command runs as-is with only the base session context injected.

Configured profiles appear in the `Agent` menu, as top-bar buttons, and in the command palette as `Run Agent: <Display Name>`. Add `showTopBarButtons = false` before any profile table to keep configured agent launch buttons out of the top bar while preserving the menu, command palette, and shortcuts.

### Wrapper-compatible launch commands

Built-in Claude, Cursor, OpenCode, MiMo Code, and Pi instrumentation also works when the configured
command uses a wrapper or prefix command and the actual agent command still
appears as its own `argv` element in a recognized launch shape. Codex uses the
same rule for its existing fallback instrumentation, but injects its managed
skills profile flag only when it can prove the exact Codex executable insertion
point without crossing a `--` boundary. Opaque wrapper or subcommand shapes still
launch with fallback telemetry and without Toastty skills instead of risking a broken command. For predictable
manual tracking of those wrapper executables when you type them into a Toastty
terminal, declare the wrapper basename in `manualCommandNames`. When that field
is present on a built-in profile, Toastty uses that explicit list for the
profile's extra manual wrapper shims instead of inferring additional wrapper
names from `argv[0]`.

Examples:

```toml
[codex]
displayName = "Codex"
argv = [
  "agent-safehouse",
  "--workdir=/Users/name/src/project",
  "codex",
  "--dangerously-bypass-approvals-and-sandbox",
]
manualCommandNames = ["agent-safehouse"]

[claude]
displayName = "Claude Code"
argv = [
  "run-sandboxed.sh",
  "claude",
  "--dangerously-skip-permissions",
]
manualCommandNames = ["run-sandboxed.sh"]

[cursor]
displayName = "Cursor"
argv = [
  "agent-safehouse",
  "cursor-agent",
]
manualCommandNames = ["agent-safehouse"]

[opencode]
displayName = "OpenCode"
argv = [
  "agent-safehouse",
  "opencode",
]
manualCommandNames = ["agent-safehouse"]

[mimocode]
displayName = "MiMo Code"
argv = [
  "agent-safehouse",
  "mimo",
]
manualCommandNames = ["agent-safehouse"]

[pi]
displayName = "Pi"
argv = [
  "agent-safehouse",
  "pi",
]
manualCommandNames = ["agent-safehouse"]
```

Toastty inserts its agent-specific flags or environment after resolving the actual
`codex`, `claude`, `cursor-agent`, `opencode`, `mimo` / `mimocode`, or `pi` command in those
examples, not after the wrapper binary.

If you prefer shell helpers, menu launches can also target a shell function or
wrapper script directly:

```toml
[codex]
displayName = "Codex"
argv = ["scodex"]
```

That launches from the Agent menu because Toastty sends the rendered command to
your shell. Because Toastty cannot resolve an opaque shell function to a safe
Codex executable before launch, it skips the managed skills profile injection
and keeps fallback telemetry. See the manual-command shim section below for the
additional limitation on typing shell functions directly.

### What `codex` enables

When the profile ID is `codex`, Toastty:

1. **Automatically enables eight Toastty skills only for the managed process**. Toastty populates a Toastty-owned plugin cache at `$CODEX_HOME/plugins/cache/toastty/toastty/` (installed through the local Codex CLI against a throwaway Codex home, digest-verified, then swapped in atomically), writes a Toastty-owned profile overlay at `$CODEX_HOME/toastty-managed.config.toml` that enables that cached plugin, and injects `--profile toastty-managed` after the resolved Codex executable. This activates `toastty-capabilities`, `toastty-coordinator`, `toastty-open-markdown`, `toastty-read-terminal`, `toastty-scratchpad`, `toastty-send-diagnostics`, `toastty-task-merge`, and `toastty-task-start` for exactly the flagged process across direct `codex`/`cdx`, resume, fork, and documented wrapper-prefix launch shapes. The overlay's exact full-line Toastty marker establishes ownership wherever it appears; Codex may prepend profile settings, which Toastty preserves along with unrelated TOML content. An existing file without that marker is treated as foreign and is never overwritten. Cache receipts verify the installed plugin bytes but do not determine profile ownership. The user's `config.toml` is never written, and ordinary Codex sessions see no Toastty skills. Injection fails open with no skills when the caller already passes a `--profile` or `-p` flag, when the argv shape is opaque, or when the launch sets a `CODEX_HOME` different from the one Toastty provisioned. Provisioning is fail-open and capped at four seconds; verified installs are reused on later launches through cheap byte checks against receipts under `~/.toastty/agent-plugins/codex/`. A changed bundled version installs immediately, even while other Codex sessions run; existing processes pick up the change after restart. Restored sessions prepare the current bundle before their resume command is submitted, fall back to an older verified cache (reported as stale) when a refresh fails, and launch without skills when nothing verifies. The first provisioning after updating from an older Toastty also removes the retired marketplace-based install through Codex, and surgically deletes the retired mechanism's disabled `toastty:*` `[[skills.config]]` entries from the user's `config.toml` (they would otherwise silently suppress the profile-delivered skills), preserving every other line and writing a timestamped backup under `~/.toastty/agent-plugins/codex/` first. `Toastty > Manage Toastty Skills…` shows delivery statuses for Codex and the shared Claude Code/Cursor/Grok/Pi/OpenCode/MiMo Code card, all eight skill summaries, your user-created skills, manual duplicate guidance, plus Codex status and a Repair control.
2. **Uses installed Codex status hooks when available**. `Toastty > Set Up Agent Status Hooks…` installs a stable Toastty-owned forwarder at `~/.toastty/codex-hooks/forwarder.sh` and adds it to `~/.codex/hooks.json`. Codex may ask you to review and trust that command once; Toastty does not bypass Codex hook trust by default. Skills provisioning never adds, removes, or changes hooks.
3. **Routes Codex hook JSON** through `toastty session ingest-agent-event --source codex-hooks` for `SessionStart`, `UserPromptSubmit`, `PermissionRequest`, `PreToolUse`, `SubagentStart`, `SubagentStop`, and `Stop`. These events drive **Working**, actionable **Needs approval**, **Ready**, native resume metadata, and Codex collaboration-agent rows for managed Codex sessions. A recognized `PreToolUse` spawn event also captures the delegated task name and any plaintext description Codex exposes. Newer Codex builds leave the task name readable but may provide the message as opaque ciphertext, which Toastty discards. When session recording context shows Codex is using an auto-reviewer through `approvals_reviewer`, Toastty suppresses the matching auto-reviewed approval prompt instead of surfacing it as a user approval. When the reviewer field is omitted in a resumed session, Toastty treats the permission request as ambiguous instead of immediately showing **Needs approval**.
4. **Creates a notification script when hooks are unavailable** that pipes Codex notification payloads into `toastty session ingest-agent-event --source codex-notify` as a compatibility completion path.
5. **Injects Codex config for the notification fallback** with `-c notify=["/bin/sh", "<script-path>"]` to route notify events through that script.
6. **Enables session recording** by setting `CODEX_TUI_RECORD_SESSION=1` and `CODEX_TUI_SESSION_LOG_PATH=<path>`, and permits Codex enhanced keyboard reporting with `CODEX_TUI_DISABLE_KEYBOARD_ENHANCEMENT=0` so fullscreen selections can receive `Cmd+C`. The explicit value overrides the disabling setting inherited from older managed sessions. Codex owns its keyboard-mode setup and exit cleanup; existing sessions must restart after updating Toastty.
7. **Starts local session watchers**. Toastty polls the durable per-launch TUI session log (every 250 ms) for Codex root-turn and auto-review approval context; when hooks are unavailable, that log also provides the compatibility status fallback. A Codex `PermissionRequest` hook can precede automatic review. If its approval context is missing or its reviewer is unknown, Toastty keeps the request pending and does not send approval alerts merely because time passed. Approval alerts require context that confirms human review. After Codex reports native resume metadata, Toastty separately watches that session's native rollout JSONL for collaboration-agent lifecycle and the spawn-tool-to-child-agent identity mapping. When hooks are installed, hooks remain authoritative for collaboration lifecycle, while rollout events provide correlation metadata and a task-label fallback. Toastty joins that mapping with available `PreToolUse` metadata regardless of arrival order. When hooks are unavailable, the rollout watcher also provides the compatibility collaboration-lifecycle fallback.
8. **Filters Codex thread metadata** so spawned subagent hook or notify completions do not clear the parent session's **Working** state. Codex `Stop` hooks must match the latched root thread or root turn before they can mark a managed session **Ready**; `Stop` hooks do not establish the root identity by themselves. For sessions tracked by hooks, pressing Esc or Ctrl-C keeps the current status until Codex confirms the outcome. A `turn_aborted` event in the native rollout for the current root turn sets the session to **Idle**.
9. **Logs helper delivery failures**. The installed Codex hook forwarder writes failures to `~/.toastty/codex-hooks/telemetry-failures.log`; fallback notify helper failures go to `telemetry-failures.log` inside the durable per-launch artifacts directory.

Computer Use requests app access through MCP elicitation. When Codex shows its
app approval menu in the terminal, Toastty uses that menu to show the task in
**Needs you**. Use the Codex menu to answer the request.

To remove Toastty's Codex state by hand (for example after deleting the app),
delete the plugin cache subtrees under `$CODEX_HOME/plugins/cache/toastty/` and
`$CODEX_HOME/plugins/cache/toastty-user/`, the `toastty-managed.config.toml`
overlay, and the receipts under `~/.toastty/agent-plugins/codex/`. All of it is
inert for ordinary Codex sessions, and the next managed launch simply
re-provisions whatever is missing; hooks, the user's `config.toml`, unrelated
Codex state, and all globally or repository-locally installed skills are never
part of Toastty's skill state.

Toastty shows one nonblocking notice the first time it successfully provides
skills to each agent. Its `View Skills…` button opens the shared skills sheet
(`Toastty > Manage Toastty Skills…`), which lists built-in and user skills,
explains each agent's delivery model, and provides Codex status and repair
controls. It does not inspect or modify `~/.codex/skills`,
`~/.claude/skills`, `~/.cursor/skills`, or `~/.agents/skills`; if old unnamespaced Toastty skills
appear alongside the `toastty:` entries, remove those global copies manually.

Typed `cdx` launches use the same Codex instrumentation path as typed `codex`
launches when Toastty's managed command shims are enabled.

### What `claude` enables

When the profile ID is `claude`, Toastty:

1. **Adds the eight Toastty skills without installing into Claude's user state**. Toastty stages an immutable validated plugin copy and passes it to supported managed launches with an additive `--plugin-dir`. When user-created skills are accepted, Toastty passes a second additive `--plugin-dir` pointing at the immutable user-skills snapshot; user-plugin failures never affect the shipped Toastty skills. Existing user `--plugin-dir` arguments remain in place. After an app update, restored sessions stage the current bundle before the resume command is submitted. If staging fails or the launch shape is opaque, Claude still launches without Toastty skills.
2. **Creates a hook script** that calls `toastty session ingest-agent-event --source claude-hooks`
3. **Resolves existing Claude settings** — if the profile's `argv` includes `--settings`, Toastty reads and merges with those settings rather than replacing them
4. **Injects lifecycle hooks** into the merged Claude settings JSON under `hooks`:
   - `SessionStart` — captures Claude's native session ID, transcript path, and working directory for restored-session resume. A `compact` start, including Claude's idle compaction, continues the same conversation, so it refreshes this metadata without resetting the paired-device conversation feed or closing its open prompt
   - `UserPromptSubmit` — fires when the user submits a prompt
   - `Stop` — fires when Claude stops
   - `StopFailure` — fires in place of `Stop` when an API error (rate limit, overload, authentication, output limit) ends the turn. Toastty shows **Error** with Claude's error text and ends the turn, so the next message can be typed
   - `PostToolUse` — tracks launched subagents and named teammates with available metadata; child tool completion clears that child's approval
   - `PostToolUseFailure` — clears completed child approvals and question requests
   - `SubagentStart` — tracks Workflow children and resumes known teammates
   - `SubagentStop` — removes completed Claude subagent rows
   - `TeammateIdle` — removes an idle teammate's active row when Claude supplies its agent ID
   - `PreToolUse` (wildcard matcher) — fires before any tool use. A main-agent tool call shows **Working**. A tool call from an agent that Toastty does not track shows **Working** only during a main turn; see below
   - `PermissionRequest` (wildcard matcher) — fires on permission requests
   - `Notification` (wildcard matcher) — fires on Claude notifications; Toastty currently maps `idle_prompt` to **Ready** (except after a failed turn, whose **Error** stays until the next turn), `permission_prompt` to **Needs approval**, and `elicitation_dialog` to **Needs approval**
5. **Adds one auto mode entry** to `autoMode.environment` in the merged settings, after the profile's own entries. It tells Claude Code's auto mode check that an approval or a decision in the coordinator's message to a task is yours; see [Approvals and decisions from the coordinator](tasks.md#approvals-and-decisions-from-the-coordinator). For the coordinator's session only, it also adds one entry to `autoMode.allow`, which allows an approval of a production outage recovery that your policy covers; see [Your policy and the permission check](tasks.md#your-policy-and-the-permission-check). Your own `autoMode` settings stay in force
6. **Writes a private process-lifetime settings file** and passes `--settings <path>` to Claude

These hooks report state changes that Toastty translates into sidebar status (working, needs approval, ready). `SessionStart` also persists Claude native resume metadata so restored managed Claude panels can run `claude --resume <session-id>` instead of starting a fresh session. Non-actionable notifications such as `auth_success` are ignored.
When the helper script cannot deliver a hook event back to Toastty, it appends the CLI error to `telemetry-failures.log` inside the durable per-launch artifacts directory, but still exits successfully so Claude keeps running. Toastty keeps the directory available for the owning Claude process and removes it only after the session is inactive and that process is proven to have exited.

### What `cursor` enables

When the profile ID is `cursor`, Toastty:

1. **Adds skills and hooks without changing Cursor's user configuration.** Toastty passes the immutable shipped plugin to `cursor-agent` with an additive `--plugin-dir`; accepted user-created skills arrive through a second plugin directory. Caller-provided `--plugin-dir` arguments remain in place. Toastty does not edit `~/.cursor/hooks.json`, install a global Cursor plugin, or change `~/.cursor/cli-config.json`. If staging fails, or Toastty cannot identify a direct `cursor-agent` launch or one unambiguous `cursor-agent` executable inside a supported wrapper, Cursor launches without Toastty's plugin.
2. **Reports documented local lifecycle events.** The launch-scoped plugin forwards `sessionStart`, `beforeSubmitPrompt`, `afterAgentResponse`, `preToolUse`, `postToolUseFailure`, `stop`, and `sessionEnd` events through `toastty session ingest-agent-event --source cursor-hooks`. The forwarder is inert unless the complete Toastty managed-session context is present and identifies the launch as Cursor. Delivery failures are ignored so a sidebar outage cannot block Cursor. `beforeSubmitPrompt` and `afterAgentResponse` also forward prompt and final response text for the conversation feed shown to paired devices; see [Privacy and Local Data](privacy-and-local-data.md).
3. **Correlates completion to the active local turn.** Toastty uses `sessionStart` to establish the root conversation and a matching prompt event to identify the current generation. Interactive Cursor CLI 2026.09.10-fd3934a was observed sending the initial prompt event before startup; Toastty retains the latest early prompt and applies it only when startup confirms the same conversation. A matching stop or session-end event cancels the pending prompt. A `stop` event can mark the session **Ready**, **Idle**, or **Error** only when it matches that active identity; a stray or child completion cannot clear newer work. Tool failures remain **Working** because Cursor can continue after them. If a matching conversation ends while a turn is still active, Toastty returns the session to **Idle / Stopped** without claiming that the turn completed.
4. **Does not invent an approval signal.** Cursor's current hook contract exposes interception points before tools run, but no event that proves its UI is waiting for user approval. Toastty therefore reports Cursor's **Working**, **Ready**, and **Error** lifecycle but never maps a pre-tool event to **Needs approval**.
5. **Treats Cursor Cloud handoff as a boundary.** In Cursor's interactive CLI, a prompt whose first non-whitespace character is `&` requests a Cloud Agent. Toastty marks the local session **Idle / Handed off to Cursor Cloud** after the matching local turn stops; it cannot show remote progress, approval state, or completion because the launched Cloud Agent does not inherit the local plugin, hooks, or Toastty socket. Follow that work in Cursor's Cloud Agents interface. Toastty does not claim that remote work completed locally.

Toastty does not currently persist Cursor's native chat ID or synthesize a
`cursor-agent --resume` command when restoring a panel. Restoring the Toastty
layout starts the configured Cursor profile normally.

Install or repair the official Cursor CLI with Cursor's published installer,
then authenticate and verify the account:

```bash
curl https://cursor.com/install -fsS | bash
cursor-agent login
cursor-agent status
```

Use `cursor-agent update` to request the newest CLI build and
`cursor-agent logout` to remove its stored login. Toastty's integration itself
has no global Cursor state to uninstall: remove the `[cursor]` profile from
`~/.toastty/agents.toml` and reload configuration. If you also remove the
official CLI, first verify that `~/.local/bin/agent` and
`~/.local/bin/cursor-agent` point into `~/.local/share/cursor-agent/`, then
remove only those installer-owned links and directory. That broader removal is
separate from Toastty and should not remove `~/.cursor/` user settings.

### What `opencode` and `mimocode` enable

When the profile ID is `opencode` or `mimocode`, Toastty:

1. **Creates a temporary OpenCode-compatible plugin** inside the per-session launch artifacts directory. Toastty does not write to `.opencode`, `.mimocode`, or global provider config files.
2. **Injects the plugin through provider config content**. OpenCode launches receive `OPENCODE_CONFIG_CONTENT`; MiMo Code launches receive `MIMOCODE_CONFIG_CONTENT`. If a launch environment already sets the matching config-content variable, Toastty does not overwrite it and launches without status instrumentation.
3. **Adds the eight Toastty skills through the same config content**. Toastty extends that JSON blob with a `"skills": {"paths": [...]}` entry (plain absolute paths, never `file://`) pointing at the same staged shipped-skills tree used for Claude's `--plugin-dir` and, when user-created skills are accepted, the same staged user-skills snapshot — no new staging, caches, or config files. Because opencode and mimocode replace the `skills` object wholesale across config layers rather than merging it, a user's own `skills.paths` entries in global or project config are shadowed for the duration of a managed session (the `plugin` and `instructions` arrays in the same blob still merge normally). A discovered skill of the same name elsewhere in opencode/mimocode's discovery locations can win or lose against Toastty's injected copy nondeterministically, run to run. This collision is real in practice: repositories that mirror the shipped skills into `.agents/skills` (Toastty's own repos do), or home-level copies such as `~/.agents/skills/toastty-scratchpad`, collide with the injected set by name — harmless when the copies carry the same content, unpredictable when they diverge. The skills sheet's duplicate guidance covers removing stale copies. MiMo Code also auto-discovers project `.opencode/skills`, `.claude/skills`, `.agents/skills`, and `.mimocode/skills`, plus those same four directories and `~/.codex/skills` under `$HOME`, independent of anything Toastty injects.
4. **Reports status through** `toastty session ingest-agent-event --source opencode-plugin` or `--source mimocode-plugin`. Toastty maps `session.status`, `session.idle`, `permission.asked`, `permission.replied`, and `session.error` into sidebar **Working**, **Ready**, **Needs approval**, and **Error** states.
5. **Tracks direct provider sub-sessions** after the root session identity is known. Direct children appear as sidebar child rows, receive model updates from their own assistant-message metadata, and are removed on child or root termination. Nested descendants are intentionally not projected onto the root. Recognized effort-named model variants such as `low`, `medium`, `high`, and `xhigh` appear as reasoning effort; arbitrary custom variant names are omitted instead of being presented as an effort level.
6. **Captures native resume metadata** when plugin hooks expose a provider session ID. An explicit `--session` / `-s` launch argument seeds an initial root-identity hint, which the first root message or root-creation event confirms or replaces; fresh launches claim the same identity from those hooks. The plugin writes a Toastty-owned per-session marker under `~/.toastty/managed-agent-resume/` (or `<runtime-home>/managed-agent-resume/` for isolated runs) and reports only the native session ID, marker path, and working directory back to Toastty.
7. **Logs helper delivery failures** to `telemetry-failures.log` inside the temporary launch artifacts directory. The plugin logs event type, session context, exit status, and CLI stderr; it does not write full provider event payloads to the failure log.

Capability evidence: `docs/plans/evidence/opencode-session-scoped-skills-2026-08-05.md` and `docs/plans/evidence/mimo-session-scoped-skills-2026-08-05.md`.

Typed `opencode`, `mimo`, and `mimocode` launches use the same instrumentation path when Toastty's managed command shims are enabled. The built-in `mimocode` shim falls back to the real `mimo` executable when no `mimocode` executable exists on `PATH`.

### What `pi` enables

When the profile ID is `pi`, Toastty:

1. **Injects a bundled Toastty-owned Pi extension** with `--extension <toastty-pi-extension.js>`. Toastty does not install files into Pi's user extension directories.
2. **Adds the eight Toastty skills through repeatable `--skill` flags**. Toastty inserts `--skill <shipped skills tree>` and, when user-created skills are accepted, `--skill <user skills snapshot tree>` at the same insertion point as its extension flag — the same staged trees used for Claude's `--plugin-dir`, no new staging. Injection is skipped, fail open, when the caller's argv already contains `--no-skills` or `-ns`, or when the launch shape is opaque; a caller-supplied `--skill` flag is left in place and Toastty's own flags are additive. Pi auto-discovers skills from `<cwd>/.pi/skills`, `.agents/skills` in `cwd` and every ancestor directory up to the enclosing git root, `$PI_CODING_AGENT_DIR/skills` (default `~/.pi/agent/skills`), and `~/.agents/skills`; a same-named discovered skill silently wins over an injected `--skill`, with no visible diagnostic in non-interactive mode. Pi also only surfaces injected (and discovered) skills to the model when the `read` tool is enabled — a `--tools` allowlist that omits `read` makes them invisible even though they still loaded.
3. **Preserves user extensions**. User-provided `--extension` / `-e` arguments remain in `argv`; Pi treats extensions as additive, so Toastty adds its extension alongside them.
4. **Respects Pi extension opt-out flags**. If `--no-extensions` or `-ne` appears before `--`, Toastty does not inject its Pi extension for that launch.
5. **Reports compact telemetry** through `toastty session ingest-agent-event --source pi-extension`, covering the submitted prompt, final assistant summary, semantic tool-call progress, tool errors, and changed-file paths when Pi exposes them. Successful tool results update changed-file metadata without replacing the sidebar with generic `Finished ...` messages.
6. **Captures native resume metadata** from Pi's extension context, including the native session ID, session file path, and working directory.
7. **Tracks the standard Pi `subagent` extension when it is observable**. Single and parallel invocations create one child row per unambiguous task and add the model reported by Pi's streamed result metadata. Sequential chains reuse one row for the currently reported step so future steps are not shown as concurrently running. Pi's standard result contract does not expose a child thinking level, so Toastty does not infer one. Other custom subagent tools remain untracked unless they emit the same exact lifecycle metadata.
8. **Avoids prompt and tool-output forwarding**. The extension records bounded metadata only and is a no-op outside Toastty when required `TOASTTY_*` environment variables are absent.

Capability evidence: `docs/plans/evidence/pi-session-scoped-skills-2026-08-05.md`.

### What `grok` enables

Grok Build integration was validated against the installed CLI version 1.0.46.
For a direct `grok` command or an `env` prefix containing assignments followed
by `grok`, Toastty adds `--no-leader` unless it is already present. This keeps
Grok's backend in the launched process with that panel's environment. Opaque
wrappers, explicit leader options, a relative `GROK_HOME`, or a symlinked Grok
home or hooks directory launch without Toastty hooks. Hook preparation failures
also leave the agent launch available.

Toastty adds a per-launch `$GROK_HOME/hooks/toastty-<session-uuid>.json` symlink to
`hooks.json` in its private durable launch directory. `GROK_HOME` defaults to
`~/.grok`. Existing hooks and settings files are preserved. Each generated hook
checks the exact Toastty session ID and producer PID against the recorded owner
before forwarding events; skipped events are drained so other sessions and
nested Grok processes can continue normally.

Toastty also copies its eight built-in skills and your accepted user skills into
the private launch directory. Grok discovers these through its workspace-user
directory, selected by `XAI_ROOT` and `XAI_USER` for that process. The launcher
preserves either variable if already set and skips skill delivery for that
launch. Grok's tools inherit these variables too. It does not change Grok's home,
global configuration, or project files.
Ordinary Grok sessions receive no added skills. Grok's folder-trust gate still
applies. Project skills keep their native priority, and disabled skills stay
disabled. `TOASTTY_SKILLS_ROOT` points to the launch's copy of the built-in skills.

This discovery method was verified with Grok 1.0.46. Its interactive command
does not accept `--plugin-dir`; that flag belongs to the noninteractive backend.
The workspace-user discovery variables are an upstream compatibility dependency
and must be checked when Grok changes. A skill-copy failure leaves status hooks
available. Restored sessions prepare a new copy; running sessions retain their
own files until their process exits.

Prompt and tool hooks report **Working**. Tool names supply activity labels such
as “Reading files,” “Searching code,” and “Running a command”; after the tracked
tools finish, the detail returns to “Responding to your prompt.” Toastty uses
native tool-call IDs because Grok tool hooks can omit the prompt ID. Command
arguments, file contents, and tool output are not displayed in these labels.
Permission notifications report **Needs approval**, with the tool category when
available, and failure or cancellation hooks report **Error** or
**Stopped**. `Stop` reports provisional **Waiting**, because user stop hooks can
continue the turn. A later idle notification confirms **Ready**; Grok's upstream
idle notification delay defaults to 60 seconds. Idle notifications preserve a
previous error or cancellation rather than replacing it with Ready.

Accepted root-session hooks capture the native session ID and transcript path
for restore with `grok --resume <session-id>`. Existing user `--resume` arguments
(UUIDs or titles), `--continue`, and `--fork-session` arguments remain intact.
Toastty does not project Grok transcripts to remote clients. Cleanup follows
the owner process rules below and removes
the external link only while its literal target still matches the owned
launch's `hooks.json`.

## Worktree tasks

A task can move into its own Git worktree without a handoff. The shipped
`toastty-task-start` skill tells managed agents how: when you tell an agent in
a task to implement the work, it runs `toastty task start-work` and ends its
turn. Toastty then works through these steps, saving each one so that Retry
continues where a failure stopped:

1. It fetches the base, the remote's default branch unless the agent passed
   `--base`, and pins the commit that the fetch returned. Starts from the same
   repository take turns at this step, so they never read each other's
   `FETCH_HEAD`.
2. It adds the worktree next to the repository's main checkout, named
   `<repository>-<slug>`, on the branch `<prefix>/<slug>`. A name that is taken
   locally or on the remote gets `-2`, `-3` and so on.
3. It runs the project's `create_hook` from `~/.toastty/tasks.toml` in the
   worktree.
4. When the agent's turn ends, it forks the Codex or Claude Code conversation
   into a new terminal tab of the same task space, working in the worktree.
5. Once the fork reports a conversation of its own, it closes the old session's
   pane. The old session stays if someone typed into it after the move began,
   if it started new work, or if the fork does not start within 60 seconds.

Other agents start fresh in the worktree with the task text, and their old
session stays. An agent can also split agreed work into new tasks that start in
their own worktrees with `toastty task create --start-work`. See
[Tasks](tasks.md#work-in-a-git-worktree) for the commands and settings.

The task's agent completes required review and automated checks and publishes a
PR for the user's testing. A ready PR does not authorize merging.

The user accepts the reviewed version with **Merge** on the task. Toastty then
sends the task's agent `Use the toastty-task-merge skill.`, unless the
project's `merge_skill` or `merge_prompt` in `~/.toastty/tasks.toml` says
otherwise. The shipped
`toastty-task-merge` skill checks review threads, merge prerequisites, tasks that
must land first, and CI, then runs `toastty task merge`, or reports what blocks
the merge. Saying "merge it" in the session runs the same skill. See
[Tasks](tasks.md#merge-a-task) for the whole flow.

### Merging a task's pull request

A task space that has a task record and a pull request shows the Merge button.
Its Merge goes through the task: the agent checks the pull request first unless the
project sets `merge = "direct"`, Toastty always cleans up after the merge, and
the arrow menu offers **Merge Without Checks** and **Archive Task…** instead of
the modes below. See [Tasks](tasks.md#merge-a-task).

Without a pull request, a task that is Ready for review offers a green
**Complete Task** button. After you confirm, Toastty marks the task Done,
closes its task space and ends the agent sessions there. Any worktree stays.
See [Finish without a pull request](tasks.md#finish-without-a-pull-request).
Active work or a reply request takes priority over an earlier ready mark.
At other stages, the header offers **Archive Task…**.
Archive remains available in the task menu. Archiving asks for confirmation
and keeps the existing checks for unsaved work.

For other subspaces, the Merge button, its context menu items, and
`Option+Shift+M` are off by default. To turn them on, run
`defaults write com.GiantThings.toastty toastty.workspaceMergeEnabled -bool true`
and relaunch Toastty.

A task space with a `github-pr` annotation shows a **Merge PR #N** button under
its title in the top bar. The arrow beside it picks what the button does. The
button label does not change; the menu marks the selected mode.

- **Merge and Clean Workspace**, the default: after the pull request merges, Toastty
  closes the workspace, removes its worktree, and deletes its branches.
- **Merge Only** merges the pull request and leaves the workspace in place.

The choice applies to every workspace and is kept across launches.
`Option+Shift+M` runs the selected task space's button in the mode its menu
marks. In a
workspace without a Merge button, the key goes to the terminal as usual. The
task space's sidebar context menu offers both actions, as **Merge PR #N and Clean
Workspace** and **Merge PR #N Only**.

Toastty merges the pull request itself, with no agent and no skills
installed. It needs `gh`, `git`, and `python3` on your login shell's `PATH`, and
`gh` must be signed in. The `github-pr` annotation must link to the pull
request on GitHub; the button's label, its tooltip, and the Close Without
Merging confirmation name the pull request from that link, not from the
annotation's text. Clicking the button is your acceptance of the version in the
worktree, so Toastty checks that the merge is that version before it changes
anything:

- The workspace's checkout must be the pull request's worktree, and the
  worktree must be clean and at exactly the pull request's head commit. The
  merge uses the pull request's current target branch, including a feature
  branch. That branch does not need to merge into the default branch first.
- Toastty refuses a pull request with merge conflicts, failing checks, or a
  branch that GitHub requires to be updated first. A task's **Merge Without
  Checks** lets failing checks through when GitHub does not require them. It
  does not read the
  description: check its merge prerequisites before you click. For a task,
  the merge skill does that check.
- Toastty also refuses a pull request that already has auto-merge on, because
  GitHub would merge commits pushed later too. Turn auto-merge off on GitHub
  first. Branches that require a merge queue are not supported.
- A draft is marked ready first. The merge method is the first one the
  repository allows: a merge commit, then squash, then rebase.

While Toastty checks, the button reads **Merging PR #N…**. If any check is
still running, or GitHub is waiting on a required review, Toastty waits and
tries again every 30 seconds. It never turns on GitHub auto-merge, because
GitHub would then also merge commits pushed after your click. Toastty merges
only the commit you accepted, and GitHub refuses that merge if the branch has
moved. Toastty saves the target branch with a waiting merge and stops if the
pull request is retargeted. A saved wait from an older version that did not
record the target requires a new merge acceptance. Toastty marks the workspace done when you click, so a Merge Only shows
**Done · PR #N** while it waits.

- A waiting merge needs Toastty to be running. It is kept across launches and
  resumes after a relaunch.
- To cancel a waiting merge, clear the workspace's done mark in the sidebar.
  A notification says that the pull request was not merged, and why. New
  agent work in the workspace keeps the mark while the merge waits, because
  the merge is of the commit you accepted.
- If the merge can no longer happen, for example because new commits were
  pushed or made in the worktree, a check failed, or `gh` failed three times
  in a row, Toastty stops
  waiting, clears the done mark so the Merge button comes back, and a
  notification gives the reason. A refusal at the click shows an alert and
  changes nothing.
- Top-level workspaces do not show the button, because only a subspace row
  shows a done mark. A subspace that moves to top level, for example when its
  parent workspace closes, loses its mark, and a merge waiting there stops
  with a notification. A task's task space keeps its mark at top level, so
  its waiting merge and cleanup continue.

After a Merge and Clean, the button reads **Merging PR #N…** until the merge is
done, and **Cleaning Up PR #N…** while Toastty cleans up. Toastty confirms with `gh pr view` that the pull request
merged, waits until no agent in the workspace is in a turn, then closes the
workspace, removes the worktree, and deletes the local and remote branch, and a
notification reports the result. Waiting for the turn lets an agent that merged
with `toastty task merge` finish its reply.

- Toastty checks again before it cleans up. It skips the cleanup when the
  worktree has uncommitted changes or is not at the PR head, when the
  workspace has unsaved documents or a terminal in another worktree, or when
  the workspace is no longer marked done. Closing the workspace ends its agent
  sessions and running commands. A task's task space is the exception for a
  terminal in another worktree: its cleanup ends that terminal too, as
  [Tasks](tasks.md) describes.
- A detached release worktree can also be cleaned up at the PR head or its
  merge commit. Its workspace must have one unambiguous `github-pr` URL for
  that PR. Toastty checks the URL and exact worktree commit again before
  cleanup. Branches are deleted only at the PR head, and a branch checked out
  in another worktree is kept. Detached cleanup also keeps the default branch
  and branches used by another open PR. This exception applies only after a merge.
- A cleanup that stops before it closes the workspace leaves the workspace
  open, and the button reads **Cleanup Stopped · PR #N**. Its tooltip gives the
  reason. Its menu offers **Retry Clean Up** and **Don't Clean Up**. A cleanup
  that closes the workspace and then cannot remove the worktree or a branch
  reports what it kept in a notification. A pull request that closes without
  merging also stops the cleanup.
- A cleanup that fails for a cause that can pass, such as no network, a
  GitHub error, or Toastty not answering the script's workspace list in time,
  runs again by itself: after 1, 5, 15 and 30 minutes. This
  applies when the cleanup script ends with an error instead of its report, or
  when three `gh` checks of the merged pull request in a row fail. While a
  failed script run waits, the button reads **Done · PR #N** and a task's
  status line says when its task space closes; while a failed check waits,
  the button keeps **Merging PR #N…**. Only after the last retry fails does the button read
  **Cleanup Stopped · PR #N**. A cleanup that Toastty skips for one of the
  reasons above stops at once, because it needs you.
- New work in the workspace clears its done mark and drops the cleanup, because
  the merge is no longer the version you accepted. Toastty checks the mark again
  in the same step that closes the workspace.
- A pending cleanup is kept across launches.

To abandon a task instead, choose **Close Without Merging…** from the arrow
menu or the task space's sidebar context menu. It is a one-time action, not a
mode, so the button and `Option+Shift+M` never close a pull request. After you
confirm, Toastty closes the pull request on GitHub, closes the workspace,
removes the worktree, and deletes the local branch. The branch stays on GitHub,
so you can reopen the pull request. The button reads **Closing PR #N…**
meanwhile.

- Toastty checks everything before its first change. The worktree must be
  clean and at exactly the pull request's head commit, and the branch on GitHub
  must be at that commit too, so no work exists only locally. The workspace must
  pass the same checks as a cleanup, except that it need not be done. If any
  check fails, the pull request stays open and an alert gives the reason. The
  workspace is checked again after the pull request closes; if it changed, for
  example with new unsaved edits, it stays open.
- A pull request that is already closed is cleaned up the same way. A merged
  pull request is refused.

A task's pull request merged on GitHub is your acceptance too. Toastty cleans up
its task space the same way when its agent is at rest, and the worktree is
clean at the merged head. Otherwise the task shows **Merged · clean up?** in
Needs you, with **Clean Up** and **Keep As Is** in the Tasks view. Subspaces
without a task record are never cleaned up on their own.

## User-created skills

Alongside the eight shipped skills, Toastty delivers your own skills to managed
Codex, Claude Code, Cursor, Grok Build, OpenCode, MiMo Code, and Pi sessions.

Running and merging a task are built in, through the shipped
`toastty-task-start` and `toastty-task-merge` skills, so the earlier
`worktree-create`, `worktree-done` and `worktree-cleanup` examples are gone.
Delete your personal copies of them from `~/.toastty/skills`. They still load
and still work, so they compete with the task skills: an agent can pick
`worktree-create` in place of `toastty-task-start`, and `worktree-done` turns
on GitHub auto-merge (`gh pr merge --auto`), which the task merge never does.
See [Updating from 0.9.x](tasks.md#updating-from-09x). To add rules that apply only to tasks, set `start_prompt` in
`~/.toastty/tasks.toml`. To merge with your own skill, name it in the project's
`merge_skill`. The workflow guide
(`setup guide --topic workflows`) gives an agent rules for writing a workflow
of your own.

- **Authoring**: create `~/.toastty/skills/<name>/SKILL.md` with YAML
  frontmatter containing `name` and a non-empty `description`. The directory
  name must match the frontmatter name exactly: lowercase letters, digits, and
  hyphens only, at most 64 characters. A package may contain additional
  supporting files and folders next to `SKILL.md`. User skills are user
  state: runtime-isolated dev instances (worktree-derived or explicit runtime
  homes) read the same real `~/.toastty/skills` source, while their
  snapshots, staging, and receipts stay isolated under the runtime home.
  Automated harnesses that need full isolation set `TOASTTY_USER_SKILLS_ROOT`
  in the app's environment to redirect the source directory.
- **Validation**: hidden directories (names starting with `.`) are ignored.
  Symbolic links and special files are rejected. Per-package caps are 5 MB and
  a folder depth of 8, with `SKILL.md` itself capped at 256 KB. Catalog-wide
  caps are 32 accepted packages, 10 MB, and 500 files; breaching a catalog-wide
  cap excludes all user packages until the total shrinks. Excluded packages
  never affect the shipped Toastty skills. Run
  `"$TOASTTY_CLI_PATH" setup skills list` for the same read-only inventory and
  exclusion diagnostics shown in the management sheet.
- **Delivery**: accepted packages are snapshotted into an immutable,
  content-addressed `toastty-user` plugin under `~/.toastty/agent-plugins/user/`
  (version `0.1.0-<hex12>`). Managed Codex launches receive it through the same
  `toastty-managed` profile overlay and a `$CODEX_HOME/plugins/cache/toastty-user/`
  cache; managed Claude Code and Cursor launches receive it through a second
  additive `--plugin-dir`; managed OpenCode and MiMo Code launches receive it through a
  second entry in the same `skills.paths` array as the shipped tree; managed
  Pi launches receive it through a second `--skill` flag. Grok receives an owned
  copy through its process-specific workspace-user skill directory. New or changed skills
  appear in subsequently launched managed sessions — running sessions keep the
  skills they launched with. As with the shipped plugin, a changed set installs
  immediately even while sessions run: the on-disk cache bytes are swapped
  under a running session, whose already-loaded skill instructions persist in
  memory while file-backed skill scripts it invokes later may reflect the newer
  set. Removing every user skill converges the same way — the snapshot is
  invalidated and subsequently launched managed sessions receive no user
  skills. Ordinary (non-managed) sessions of any of these agents see nothing.
- **Management**: the user section of `Toastty > Manage Toastty Skills…` lists
  each package with its accepted or excluded status, offers `Rescan`, and can
  open or create the user skills folder.
- A startup sweeper deletes superseded snapshots under
  `~/.toastty/agent-plugins/`, keeping the newest snapshot plus one previous
  verified fallback.

For Toastty development, repo-local skills can be linked into the global Claude
(`~/.claude/skills`) and generic-agent (`~/.agents/skills`) skill directories
with `scripts/agents/link-global-skills.sh`. Normal managed Codex, Claude Code,
Cursor, OpenCode, MiMo Code, and Pi sessions use Toastty's automatic
launch-scoped delivery instead. Run the script with `--help` to list its
supported targets, skill selection, and cleanup options.

## Launch flow

When you trigger an agent launch (menu click, top-bar button, command palette submission, keyboard shortcut, or socket command):

1. **Resolve target** — Toastty picks the focused terminal panel in the selected workspace, or falls back to the first terminal panel in the workspace
2. **Check panel state** — The panel must be at an interactive prompt; Toastty asks Ghostty for the surface prompt state and refuses to launch into a panel that appears busy
3. **Prepare instrumentation** — Based on the profile ID, Toastty sets up agent-specific scripts, config files, and environment variables. Cursor uses the already staged immutable plugin without a per-launch artifact. Files that Claude, Codex, or Grok can revisit use a private durable per-launch directory; startup-scoped OpenCode, MiMo Code, and Pi artifacts remain temporary
4. **Render shell command** — Toastty builds a single shell command line with any explicit `cd <cwd>` and initial setup commands first, then all `TOASTTY_*` context variables inline, the instrumentation environment, and the profile's `argv`
5. **Start session** — A session record is created in the session runtime store with initial status "Idle / Ready for prompt"
6. **Send to terminal** — The rendered command line is sent to the target terminal panel and submitted
7. **Begin monitoring** — For Codex, trusted installed hooks report primary status, the session log watcher tracks root-turn context, and notify/session recording own telemetry for the full launch when hooks are untrusted or unsupported; for Claude and Grok, hooks report events back through the CLI; for Cursor, the launch-scoped plugin reports correlated local lifecycle events; for OpenCode and MiMo Code, the temporary plugin reports status events back through the CLI; for Pi, the bundled extension reports events back through the CLI

When the agent process exits and the session is stopped, Toastty cleans up OpenCode, MiMo Code, and Pi launch artifacts immediately. Claude, Codex, and Grok per-launch directories are swept conservatively after the session becomes inactive: Toastty requires an owner marker, a grace period, and proof that the recorded process ID is no longer present.

The managed launch shim records the exact Codex or Grok child PID without changing the installed hook command; Grok UI launches also use an exec wrapper so absolute executable paths have an owner marker. Claude's launch helper records Claude's reported PID. Live or ambiguous PIDs are preserved, including possible PID reuse.

Once a Grok session is inactive and its owner PID is proven dead, its external hook link is removed immediately; the private directory still waits for the grace period. Only a symlink to that launch's `hooks.json` is removed, so replacement files or links are preserved. A failed unlink retains the ownership record for a later retry. A launch prepared but never dispatched is cleaned up immediately.

### Restore and native resume

For managed Codex, Claude, Grok, OpenCode, MiMo Code, and Pi launches, Toastty also
records the provider's native session ID, session file path or Toastty-owned
marker path, working directory, and capture time in the workspace layout. If the
managed session is workspace-scoped, Toastty stores the explicit scope with the
same native resume record so app restart restores the scoped session instead of
widening it. Codex records are reported by hooks when available and can fall
back to provider session-file discovery; Claude records are reported by the
per-launch `SessionStart` hook and can fall back to provider session-file
discovery; Grok records come from accepted root-session hooks and include the
native transcript path; OpenCode and MiMo Code records come from their
temporary Toastty plugin; Pi records come from the bundled Pi extension. When
a restored terminal panel has a valid record, Toastty runs the provider resume
command for that native session instead of starting a fresh profile command. Claude resumes with
`claude --resume <session-id>`, Grok resumes with `grok --resume <session-id>`,
OpenCode and MiMo Code resume with `opencode --session <session-id>` and
`mimo --session <session-id>`, and Pi resumes with `pi --session <session-file-path>`.

Before resuming, Toastty validates that both the recorded session file and
working directory still exist. If either is missing, Toastty clears the stale
record and falls back to normal terminal startup. If observation of a later
launch times out or cannot safely disambiguate simultaneous same-agent,
same-directory launches, Toastty leaves any existing record unchanged rather
than replacing it with an uncertain session.

## Manual command shims

Outside the Agent menu, Toastty can also track manual `codex`, `cdx`, `claude`,
`cursor-agent`, `grok`, `opencode`, `mimo`, `mimocode`, and `pi`
invocations typed directly into Toastty terminals. By default, Toastty prepends
managed wrappers for those commands into the terminal `PATH`, and those wrappers
prepare the same managed-session context before handing off to the real binary.
Toastty never creates a wrapper named `agent`; use `cursor-agent` for Cursor.
For Codex, the typed shim automatically prepares the same session-only skills
as a UI launch and runs the same status-hook preflight. If hooks still need
first-time setup or cannot be verified, Toastty shows the setup warning before
the real Codex process starts. Choosing **Set Up Hooks** in that warning installs
the hooks and continues the original launch; an installation failure is reported
without starting Codex. Skills provisioning itself never prompts or blocks the
launch. Once Toastty owns the hook entries, routine hook maintenance runs
automatically in the background.
`manualCommandNames` only controls extra executable
names Toastty should intercept; it does not control status-hook setup.

If you are setting this up from inside the app, the top-bar `Get Started…`
button opens the Getting Started panel. Use `Toastty > Install Shell
Integration…` for automatic setup, or copy the panel's manual setup command.

If a built-in `[codex]`, `[claude]`, `[cursor]`, `[grok]`, `[opencode]`, `[mimocode]`, or `[pi]` profile uses extra wrapper executables for
typed launches, list those wrapper basenames in `manualCommandNames`. Entries
must be basenames only, with no paths or spaces, and must not be built-in
profile IDs or first-party commands such as `codex`, `claude`, `cursor`,
`cursor-agent`, `grok`, `opencode`, `mimocode`, `pi`, or `agent`. Toastty
installs managed wrappers for those names too, so commands such as
`run-sandboxed.sh claude ...`, `agent-safehouse codex ...`,
`agent-safehouse cursor-agent ...`,
`agent-safehouse opencode ...`, `agent-safehouse mimo ...`, or
`agent-safehouse pi ...` can start managed sessions when typed directly in a
Toastty terminal.

If you leave `manualCommandNames` empty, Toastty still keeps recognizing simple
built-in wrapper-prefix profiles for compatibility, such as
`run-sandboxed.sh claude ...`, `agent-safehouse codex ...`, or
`agent-safehouse mimo ...`.

`manualCommandNames` is limited to built-in `[codex]`, `[claude]`, `[cursor]`, `[grok]`, `[opencode]`,
`[mimocode]`, and `[pi]` profiles, and the wrapper command still needs to leave
the real `codex`, `claude`, `cursor-agent`, `grok`, `opencode`, `mimo` / `mimocode`, or `pi` command
visible later in `argv`. Toastty uses that later `argv` element to pick the
correct built-in instrumentation path. Grok hooks additionally require the
direct or `env` launch shape described above.

Shell functions and aliases are different: they are resolved by the shell before
`PATH` lookup, so Toastty's managed command shims cannot intercept them.
This means:

- Agent menu launches can use shell functions such as `scodex` or `sclaude`
  because Toastty sends text to the shell.
- Typing `scodex` or `sclaude` manually into a terminal pane will not start a
  managed Toastty session unless those names are real executables on `PATH` and
  are listed in `manualCommandNames`.
- A shell helper can still lead to a managed session if its body calls a
  shimmed executable by bare name on `PATH`, such as
  `run-sandboxed.sh claude ...`.
- Standalone wrapper executables that hide `codex`, `claude`, `cursor-agent`, `grok`, `opencode`, `mimo`,
  `mimocode`, or `pi` inside the
  wrapper implementation are not supported for manual typed launches. For
  manual tracking, keep the real agent command as its own `argv` element in the
  configured wrapper chain.

If you do not want Toastty intercepting those commands, set this in
`~/.toastty/config`:

```toml
enable-agent-command-shims = false
```

For the full Toastty config reference, including the other supported keys in
`~/.toastty/config`, see [Configuration](configuration.md).

That opt-out affects only manual built-in agent invocations inside Toastty
terminals, including wrapper executables declared through
`manualCommandNames`. Agent menu launches still use the built-in
profile-ID-based instrumentation described above.

If you change this flag while Toastty is already running, new terminals and new
shell processes pick it up immediately. Existing shells may need a new shell or
pane before their `PATH` and `TOASTTY_AGENT_SHIM_DIR` environment fully match
the new setting.

## Session context environment

Every agent launched through Toastty receives these environment variables, set inline in the rendered shell command:

| Variable | Description |
|---|---|
| `TOASTTY_SESSION_ID` | Unique session UUID |
| `TOASTTY_PANEL_ID` | UUID of the terminal panel the agent was launched into |
| `TOASTTY_SOCKET_PATH` | Path to Toastty's automation Unix socket. Built-in Claude, Codex, Cursor, OpenCode, MiMo Code, and Pi helpers use this explicit value directly rather than relying on CLI socket discovery fallback. |
| `TOASTTY_CLI_PATH` | Path to this Toastty instance's staged `toastty` CLI copy |
| `TOASTTY_AGENT` | Managed provider ID, such as `codex` or `claude` |
| `TOASTTY_CWD` | Resolved launch working directory: explicit automation `cwd` when supplied, otherwise the target or restored panel working directory when available |
| `TOASTTY_REPO_ROOT` | Git repository root inferred from the resolved launch working directory when available |
| `TOASTTY_SKILLS_ROOT` | Delivered shipped Toastty plugin `skills/` path for supported managed Codex, Claude Code, Cursor, Grok Build, OpenCode, MiMo Code, and Pi launches (the verified Toastty-owned Codex plugin cache, or the immutable staged plugin copy also reused for Claude/Cursor `--plugin-dir`, pi's `--skill`, and OpenCode/MiMo Code `skills.paths`, or Grok’s process-owned copy); set only when the shipped tree was actually injected, absent when preparation, verification, or safe argument/config insertion is unavailable. Reserved and read-only for agents; never write into it |
| `TOASTTY_USER_SKILLS_ROOT` | User skill-package source directory (the real `~/.toastty/skills` even for runtime-isolated instances). Advertised on managed launches so agents can create user skills there on request; the directory is not created automatically. Setting the same variable in the app's own environment overrides the source directory — the isolation escape hatch automated harnesses use |
| `TOASTTY_MANAGED_ARTIFACT_OWNER_FILE` | Internal owner-marker path for Claude, Codex, and Grok process-lifetime launch files. Toastty's launch shim and agent helpers maintain this marker for conservative cleanup. Reserved and read-only for agents. |

Agent-specific variables are added on top of these (for example, `CODEX_TUI_RECORD_SESSION` and `CODEX_TUI_DISABLE_KEYBOARD_ENHANCEMENT` for Codex launches).

## Notifications and badges

Actionable lifecycle events — `needs_approval`, `ready`, and `error` — drive:

- **Unread badges** on the workspace tab in the sidebar
- **macOS desktop notifications** (if the user has granted notification permission)

While a managed agent session is active, Toastty suppresses overlapping terminal-originated desktop notifications for that panel so the session status path stays authoritative.

### Sidebar session rows

A session row reserves a fixed gutter at its left edge, which carries what is
true about the session in two slots. The top slot is current status, so states
line up down the list: a spinner while working, an amber dot when the session
needs approval, a green dot for an unread reply, a red dot on error, and nothing
when idle. The slot underneath carries a standing mark — a violet flag when the
session is flagged for later, or a bell when the row is a watched process. The
two marks are mutually exclusive, because a watched process cannot be flagged.

Every session row reads as two lines. The first is the name, then the row's
state: an approval or error badge, a waiting chip, and the elapsed time. The
second is the latest summary, then a parent label and the task space and
sub-agent controls. Until the provider names a session, the agent's name (such
as "Claude Code" or "Codex") stands in as the title, so naming a session changes
only the first line's text. In a narrow sidebar the waiting chip drops out
before the name gets too short, and the row's tooltip names it instead.

While a session is waiting, its second line says what it waits on instead of
the latest summary: "2 sub-agents · 1 background process", or the item's name
when there is only one, such as "1 background process · npm test". A narrow
sidebar uses the shorter "1 process". The summary stays in the hover card.

A session launched by another session in the same workspace has its own normal
row when it has its own terminal panel, including when both panels are in the
same tab. Its parent relationship appears in hover details. Background agents
without their own panels remain nested under the session that launched them.
Child sessions in other workspaces can appear as navigation rows under their
parent, and keep their normal row in their own workspace.

A row that wants you — an unread reply, an approval request, or an error — gets
a faint fill in its status color and a heavier name. Approval and error keep a
short badge so the state is not carried by color alone; the spelled-out wording
("needs approval") stays in the row's accessibility label. Every agent summary
in the sidebar, on session rows, task space rows, and sub-agent rows alike, uses
the same small monospaced face.

Working rows count up from the start of the current turn. A turn starts when the
provider reports `working` and runs until the session comes to rest — idle,
ready, or an error. An approval pause stays inside the turn, because the agent
is waiting on the user mid-task; elapsed time is hidden while the row waits for
approval, then resumes from the real start, and the recorded duration of the
previous turn covers the pause too. Turn timing is runtime-only, so a restored
session does not resume a stale count.

Rows do not show the working directory, a workspace-scope chip, or the tab
title, and show the provider only as an unnamed session's title. Hovering a row opens a card beside the sidebar, level with the
row, carrying up to two lines of the summary, the full path, the scoped
workspaces, status, when the session last changed, the current or previous turn
duration, the sub-agent count, the parent session, and the flag state, and ending
with the tab title and provider as pills. A waiting session's card puts a box
under the summary that lists up to four sub-agents and background processes,
with each sub-agent's elapsed time, in place of the status and sub-agent rows. The card appears after a short delay;
moving to another row swaps it immediately, and clicking, typing, or scrolling
hides it. Everything the card shows also remains in the row's accessibility
label.

#### Generated session names

Claude Code, Codex, Cursor, Grok Build, OpenCode, and MiMo Code generate a short name for
an interactive session, and Toastty shows it as the row's name. Remote Access
clients, including the iOS app, title the conversation with the same name.

- Claude Code writes `ai-title` records into the session transcript. Toastty
  reads the newest record for the bound native session. Clearing a conversation
  binds the panel to a new one, and the previous conversation's name is dropped
  rather than carried over.
- Codex names interactive threads in `$CODEX_HOME/session_index.jsonl` (default
  `~/.codex`). Toastty reads the newest record for the bound thread.
- Grok Build writes automatic and manually renamed titles to `generated_title`
  in `summary.json`, beside the transcript path reported by its hooks. Toastty
  reads that file only for the bound native session. A custom `GROK_HOME` works
  through the reported path.
- For unnamed Claude Code, Codex, and Grok Build conversations, Toastty checks for the
  generated name every two seconds during the first active turn, for up to
  30 seconds. The checks stop when a name appears or the turn ends. Later
  turn boundaries still pick up title changes.
- Cursor writes a `title` into `chats/<workspace>/<conversation>/meta.json`
  under `$CURSOR_CONFIG_DIR`, `$XDG_CONFIG_HOME/cursor`, or `~/.cursor`, in
  Cursor's own order of precedence. The title lands shortly after the first
  prompt, so the row picks it up when that turn ends. When Cursor ends a
  conversation and reports a new one with `sessionStart`, the previous name is
  dropped. Cursor's `/clear` currently starts a new chat without those hooks, so
  Toastty keeps tracking the first chat, and the row keeps its name and stops
  updating its status. Cursor writes no title for print-mode (`-p`) runs.
- OpenCode and MiMo Code keep a title on each session. Toastty's injected plugin
  forwards it when the provider changes it and again once the provider reports
  the session, so a resumed session shows its existing title from its first
  prompt. Until then the plugin treats the resumed session ID only as a hint,
  and the row stays unnamed. Both title a new session
  `New session - <timestamp>` until the real title is generated, and Toastty
  treats that placeholder as no name.
- Pi does not generate names. A name set with `/name` is forwarded by Toastty's
  extension at the next turn boundary, because `/name` itself fires no
  extension event.

Toastty reads the Claude, Codex, Cursor, and Grok files in the app. It reads them
when the native session is bound or its reported status changes, when a new
Cursor conversation starts, and during the first-turn checks described above.
These formats can change, so a missing file, an unparsable record, or a renamed
key leaves an unnamed row at the agent name. A failed read preserves an existing
name.
Like `CODEX_HOME`, Cursor's directory overrides are read from Toastty's own
environment, not the launched shell's.

Sub-agent threads, guardian-review threads, and `codex exec` runs are never
named by their provider and keep the agent's name as their title. A name supplied at launch
or by automation still wins over the generated one.

### Sidebar session order

Drag a top-level session row up or down within its workspace to change its
sidebar position. Expanded children move with their parent. The order is saved
per terminal panel, so restarting an agent in the same panel retains its
position; new panels appear after the saved rows. Closing or moving a panel out
of the workspace removes its saved position.

This changes only the sidebar display. Pane layout, tabs, focus, workspace
membership, and keyboard navigation keep their existing order. Press Escape or
release outside the workspace's session list to cancel a drag. Scroll during a
drag, or hold the pointer near the sidebar's top or bottom edge to scroll.

### Nested sessions and background activity

When a managed session launches another managed agent through Toastty automation,
Toastty records the launching session as the parent. A child with its own
terminal panel in the same workspace has a normal sidebar row; its parent
appears in hover details. A child in another workspace keeps its normal row
there, with a parent label, and can appear as a navigation row under the parent.
Background agents without their own terminal panels remain nested under the
parent.

The same child-row surface includes provider-reported background activity, such
as a Codex collaboration agent or a Claude in-process subagent. Child rows show
their provider status when available, and parent rows expand automatically when
a child needs approval or reports an error. A parent can also show a waiting
projection while children or other background tasks are still outstanding, so a
brief ready/idle event does not make an orchestration wave look complete. A
short resuming grace period prevents stale ready state from flashing between
waves. The child-row tooltip shows a detected model identifier and reasoning
effort when the owning provider exposes them with a stable child identity.
Missing values are omitted; Toastty does not fill gaps from the parent model or
from a prompt-derived guess.

For Codex, `SubagentStart` and `SubagentStop` hooks are the authoritative source
for collaboration-agent rows when trusted session hooks own telemetry. Session-recording
events correlate the spawn tool-use ID with the child agent ID; the matching
`PreToolUse` hook supplies the delegated task name and any available plaintext
description. Toastty
keeps a small bounded pending join so either event may arrive first, but metadata
cannot create, reopen, or finish a row. In fallback-owned sessions,
session-recording events provide the compatibility lifecycle fallback and may
still supply the label or a plaintext description. Newer Codex builds encrypt
delegated task messages while leaving the task name readable; opaque ciphertext
payloads are dropped whether they arrive via hook `tool_input` or the session
recording, so the named row shows no description rather than ciphertext. This
avoids duplicate rows and lets hook-tracked agents remain visible until Codex
reports their completion. If the root is ready or idle but a trusted
`SubagentStop` hook was missed, Toastty can reconcile the row from the exact
provider-thread child rollout. This recovery path accepts only a top-level
`task_complete` or `turn_aborted` event timestamped at or after that child's
most recent `SubagentStart`; it ignores older terminal history and does not
finish rows from a timeout or inferred message text.

For Claude, asynchronous `Agent` and `Task` results create labeled subagent
rows and include Claude's resolved child model when the launch response provides
it; Claude's hook payload does not currently provide child effort. `SubagentStop`
removes the rows. Dynamic Workflow results do not expose
their child IDs, so `SubagentStart` creates one generic row per Workflow child;
those lifecycle-owned rows remain visible through Claude's aggregate Workflow
snapshot until their matching `SubagentStop` events arrive.

Named in-process teammates are registered from Claude's `teammate_spawned`
response. Their lifetime entries in a root Stop snapshot do not count as pending
work. `SubagentStart` reopens a known teammate, and `SubagentStop` or
`TeammateIdle` removes its active row. An idle teammate can stay alive without
keeping the workspace in **Waiting**. A real shell job still keeps it waiting
until Claude's next Stop snapshot removes that job. The snapshot names each
shell by its command line and each workflow by its description, so a waiting
row can say what it waits on; these tasks have no start time. These events were verified
with Claude Code 2.1.293 in in-process mode; split-pane teammates are not covered.

A known teammate's tool events update its own activity instead of setting the
main session to **Working**. Child approval requests still show **Needs approval**.
When the child continues or finishes, Toastty restores the prior main status
unless a newer main event has replaced it. New managed launches receive the
updated hooks; an already-running Claude process must be relaunched to use them.

A tool event from an agent ID that Toastty does not track (not a known teammate
and not a tracked background sub-agent) sets the main session to **Working**
only while the main session is in a turn, including an approval pause. Outside
a turn, Toastty ignores it. Claude Code runs side queries, such as the away
summary (recap) when the terminal loses focus and prompt suggestions, under a
new agent ID. Such a query can send `PreToolUse`, and no later hook ends it, so
it is not the agent's turn. Verified with Claude Code 2.1.325. A tool event from
a tracked background sub-agent still sets the main session to **Working**.

Toastty-owned provider integrations report this activity through internal
provider events such as `session.claude_subagent_event`, or through the
`session background-activity` CLI command and `session.background_activity`
socket event. Custom agents should normally use the ordinary `session status`,
`session update-files`, and `session stop` commands instead.

### Later flags

Use `Cmd+Shift+L` to flag or clear the focused managed session for later follow-up.

Later flags are intentionally a lower-priority reminder, not a pin. When you use `Cmd+Shift+A`, Toastty first targets unread panels, then sessions that need approval or show errors, then open task spaces ready for review, then forward working sessions. Later-flagged sessions only surface after those higher-priority cases are exhausted.

Toastty also clears the later flag automatically when the session meaningfully advances. In practice that means the flag goes away when the session resumes working from a non-working state or transitions into a new actionable state such as `needs_approval`, `ready`, or `error`.

### Closing sessions

Right-click a session row in the sidebar and choose **Close Session** to close
that session's pane, and its tab when the pane was the tab's last. The close
works the same from the iOS app's session rows. A session whose agent has
finished its turn closes at once. A session whose agent is still working,
waiting on approval, or waiting on sub-agents asks first, and **Stop and
Close** stops the agent. A session that has not finished a turn since the
agent started, or since Toastty relaunched, also asks.

When the session's tab is the only tab in its workspace, closing it also
closes the workspace, so Toastty always asks first. One **Close Workspace**
confirmation covers stopping a running agent too. Closing the workspace does
not clean up an associated git worktree; archive the task instead, which also
removes its worktree.

Toastty refuses to close a session whose tab holds a right-panel document with
unsaved changes. Save or close the document first.

A session started from the iOS app runs in a tab Toastty opened for it. When
its agent exits cleanly (exit status 0), for example after `/exit`, Toastty
closes that tab without asking and keeps the tab you are looking at. The tab
stays when the agent crashed, when it is the tab you are looking at, when you
typed into its terminal after the exit, when it is its workspace's only tab, or
when it holds an unsaved document. Toastty remembers these tabs until it quits.

An agent can ask to exit when its current turn completes with the
`session.exit-after-turn` action, for example so a session exits after it hands
its work to another. Toastty then types the agent's native
`/exit`. It supports Claude Code and Codex, in top-level workspaces only: a
task space is marked done when its work is finished, so its sessions do not exit
on request. It skips the exit when anyone typed
into the session or sent it a phone message during the turn, or when the turn
ends without completing. After the requested exit is delivered and confirmed
with exit status 0, Jump to Next Active skips the session's completion notice.
The unread badge and final terminal output stay available. Other unread terminal
notifications still make the panel a navigation target.

### Automatic program status

Programs can report [OSC 7501 program status](https://www.superlogical.com/rex/docs/build/program-status)
to Toastty. Each terminal gets one row in the existing sidebar list. Programs
use a command marker; manually watched commands keep their bell. Known agent
app IDs use the agent row style. Click the row to open its terminal. Approval,
input, and login stay in that terminal.

Toastty groups all task IDs from a terminal into that row. A blocked task takes
priority, followed by error, working, done, and idle. The root record wins ties;
otherwise the most recently updated task wins. The row keeps the root title
when present and shows the selected task's message and explicit percentage.
Toastty does not average task percentages. Each terminal keeps at most 256
records and evicts the least recently updated record when full.

Managed agent status remains primary. OSC fallback is enabled when launch
preparation explicitly fails or skips status integration, or when a supported
launch option disables hooks. A later accepted managed status takes priority
again. A quiet agent does not cause a switch. Hook settings outside the supplied
launch settings are not inspected. A manual process watch also keeps priority.

Managed Codex sessions also use a terminal permission report to show a live
wait, including Computer Use requests. Codex handles the decision in its
terminal. Toastty uses the visible Computer Use menu on older Codex versions
that lack the report.

Explicit progress percentages use blue text.

A shell prompt or terminal process exit clears working, blocked, and idle
records. Programs should send `state=done` or `state=error` before exiting.
Toastty shows these as Ready or Error and keeps the result until you view that
terminal in the active app or send terminal input. Viewing a blocked or running
row does not acknowledge completion records hidden behind that row. A terminal
reset or close removes all records. Toastty does not infer success when a
program exits without a completion report.

A new completion result marks an unfocused terminal unread and uses the same
desktop notification route as a watched command. A focused terminal also
notifies while Toastty is inactive. Repeated reports do not repeat the
notification. Notifications are limited to one per terminal every five seconds;
a first error can notify immediately after success, with subsequent errors
subject to the same interval. The row and unread state still update when a
notification is limited. macOS notification permissions and Focus settings apply.

Background jobs and multiplexed panes share the enclosing terminal's row and
prompt lifecycle. This status does not create managed sessions, mobile session
state, or agent hooks.

To check the protocol and sidebar in an isolated dev terminal, run
`python3 scripts/automation/program-status-fixture.py --scenario permission`.
The fixture sends terminal output only and holds its status for 120 seconds.
Working and blocked scenarios then report simulated completion. Use
`--hold-seconds 5` and switch to another terminal to test the Ready result and
notification. View the original terminal to dismiss the result. Ctrl+C clears
the simulated status without reporting success.
Other scenarios include `working`, `question`, `auth`, `done`, `error`, `agent`,
`lifecycle`, and `flood`. See [Ghostty Integration](ghostty-integration.md) for
the required matching header and library.

### Watch running commands

Use `Cmd+Shift+M` while the focused terminal is running a foreground command to watch that command as a temporary session-style row in the sidebar.

This is separate from managed agent launches. Toastty uses the same unread-badge and desktop-notification path for watched commands, reporting success as `Command finished` and non-zero exits as `Command failed`. The watch stays tied to that terminal panel until the foreground command completes.

Watched commands are intentionally not later-flaggable. The watch itself is already the reminder, so Toastty hides the later-flag affordance for those rows instead of stacking both features on the same panel.

## Custom and third-party agents

For agents that are not one of Toastty's built-in instrumented IDs (`codex`, `claude`, `cursor`, `grok`, `opencode`, `mimocode`, or `pi`), Toastty still provides the base `TOASTTY_*` session context. Toastty has already created the session before your command starts, so the agent (or a wrapper script) should update and stop that existing session via the injected `TOASTTY_CLI_PATH`:

```bash
"$TOASTTY_CLI_PATH" session status --session "$TOASTTY_SESSION_ID" --kind working --summary "Thinking"
"$TOASTTY_CLI_PATH" session update-files --session "$TOASTTY_SESSION_ID" --file changed.txt
"$TOASTTY_CLI_PATH" session stop --session "$TOASTTY_SESSION_ID"
"$TOASTTY_CLI_PATH" notify "Done" "Agent finished"
```

Manual integrations can report any supported session state, including `error`, through `session status --kind ...`.

The `toastty session ingest-agent-event` subcommand is a CLI-local helper for built-in Claude, Codex, Cursor, Grok, OpenCode, MiMo Code, and Pi instrumentation. It is not a general-purpose integration point.

## Instructions for agents

If a user asks you to help configure Toastty agent profiles, your goal is to produce or update `~/.toastty/agents.toml` with valid launch profiles that match the user's local setup.

### Recommended workflow

1. Check whether `~/.toastty/agents.toml` already exists. If it does, inspect and preserve existing profiles unless the user explicitly wants a replacement.
2. Try to detect locally installed coding agents using best-effort heuristics such as checking the user's `PATH`, common wrapper scripts, or explicit executable paths the user mentions.
3. Prefer Toastty's well-known profile IDs when they apply:
   - Use profile ID `codex` when the launch command is Codex
   - Use profile ID `claude` when the launch command is Claude Code
   - Use profile ID `cursor` when the launch command is Cursor; prefer the unique `cursor-agent` command, never the generic `agent` alias
   - Use profile ID `grok` when the launch command is Grok Build
   - Use profile ID `opencode` when the launch command is OpenCode
   - Use profile ID `mimocode` when the launch command is MiMo Code, even when the executable is `mimo`
   - Use profile ID `pi` when the launch command is Pi
4. For any other agent, choose a lowercase ID that matches Toastty's ID rules and reflects the command being launched, such as `gemini` or `amp`.
5. Propose the exact `agents.toml` contents to the user before writing the file. Confirm profile IDs, display names, launch commands, and optional shortcuts.
6. Only create or update `~/.toastty/agents.toml` after the user confirms.

### Discovery guidance

Discovery is heuristic. Do not claim that Toastty can authoritatively identify every installed agent.

When probing a system, prefer evidence in this order:

1. Commands already mentioned by the user
2. Existing `~/.toastty/agents.toml` entries that should be preserved or extended
3. Executables available on the user's `PATH`
4. User-specific wrapper scripts or absolute executable paths

Common launch commands you may encounter include:

| Agent | Typical command | Suggested profile ID |
|---|---|---|
| Codex | `codex` | `codex` |
| Claude Code | `claude` | `claude` |
| Cursor | `cursor-agent` | `cursor` |
| Grok Build | `grok` | `grok` |
| OpenCode | `opencode` | `opencode` |
| MiMo Code | `mimo` or `mimocode` | `mimocode` |
| Pi | `pi` | `pi` |
| Gemini CLI | `gemini` or `gemini-cli` | match the executable name |
| Aider | `aider` | `aider` |
| Custom wrapper | absolute path or script name | stable lowercase ID that matches the wrapper |

The command you detect should usually become the first element of `argv`. For agents other than Toastty's built-in instrumented IDs, prefer using the executable name as the profile ID when that produces a valid Toastty ID. Include additional fixed flags in later array entries only when the user wants them every time Toastty launches that profile.

### Generation rules

Generate TOML that follows the same schema documented above:

- `displayName` should be a readable label for menus and toolbar buttons
- `argv` must be a TOML string array
- `shortcutKey` is optional and must be a single ASCII letter or digit

Remember that only the profile IDs `codex`, `claude`, `cursor`, `grok`, `opencode`, `mimocode`, and `pi` receive first-party Toastty instrumentation. If you launch one of those agents under another ID, the command still runs, but Toastty will not inject the built-in session hooks for that agent.

### Example suggestion

If you detect both Codex and Claude Code on the user's `PATH`, a reasonable proposal is:

```toml
[codex]
displayName = "Codex"
argv = ["codex"]
shortcutKey = "c"

[claude]
displayName = "Claude Code"
argv = ["claude"]
shortcutKey = "l"
```

If the user confirms, you can create or update `~/.toastty/agents.toml` with the agreed contents.

## Troubleshooting

**"No agents configured"** — `~/.toastty/agents.toml` does not exist or has no uncommented profiles. Open `Agent > Manage Agents...` inside Toastty to create or edit it.

**"The target terminal is not at an interactive prompt"** — Toastty asks Ghostty whether the terminal surface is currently at a prompt. Wait for the current command to finish, or use a different panel.

**Agent launches but sidebar does not update** — If the profile ID is not `codex`, `claude`, `cursor`, `grok`, `opencode`, `mimocode`, or `pi`, Toastty does not inject instrumentation automatically. Either use a well-known profile ID or report status manually via the `toastty` CLI. For Cursor, use `cursor-agent`; the generic `agent` alias is intentionally not shimmed, and an opaque wrapper launches without the Toastty plugin. For OpenCode and MiMo Code, an existing `OPENCODE_CONFIG_CONTENT` or `MIMOCODE_CONFIG_CONTENT` value makes Toastty preserve the caller's config and skip its status plugin. For Pi, `--no-extensions` and `-ne` intentionally disable Toastty's injected extension for that launch.

**Shortcut does not work** — Check for conflicts with other agent or terminal-profile shortcuts. Toastty logs a warning when it detects a conflict.

**Claude settings conflict** — If your Claude profile includes `--settings` pointing to a file, Toastty merges its hooks into those settings. If the settings argument is malformed or the file cannot be read, Toastty logs a warning and launches without instrumentation.

**Telemetry helper failures** — For Codex's stable session-hook forwarder, inspect `~/.toastty/codex-hooks/telemetry-failures.log`. Claude, Codex, and Grok per-launch helper failures live under `~/.toastty/run/managed-agent-launches/<session>/telemetry-failures.log` (or the equivalent runtime-isolated path). OpenCode and MiMo Code use their temporary per-session launch directories, and Pi writes compact `pi-telemetry.jsonl` while the session is active. The helper scripts keep the agent process running, but they preserve socket and CLI stderr instead of discarding it.
