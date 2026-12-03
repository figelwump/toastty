# Toastty Privacy and Local Data

Toastty is designed to run locally on your machine. The app itself does not send usage analytics or cloud telemetry.

## What Toastty writes locally

- `~/.toastty/config`
  - User-authored Toastty defaults such as `terminal-font-size`, `default-terminal-profile`, `enable-agent-command-shims`, `agent-hook`, and URL-opening preferences.
- `~/.toastty/config-reference`
  - Generated commented reference for every supported Toastty config key. Toastty rewrites this file on launch and when you open `Toastty > Open Config Reference…`.
- `~/.toastty/bin/` for ordinary runs, or `<runtime-home>/run/managed-agent-helpers/instance-<uuid>/` for each runtime-isolated app process when agent command shims are enabled
  - Managed `codex`, `cdx`, `claude`, `cursor-agent`, `grok`, `opencode`, `mimo`, `mimocode`, and `pi` wrapper symlinks used to track manual agent invocations inside Toastty terminals. Toastty never creates a generic `agent` wrapper. Runtime-isolated processes also refresh compatibility wrappers under `<runtime-home>/bin/`, while their terminals use the immutable per-instance directory.
- macOS `UserDefaults` for Toastty
  - Small UI-managed settings such as the post-agent-launch sidebar default latch, plus any one-time legacy migration state.
- `~/.toastty/terminal-profiles.toml`
  - Named terminal profile definitions loaded at startup and on config reload.
- `~/.toastty/command-palette-usage.json`
  - Local per-command usage counts used only to rank command-palette results.
- `~/.toastty/workspace-layout-profiles.json`
  - Saved workspace and window layout snapshots, including window-local sidebar
    widths, window-local terminal font overrides, window-local local-document
    text-size overrides, per-browser page zoom overrides, persisted workspace
    annotation chips (`key`, chip text, and optional `http`/`https` URL per
    workspace, written by `workspace.set-annotation` callers such as agents and
    hook scripts), and managed agent
    native-resume metadata for restored Codex, Claude, Grok, OpenCode, MiMo Code, and Pi panels. Native-resume
    metadata can include the provider, provider-native session ID, provider
    session file path or Toastty-owned marker path, working directory, capture
    timestamp, and any explicit workspace-scope identifiers needed to restore a
    scoped session after app restart.
  - Ordinary launches read and write one canonical layout across display
    changes. When Toastty first migrates an older display-specific store, it
    copies the most recently updated valid display layout into the canonical
    profile and retains the legacy display profiles as local recovery copies.
    If that replaces an older `default` profile, the older profile is also
    preserved under a recovery-only profile ID before migration completes.
    Explicit `TOASTTY_LAYOUT_PROFILE` overrides remain isolated and do not fall
    back to the canonical user layout.
- `~/.toastty/annotation-styles.json`
  - The global annotation color map: one named or `#RRGGBB` color token per
    annotation key, shared across workspaces and layout profiles. First use
    records automatic as well as explicit colors so a live key cannot be
    recolored by another annotation call. Contains only keys and color tokens,
    never chip text or URLs. Runtime-isolated instances keep their own copy
    inside the runtime home.
  - The read-only `annotation.keys` app-control query exposes all registered
    key strings in the current runtime, including historical keys, to
    automation callers even when a managed session is workspace-scoped. Keys
    are caller-authored and may contain sensitive semantic labels. The query
    does not expose the stored colors, workspace IDs, usage counts, chip text,
    or URLs.
  - To remove a mistakenly disclosed historical key, quit every Toastty
    instance using that runtime home, remove that key's entry from
    `annotation-styles.json`, and relaunch Toastty. Do not edit the file while
    Toastty is running because the in-memory registry remains authoritative.
- `~/.toastty/recent-right-panel-items.json`
  - The locally persisted Recently Opened list for right-panel browsers, local
    document paths, and Scratchpad document IDs/titles. The list contains up to
    20 items and may contain URLs or local paths that identify the supporting
    material you opened.
- `~/.toastty/task-records.json`
  - Every task you or an agent created: its text and title, the chosen
    workspace, project directory, agent, model and effort, setup state, and the
    IDs of its task space and agent session. Deleting a task removes its record.
- `~/.toastty/task-attachments/<task-id>/`
  - Toastty's copies of files attached to a task. They are removed when the
    task is deleted, or a week after Toastty first sees the task Done or
    Archived with its task space closed. The task record keeps the file names.
- `toastty-task-<task-id>/` in the system temporary directory, such as `/tmp`
  - A folder `toastty task get` gives the task's agent for temporary files.
    Toastty removes it, and Claude Code's temporary folders for the task's
    conversations, once the task is Done or Archived with its task space
    closed, unless a process still has a file in them open or a kept
    Scratchpad links to them. See [Temporary files](tasks.md#temporary-files).
- `~/.toastty/coordinator/`
  - The working directory of the coordinator's agent, created when you first
    open the coordinator, and a git repository of its own. Toastty writes the
    agent's instructions there (`AGENTS.md`, `CLAUDE.md`, `references/`) and
    creates `policy.md`, `ledger.md`, `friction.md` and `decisions.md` once;
    see [The coordinator's folder](tasks.md#the-coordinators-folder). The
    policy holds your rules for your tasks, and the ledger holds task titles
    and what the coordinator did. `friction.md` holds what the coordinator
    saw slow your work, with task titles, and `decisions.md` holds task IDs,
    pull request addresses and what you decided. The coordinator's daily
    list is a message in its chat. An earlier version also wrote the list to
    a Scratchpad document, "Waiting on you", with task titles; such a
    document is kept in `scratchpad-documents/` as every Scratchpad is, and
    closing the coordinator's workspace leaves it.
  - Before Toastty starts Claude Code there, it marks this one folder as
    trusted in Claude Code's config file: `~/.claude.json`, or `.claude.json`
    in `CLAUDE_CONFIG_DIR` when Toastty's environment or the `claude`
    profile sets it. It changes only that folder's
    `hasTrustDialogAccepted` entry and leaves the rest of the file as it
    was. See [The coordinator](tasks.md#the-coordinator).
  - `attachments/<message-id>/` holds Toastty's copies of the files you
    attached to a quick entry message for the coordinator. Toastty removes
    a message's copies when you remove the waiting message, and otherwise
    7 days after it made them.
- `~/.toastty/coordinator-queue.json`
  - The messages you sent to the coordinator, from its chat or from quick
    entry, that its prompt has not taken yet. A message leaves the file when
    it is typed or removed. Closing the coordinator's workspace removes the
    file.
- `~/.toastty/coordinator-workspace.json`
  - The IDs of the coordinator's workspace and terminal, so that Toastty can
    mark that workspace as the coordinator's again after an older Toastty
    saved the layout without the mark. Closing the coordinator's workspace
    removes the file.
- `~/.toastty/recent-workspaces.json`
  - The title, root directory and close time of up to 20 recently closed
    top-level workspaces, for the task workspace picker.
- `~/.toastty/task-last-workspace.json`
  - The ID of the workspace your last quick entry task went to, so the panel
    starts on it.
- `~/.toastty/task-preset-usage.json`
  - The agent, model and effort presets you chose in quick entry, with a
    use count and the time of the last use, for the panel's Frequent list.
- `~/.toastty/task-webhooks.json` and `~/.toastty/task-webhook-outbox.json`
  - The task webhooks you added, their status and the requester's hint on
    where to find the key, and the events waiting to send with the task
    states they came from. Webhook secrets and approvals
    are in the login Keychain, not in these files.
  - The outbox file also holds what waits for the coordinator: the titles and
    stages of tasks that changed, and the time of its next check.
- Task webhooks
  - After you approve a webhook in the Tasks view, Toastty POSTs to its HTTPS
    address when a task needs you, merges, finishes, or is archived or
    deleted. Each event carries the task's ID, title, project path, external
    reference, stage, the question an agent asked you, the pull request URL
    and merge time. It never carries an agent's reply, the task's prompt or
    its attachments. See [Webhooks for task events](tasks.md#webhooks-for-task-events).
- Pull request checks for tasks
  - For each task that has a pull request link, is not Done or Archived, and
    whose pull request has not merged, Toastty runs your `gh pr view` with the
    pull request's URL to read its state, checks and review status from
    GitHub. It asks at launch, when the Tasks view opens and when an agent in
    the task space stops working. Then it asks again after 15 seconds while no
    answer came yet or an open pull request has running checks or unknown
    readiness, and after 2 minutes otherwise. This includes task spaces from
    before the update that carry a `PR #N` chip.
    `gh` uses its own GitHub sign-in. A merge you accept also goes to GitHub
    through `gh`. See [Stages](tasks.md#stages).
- Task triage
  - When you set `[triage] command` in `~/.toastty/tasks.toml`, Toastty sends
    each task's text and file names, the titles, root directories and
    guidelines of your open workspaces, and your agent profile names to that
    command on stdin. Where the command sends them, such as a model provider,
    depends on the command you chose.
- `~/.toastty/remote-access/devices.json`
  - Paired-device IDs, names, browser/native kind, scopes, timestamps,
    revocation state, and SHA-256 hashes of device credentials. Native records
    also contain the exact Tailscale login used for identity binding. Persistent
    native pairing-failure state is keyed by that identity so brute-force
    lockouts survive gateway restarts. Toastty never persists the credential
    tokens handed to browsers or native apps for gateway access. Push-enabled
    builds also store notification registration IDs, relay URLs and IDs, and
    the relay send token received from each enrolled phone. These are separate
    from gateway credentials. Pending push cleanup retains those records until
    the relay confirms revocation. The file and its parent directory
    use owner-only permissions (0600 file in a 0700 directory).
- `~/.toastty/remote-access/audit.json`
  - Up to 500 recent remote-access security and lifecycle events, including
    timestamps, action names, device IDs, and bounded non-identifying reason
    codes where relevant. It does not contain device names, message text,
    prompts, transcript content, credential values, pairing proofs, Tailscale
    logins, or gateway hostnames. The file and its parent directory use
    owner-only permissions.
- `~/.toastty/managed-agent-resume/`
  - Toastty-owned marker files for OpenCode and MiMo Code native resume records.
    Marker filenames are derived from hashed resume metadata. Marker contents
    include only provider plugin source, marker format version, and capture
    timestamp; the marker files do not store prompts, tool output, native
    session IDs, or working directories.
- `~/.toastty/scratchpad-documents/`
  - One JSON file per Scratchpad document, including the document ID, revision, title, optional purpose, optional live-session link metadata, and HTML content. Individual Scratchpad content is limited to 1,048,576 UTF-8 bytes. Closing a panel retains its saved document but removes its active session binding.
- `~/.toastty/shell/` (created by `Toastty > Install Shell Integration…`)
  - Managed shell-integration snippets. The installer also appends a `source` line to your shell init file (`~/.zshrc` for zsh, `~/.bash_profile` or `~/.profile` for bash, `~/.config/fish/config.fish` for fish).
- `~/.toastty/hooks/agent-hook`
  - An executable but inert, fully commented starter template that Toastty creates once and never overwrites. Toastty invokes it only when the user points the `agent-hook` config key at this path or another trusted executable.
- `~/.toastty/skills/` (created only through `Toastty > Manage Toastty Skills…` or by the user)
  - User-authored skill packages (`<name>/SKILL.md` plus supporting files). Toastty scans this directory read-only. Anything you (or an agent acting on your request) put here becomes agent-visible instructions in managed Codex, Claude Code, Cursor, Grok Build, OpenCode, MiMo Code, and Pi sessions, and is copied into the snapshot and cache locations below.
- `~/.toastty/agent-plugins/codex/`
  - Per-Codex-home receipt sidecars under `homes/<key>/` recording the verified plugin cache identity, so later managed launches can byte-verify without running Codex. A custom `CODEX_HOME` receives its own hashed `homes/<key>/` entry.
  - These receipts validate cached plugin bytes; they do not establish ownership of the managed profile file.
- `~/.toastty/agent-plugins/claude/`
  - Immutable validated Toastty plugin copies staged once and passed to managed Claude Code and Cursor processes with `--plugin-dir`. The Cursor manifest includes a bundled hook forwarder that activates only with complete managed Cursor session context. The same staged `skills/` subtree is also the source Toastty points managed Pi (`--skill`), OpenCode, and MiMo Code (`skills.paths` inside their config-content JSON) launches at directly — Cursor/Pi/OpenCode/MiMo Code delivery introduces no separate copy and no new on-disk location. Toastty does not register these copies in Claude's or Cursor's user configuration, and nothing is written to Cursor's, Pi's, OpenCode's, or MiMo Code's own config or data directories; the tree is only ever referenced per launch via an argv flag (Cursor, Pi) or per-launch environment JSON (OpenCode, MiMo Code).
- `~/.toastty/agent-plugins/user/`
  - Immutable content-addressed snapshots of the accepted user skill packages, built from `~/.toastty/skills/` and delivered only to managed launches (Claude and Cursor via a second additive `--plugin-dir`, Codex via the cache below, Pi via a second `--skill` flag, and OpenCode/MiMo Code via a second entry in the same `skills.paths` array), again with no separate copy or new write location per runtime.
  - A startup sweeper deletes only Toastty-owned artifacts under `~/.toastty/agent-plugins/` — superseded user snapshots and staged Claude plugin copies beyond the currently delivered one plus one previous verified fallback, and aged staging orphans. Receipts under `codex/homes/` are kept.
- `~/.toastty/codex-hooks/` (created by `Toastty > Set Up Agent Status Hooks…`)
  - A stable Codex hook forwarder script plus `telemetry-failures.log` when the forwarder cannot deliver hook events back to Toastty.
- `~/.toastty/run/managed-agent-launches/`
  - Owner-only per-launch directories for Claude, Codex, and Grok files that their
    processes can revisit after startup. Claude directories contain the merged
    settings JSON, hook script, and any helper failure log. Codex directories
    contain the TUI session record, a fallback notification script when needed,
    and any helper failure log. Grok directories contain hook configuration,
    forwarding and launch scripts, any helper failure log, and copies of the
    built-in and accepted user skill packages under `skills/x/toastty/.grok/skills/`.
    Grok skill copies have the same process lifetime as the other launch files.
    These directories contain launch configuration, skill instructions and
    resources, and bounded telemetry context, but no separate provider transcript.
  - Toastty records the owning process ID in a private marker: the launch shim
    records the exact spawned Codex or Grok process; Grok UI launches also use
    an exec wrapper to record absolute-path launches. Claude's launch helper uses
    Claude's reported process ID. Toastty removes a directory only after its
    managed session is inactive, a grace period has elapsed, and the recorded
    process ID is no longer present. A live or ambiguous PID is preserved rather
    than guessed about, including possible PID reuse. If this durable location
    cannot be used safely,
    Toastty falls back to the system temporary directory and then, if
    preparation still fails, launches without instrumentation. Grok requires
    durable storage and skips hooks when it is unavailable.
- `$GROK_HOME/hooks/toastty-<session-uuid>.json` (defaults to `~/.grok/hooks/`)
  - A per-launch symlink to Grok hook configuration in the private launch
    directory. Each hook checks the managed session and producer PID before
    forwarding metadata. Existing settings and hooks are preserved. Once the
    session is inactive and its owner is proven dead, Toastty removes only a
    symlink whose target still matches that launch; unlink failures are retried.
- Toastty-owned files inside `$CODEX_HOME` (written automatically for supported managed Codex launches)
  - `$CODEX_HOME/plugins/cache/toastty/toastty/` and, when user skills are accepted, `$CODEX_HOME/plugins/cache/toastty-user/toastty-user/`: Toastty's plugin cache subtrees, produced by installing the plugin into a throwaway Codex home with the local Codex CLI, digest-verifying the bytes, and swapping them in atomically. User-authored skill content is copied into the `toastty-user` subtree.
  - `$CODEX_HOME/toastty-managed.config.toml`: a Toastty-owned profile overlay that enables those cached plugins only for processes launched with `--profile toastty-managed`. Its exact full-line ownership marker may appear anywhere because Codex can prepend profile-scoped settings. Toastty preserves those settings and unrelated TOML content when it refreshes its plugin entries; an existing file without the marker is treated as foreign and is never overwritten. The user's `config.toml` is never written by skills delivery (the only exception is the one-time legacy cleanup edit below), and ordinary Codex sessions are unaffected.
  - The startup sweeper also removes aged Toastty-owned transient litter (`.toastty-staging-*` / `.toastty-old-*` directories left by interrupted cache swaps) inside `$CODEX_HOME/plugins/cache/toastty/` and `$CODEX_HOME/plugins/cache/toastty-user/`; nothing else inside `CODEX_HOME` is touched by cleanup.
  - On the first provisioning after updating from an older Toastty, a one-shot cleanup deregisters the retired Toastty marketplace through Codex and removes the old `~/.toastty/codex-plugin/` staging. It also performs a one-time surgical edit of the user's `$CODEX_HOME/config.toml`: only the `[[skills.config]]` blocks the old mechanism wrote with `name = "toastty:…"` are removed (they would otherwise suppress the newly delivered skills); every other line is preserved byte-identically, and the original file is first backed up as `~/.toastty/agent-plugins/codex/homes/<key>/config-backup-<timestamp>.toml` — never written inside `$CODEX_HOME`.
  - Removing skills delivery means deleting only these Toastty-owned cache subtrees, the overlay, and the receipts; each is inert for ordinary sessions and safe to delete at any time.
- Global and repository-local skill directories
  - Toastty does not inspect, move, remove, or back up entries under `~/.codex/skills`, `~/.claude/skills`, `~/.cursor/skills`, `~/.agents/skills`, a repository's `.agents/skills`, Pi's `.pi/skills` or `$PI_CODING_AGENT_DIR/skills` (default `~/.pi/agent/skills`), or OpenCode/MiMo Code's project or home `.opencode/skills`, `.claude/skills`, `.agents/skills`, or `.mimocode/skills`. The skills sheet only provides manual guidance if separately installed copies cause duplicate entries or, for OpenCode/MiMo Code, unpredictable per-launch collisions.
- `~/.codex/hooks.json` (updated by `Toastty > Set Up Agent Status Hooks…`)
  - Toastty adds or updates only its own Codex hook entries while preserving unrelated hooks. Skills provisioning, repair, upgrades, and manual removal do not modify this file.
- `~/.cursor/hooks.json` and `~/.cursor/cli-config.json`
  - Toastty does not read or write these files for Cursor integration. Managed Cursor hooks and skills arrive through the launch-scoped plugin directory, so existing user and third-party configuration remains independent.
- Temporary launch artifact directories under the system temporary directory for managed agent sessions.
  - OpenCode and MiMo Code launches include a Toastty-owned per-session plugin file plus `telemetry-failures.log` when the plugin cannot deliver status events back to Toastty. The failure log records event type, session context, exit status, and CLI stderr, not full provider event payload JSON. These artifacts are removed when the managed session stops.
- `~/.toastty/history/pane-journals/`
  - Toastty-owned per-pane restore journals used by `zsh`, `bash`, and `fish` shell integration. These are imported into in-memory shell history on restore, but Toastty does not replace the shell's primary shared history file. For fish, Toastty skips pane-journal import and writes when `fish_history=''`.
- By default, `~/Library/Logs/Toastty/toastty.log`
  - Structured JSON logs.
- By default, `~/Library/Logs/Toastty/toastty.previous.log`
  - Rotated copy of the previous log file once the active log exceeds 5 MB.
- When runtime isolation is enabled for an isolated dev/test run, either by setting `TOASTTY_RUNTIME_HOME` directly or by setting `TOASTTY_DEV_WORKTREE_ROOT` and letting Toastty derive a runtime home under `artifacts/dev-runs/`:
  - `<runtime-home>/config`
  - `<runtime-home>/config-reference`
  - `<runtime-home>/annotation-styles.json`
  - `<runtime-home>/hooks/agent-hook`
  - `<runtime-home>/terminal-profiles.toml`
  - `<runtime-home>/command-palette-usage.json`
  - `<runtime-home>/workspace-layout-profiles.json`
  - `<runtime-home>/recent-right-panel-items.json`
  - `<runtime-home>/task-records.json`
  - `<runtime-home>/task-attachments/`
  - `<runtime-home>/recent-workspaces.json`
  - `<runtime-home>/task-last-workspace.json` and `<runtime-home>/task-preset-usage.json`
  - `<runtime-home>/task-webhooks.json` and `<runtime-home>/task-webhook-outbox.json`
  - `<runtime-home>/coordinator/`, `<runtime-home>/coordinator-queue.json` and `<runtime-home>/coordinator-workspace.json`
  - `<runtime-home>/remote-access/devices.json`
  - `<runtime-home>/remote-access/audit.json`
  - `<runtime-home>/managed-agent-resume/`
  - `<runtime-home>/run/managed-agent-launches/`
  - `<runtime-home>/run/managed-agent-helpers/` (one owner-only directory per Toastty process containing immutable copies of the bundled CLI and agent-launch shim; a later launch removes directories only when their recorded owner PID is proven absent)
  - `<runtime-home>/agent-plugins/` (user-skill snapshots, staging, and receipts stay isolated here; the user-skill SOURCE is not isolated — isolated instances read the real `~/.toastty/skills/` unless `TOASTTY_USER_SKILLS_ROOT` redirects it, the override automated harnesses use)
  - `<runtime-home>/scratchpad-documents/`
  - `<runtime-home>/history/pane-journals/`
  - `<runtime-home>/logs/toastty.log`
  - `<runtime-home>/instance.json`
  - a dedicated `UserDefaults` suite derived from that runtime-home path

## What the configured agent hook receives

When `agent-hook` is configured, Toastty executes that user-provided script for
managed-session lifecycle and status events. Each invocation receives, on stdin
and in `TOASTTY_*` environment values, session and workspace metadata: the
event name, session ID, agent ID, workspace and panel UUIDs, the session
working directory, the accepted previous/next status kinds, the launch reason,
and the current instance's CLI and automation socket paths. Prompts, terminal
output, file lists, and file contents are not included. The script runs with
your user account's full permissions and inherits the app environment; only
configure a script you trust. Toastty logs hook invocations, nonzero exits,
timeouts, and launch failures to its structured local log. See
[Agent Hooks](agent-hooks.md).

## Agent reads of terminal output

Agents can read terminal output through Toastty's automation socket in workspaces
they can automate. Reads are allowed by default. To disable reads by other
sessions, right-click the terminal header and turn off **Allow Agents to Read
This Terminal**. The setting persists with the workspace layout; the terminal's
own active managed session remains exempt.

An eye indicator in the terminal header shows reads by other sessions. Hover
over it to see the readers and recent read activity, or click it to change the
read setting. A crossed-out eye marks a terminal with reads disabled. This
setting controls Toastty's terminal-read API, not the permissions of processes
running on your Mac.

## What Toastty reads locally for agent status

- For managed Codex sessions, Toastty reads the per-launch TUI session record it
  requested through `CODEX_TUI_SESSION_LOG_PATH` for root-turn and approval
  context. After Codex identifies its native session file, Toastty also watches
  that rollout JSONL for collaboration-agent lifecycle and identity mapping.
  When a collaboration event supplies an exact child thread ID, Toastty may
  briefly inspect a bounded prefix of the matching local child rollout to read
  its effective model identifier and reasoning effort. This lookup accepts only
  complete `turn_context` records, retains only those two metadata fields in
  memory, and does not log rollout contents. If a hook-authoritative Codex root
  is ready or idle while an active child row remains, Toastty may also watch
  that exact child rollout for a top-level `task_complete` or `turn_aborted`
  envelope from the child's current run. That recovery parser decodes only the
  event timestamp, terminal type, and available thread/turn identifiers; it
  does not retain or log completion-message or conversation content. The
  watcher stops when the child finishes, starts a new run, the root resumes
  work, the parent rollout changes, or the managed session ends.
  Toastty derives child-agent IDs, task/display names, and available plaintext
  descriptions for the live sidebar; task names are limited to 80 characters,
  descriptions to 512 characters, and opaque encrypted descriptions are
  discarded. Per managed session, Toastty retains at most 64 pending and 64
  resolved subagent metadata correlations and 16 recent auto-reviewed turn IDs.
  Active collaboration rows and 120-second finish tombstones are not
  cardinality-capped. The launch-log watcher retains at most 65,536 compact
  deduplication fingerprints per stream; after that ceiling, it preserves
  existing duplicate protection but processes new observations without
  retaining additional fingerprints and records a local warning. This
  reconciliation state is memory-only and discarded with its owning session or
  watcher. Child-agent display names can appear in Toastty's structured local
  logs. Toastty does not modify the Codex rollout files.
- For managed Claude sessions, Toastty's injected hooks report live prompt and
  interaction transitions, and Toastty reads the local Claude transcript file
  associated with the exact provider-native session to project normalized
  conversation history for Remote Access. Toastty does not modify that file.
- For managed Grok sessions, Toastty forwards bounded event names, session and
  prompt IDs, timestamps, notification types, tool names and call IDs, working
  directory, and transcript path for status and native resume. Tool names and
  call IDs are each limited to 256 UTF-8 bytes. Activity labels use fixed tool
  categories; prompt text, tool arguments/output, and transcript content are not
  forwarded or projected to Remote Access. Up to 128 active or recently completed
  tool calls are retained in memory to correlate asynchronous hook delivery;
  completed records are discarded first, and session teardown clears this state.
- For managed Claude, Codex, Cursor, and Grok sessions, Toastty reads the short
  session name the provider CLI generated, so the sidebar and Remote Access
  clients can label a session with it. For Claude that is the newest `ai-title`
  record in the bound session's transcript; for Codex it is the newest matching
  record in `$CODEX_HOME/session_index.jsonl` (default `~/.codex`). For Cursor
  it is the `title` field of `chats/<workspace>/<conversation>/meta.json` under
  Cursor's config directory (`$CURSOR_CONFIG_DIR`, else
  `$XDG_CONFIG_HOME/cursor`, else `~/.cursor`): Toastty lists the workspace
  folders under `chats/` to find the conversation Cursor's hooks reported and
  reads only that `meta.json`, never the chat's `store.db` or prompt history.
  For Grok, it reads `generated_title` from `summary.json` beside the confirmed
  transcript path and checks the session ID in that file. It does not read the
  conversation log for titles. Toastty reads a bounded amount of each file when
  the native session is bound, its reported status changes, or a new Cursor
  conversation starts. For unnamed Claude, Codex, and Grok sessions, it also
  checks every two seconds during the first active turn, for up to 30 seconds.
  It never modifies these files. The resolved name is stored in the local session registry snapshot and
  can appear in Toastty's structured local logs; no other content from those
  files is retained.
- For managed OpenCode and MiMo Code sessions, Toastty's injected plugin
  forwards the title the provider keeps for the root session, taken from the
  provider's session events and its in-process SDK client. For Pi, the injected
  extension forwards a name the user set with `/name`. Toastty stores it like
  the names above and discards OpenCode's and MiMo Code's untitled
  `New session - <timestamp>` placeholder.
- For managed OpenCode, MiMo Code, and Pi sessions, Toastty's injected local
  plugin or extension reads the provider's current message snapshot and live
  lifecycle events to publish normalized conversation observations. Toastty
  retains at most 20,000 observations per managed session in process memory;
  they are not written as a separate transcript and are discarded when the
  Toastty app process exits. Pi's compact `pi-telemetry.jsonl` continues to
  exclude the full conversation batches.
- For managed Cursor sessions, the launch-scoped hooks forward prompt and final
  response text, plus an explicit model identifier when available. Toastty
  retains at most 20,000 conversation observations per managed session in
  process memory. It does not replay older chats or read Cursor's chat database
  for this feed. Prompts are limited to 64 KiB and responses to 48 KiB, with a
  visible marker when text is truncated. The feed is not written as a separate
  transcript and is discarded when the Toastty app process exits.
- For managed Claude, OpenCode, MiMo Code, and Pi sessions, the same injected
  local hooks or extensions may retain a bounded direct-child identity, display
  name, and provider-reported model or effort metadata for the live sidebar.
  Toastty omits unavailable fields and does not derive them from child prompts
  or tool output. This activity state is held in memory and discarded when the
  owning session stops; helper failure logs do not include full provider event
  payloads.
- During Codex skill preparation, Toastty invokes the resolved local Codex CLI
  against a throwaway Codex home to produce the canonical plugin cache bytes,
  and once per legacy install to deregister the retired marketplace mechanism.
  It does not read or write skill enabled state in the user's Codex
  configuration. During optional status-hook setup, Toastty reads the local
  hook file to manage only its own entries. Toastty does not send this state to
  a remote Toastty service.

## What Toastty creates temporarily

- Automation mode creates a Unix domain socket at a short temp path derived from the active runtime home when runtime isolation is enabled, otherwise under `$TMPDIR/toastty-$UID/events-v1.sock`, unless `TOASTTY_SOCKET_PATH` overrides it.
- Automation runs can also write screenshots and state dumps under `artifacts/` or the directory provided via `--artifacts-dir`.
- `Toastty > Send Diagnostics…` validates its bundled `toastty-send-diagnostics` skill and CLI, then copies a short agent handoff containing their runtime-resolved absolute paths. Opening the dialog or copying the handoff does not collect or upload anything. When an agent follows the skill, it first writes doctor output and a redacted diagnostics JSON bundle to private per-run temporary paths. The bundle includes app/runtime metadata, socket probe results, shell-integration checks, shell probe output when provided, recent complete-line tails of redacted Toastty logs, and a sanitized in-memory audit of recent automation socket requests when the running app can provide it.
- Browser panel screenshot actions can write user-selected PNG files, place PNG data on the macOS pasteboard, or write temporary agent-share screenshots under the system temp directory in `toastty-browser-screenshots/`.
- Browser and Scratchpad annotation sends can write temporary annotated PNG files under the system temp directory in `toastty-browser-annotations/`, then send the selected managed agent a prompt containing those file paths plus the title, viewport, and numbered comments. Browser feedback also includes the page URL when available; Scratchpad feedback identifies the document and revision without exposing the bundled renderer's file URL.

## Permissions and platform integrations

- Toastty requests macOS notification permission the first time it attempts to deliver a desktop notification.
- Apps launched inside Toastty can trigger macOS camera and microphone permission prompts. The Mac coordinator's dictation button also asks for microphone access when you start recording.
- Coordinator dictation sends the audio clip to OpenAI after recording ends. The request contains the API key and transcription model, but not your draft. The transcript goes into the editable draft and isn't sent to the coordinator until you send it. On macOS, the recording's private temporary file is removed when recording stops or is canceled, and the key is saved in the Mac Keychain. On Linux, the recording is held in memory and the key is stored in a user-only file in the active Toastty config directory.
- The `shortcut-trace.sh` automation script requires Accessibility and Automation permissions because it drives keyboard shortcuts through `osascript`.
- Sparkle checks `https://updates.toastty.dev/appcast.xml` for available updates. No usage data or telemetry is sent with the request.
- Agent-authored Scratchpad content can load HTTPS font files when the document declares them. Other Scratchpad-generated network access remains blocked by content security policy.
- Toastty does not request contacts, calendars, photos, or location access.

## Remote Access networking

When enabled, Toastty listens for Remote Access only on IPv4 loopback. The
intended remote path is a private Tailscale Serve HTTPS origin that proxies to
that local listener. Enabling Remote Access in settings or choosing its setup
or retry action can configure that private HTTPS mapping. Toastty reuses a
correct mapping and refuses to replace another service. New setup prefers
HTTPS port 443 and uses an available port from 8443 through 8447 if 443 is
occupied. The saved origin retains its port on later setup; Toastty does not
move existing pairings. The native client stores that complete URL with its
existing credential. Toastty does not publish a LAN listener or enable Tailscale
Funnel. Restoring enabled
access at startup does not change Tailscale; settings can check its existing
mapping without a change. Turning Remote Access off stops the local gateway
but leaves the Serve mapping configured. A successful mapping check does not
prove that a phone can connect through its tailnet. The configured Tailnet
origin is an exact allowlist, and a presented non-matching Origin is rejected
on every route.

A paired Toastty Mobile client, or a browser profile paired by an earlier
Toastty build, can receive normalized agent conversation content, status, a
bounded desktop status-detail excerpt, workspace/panel placement, and
working-directory metadata. New native pairings have read and send scope by
default. The current Mac UI can revoke one device, revoke all devices, or
disable Remote Access; it does not expose device-scope changes. Conversation
content travels over the private tailnet. Optional iPhone notifications use
the service described below. Network transport and tailnet
access remain subject to the user's Tailscale account, ACLs, DNS, and Serve
configuration. See [Remote Access](remote-access.md) for setup and revocation
guidance.

Workspace snapshots also describe open right-side panels across the workspace's
desktop tabs. A native client with read scope can request saved document
contents, Scratchpad HTML, and permitted local HTML assets for previews. File
access is bounded by the conversation's repository or recorded working
directory and files already open in the same workspace. Local HTML additionally
permits supported web assets from its containing directory; hidden files,
arbitrary neighboring documents, and paths escaping that directory are not
served as assets. These preview endpoints require native credentials and do
not accept legacy browser cookies. See [workspace panels and file
previews](remote-access.md#workspace-panels-and-file-previews) for the access
rules and mobile behavior.

Native pairing offers are memory-only. Their QR secret and fallback code are
discarded on success, cancellation, reissue, expiry, or when Remote Access is
disabled. Native credentials are bound to the exact Tailscale login stored in
the owner-only device file; the raw login, offer proofs, credential values, and
public gateway hostname are excluded from routine remote-access logs and audit
entries. The transcript tailer likewise does not put provider transcript paths
or filesystem error descriptions into its routine logs. Optional pending
interaction previews and status-detail excerpts travel only in bounded gateway
snapshots and are not copied to audit entries, logs, or diagnostics.

## Optional iPhone notifications

Notifications require explicit build configuration on both the Mac and iPhone
and the user's permission on the phone. Unconfigured builds hide the controls.
The signed TestFlight release workflow requires production notification
configuration. See [iOS Release CI](ios-release-ci.md) for the build requirements.

When enabled, the Mac sends the session title, Ready or Needs approval status,
and identifiers for the registration, pairing, conversation, and event to the
Cloudflare push relay configured in the build. Requests use the relay send token
for authentication. The relay sends the alert through Apple Push Notification
service (APNs). There is no title-hiding option. Agent-generated session titles
may summarize your prompt. Titles can also appear on the Lock Screen, depending
on iOS preview settings.

Task alerts, when the Mac runs tasks, send more. For a task that needs you,
the Mac sends the task's title, the reason (a question, a review, a stopped
merge, or a failed setup, move or cleanup), and identifiers for the task,
conversation and event. A question alert also carries the agent's question,
cut to 512 bytes, and a review or stopped-merge alert carries the pull
request number. The relay words the alert from these and sends it through
APNs; the question can show on the Lock Screen. Error text from a failed
setup, merge or cleanup stays on the Mac. See
[Task alerts](remote-access.md#task-alerts).

Apart from a task's question, notification delivery sends no message bodies,
tool output, or attached files to the relay.

Before sending a session alert, the Mac reads its screen-lock state and elapsed
time since keyboard or pointer input. These one-time checks need no Accessibility
or Input Monitoring permission. They do not read keystrokes, pointer positions,
or other input contents. Presence data is not stored, logged, or sent to the
relay. Alerts suppressed during active Mac use are discarded, not queued.

The relay retains the APNs device token and its hash, registration and pairing
IDs, hashes of the management and send credentials and verification nonce,
enrollment state with expiry and last-use times, and bounded event IDs, delivery
outcomes, and expiry times. A pending registration can also retain one fixed
verification outcome category and whether provider-token refresh was attempted.
These values are cleared on activation or
revocation and removed with expired registration cleanup. It contains no raw
Apple reason or response body. It also retains the APNs signing key as a Cloudflare
secret and caches an Apple provider token. Session and task titles, and a task's question, are forwarded for
delivery, not stored in the relay database.

The iPhone stores its enrollment state, APNs device token, relay credentials,
pending cleanup records, and a count of test notifications that did not arrive
in a non-synchronizing Keychain item. The Mac keeps
its relay send authority in the protected device file described above. Turning
notifications off or unpairing retains pending revocation records until the
service accepts cleanup. Alerts already sent can still arrive.

The iPhone's bounded diagnostic log records fixed setup events and result
categories, HTTP status, a bounded retry delay, and registration numbers local
to the current app run. It contains no registration UUIDs or pairing IDs. These
records stay in memory unless the user enables Gateway system logging, which
mirrors the same fixed categories and numeric details to the device system log.

See [iPhone notifications](remote-access.md#iphone-notifications) for permission
and revocation behavior, and the [push relay runbook](../workers/push/README.md)
for development configuration and separate production activation requirements.

## Diagnostics upload

Toastty does not upload diagnostics automatically. The diagnostics flow is:

1. `toastty doctor` can run local checks and print remediation hints without writing a bundle or uploading anything. It reads local state and pings the local Toastty automation socket when one is present.
2. `toastty diagnostics collect` writes a local redacted JSON bundle and prints a human summary. It embeds recent complete-line log tails, without changing the source log files, and reduces those tails as needed to keep the reviewed bundle below the upload limit.
3. You review the JSON bundle.
4. Only after explicit approval, `toastty diagnostics submit --file <path> --yes` uploads that exact reviewed file to the Toastty diagnostics Worker. If the user provides follow-up contact details, `--contact <text>` can include them in the submitted diagnostics note without changing the local reviewed file.

In a supported managed session, a user can say “send Toastty diagnostics” to
invoke the shipped `toastty-send-diagnostics` skill. The **Send Diagnostics…**
menu instead copies a direct pointer to that same bundled skill and CLI, so it
does not depend on successful skill discovery. In both paths, the initial
request authorizes local collection only; the skill requires a separate
post-review approval before upload.

The uploaded report is stored in Cloudflare R2 under a temporary `reports/`
prefix. R2 lifecycle rules must delete that prefix after the configured
retention window; the bundle's `expiresAtMs` field is metadata only. Submitted
reports still contain diagnostic context such as local paths, socket paths,
runtime labels, shell init-file status, supported agent CLI resolution from the
probe, redacted embedded log text, and sanitized recent automation request
metadata such as command IDs, caller session IDs, selector IDs, boolean flags,
outcome, and duration. Toastty does not include freeform automation payload text
such as terminal input, pasted content, argv, environment values, file lists, or
file contents in that automation audit.

Contact text passed with `--contact` is intentionally included in cleartext in
the submitted diagnostics note so the developer team can follow up. Do not use
`--contact` for secrets or other unrelated private data.

Toastty diagnostics reports are retrieved through the diagnostics Worker admin
endpoint with `x-toastty-admin-key`; agents should use the repo-local
`toastty-diagnostics` skill rather than direct R2 credentials. The admin list
endpoint can return recent report IDs, submission times, expiration times,
optional admin URLs, app/runtime/socket summary fields, and diagnostics note
previews when present, but not full bundles, raw logs, environment values, or
secret-scan finding details. If the optional notification webhook is configured,
Toastty sends a summary-only notification containing the report ID, admin fetch
URL, a suggested `$toastty-diagnostics` prompt, and bounded summary fields. The
notification does not include the full diagnostics bundle, freeform note text,
raw logs, environment values, or secret-scan finding details.

## Logging behavior

Default logs are persistent so GUI builds have a supportable place to write diagnostics.

Logs can include:

- local file paths
- working directories
- config paths
- socket paths
- panel, workspace, and window identifiers
- runtime and error diagnostics

If you do not want a persistent log file:

- set `TOASTTY_LOG_FILE=none`, or
- set `TOASTTY_LOG_DISABLE=1`

You can also redirect logs to a custom path with `TOASTTY_LOG_FILE=/path/to/file.log`.

Each log line is one JSON object. To follow the default log:

```bash
tail -f ~/Library/Logs/Toastty/toastty.log | jq
```

`TOASTTY_LOG_LEVEL` sets the minimum level, and `TOASTTY_LOG_STDERR=1` also mirrors logs to stderr. See [Environment and Launch Flags](environment-and-build-flags.md#logging) for every logging variable and its default.

## Ghostty note

Toastty embeds Ghostty through a locally supplied `GhosttyKit.xcframework`. That artifact is built outside this repository.

For public releases, the recommended Ghostty build disables Sentry:

```bash
zig build -Demit-macos-app=false -Demit-xcframework=true -Dxcframework-target=universal -Dsentry=false
```

That keeps Toastty local-only and avoids initializing Ghostty crash reporting inside the embedded runtime.
