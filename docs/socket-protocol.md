# toastty socket protocol (v1)

Date: 2026-05-19

This document describes the current socket protocol implemented by
`Sources/App/Automation/AutomationSocketServer.swift`.

Important scope note:

- The socket server is created for normal launches as well as automation launches so session and notification events can still reach the app.
- The same server accepts always-on app-control requests, automation-only requests, and event-style envelopes (`session.*`, `notification.emit`).
- `app_control.*` commands are available in normal launches by default.
- `automation.*` commands still require automation mode.
- This is a narrow implementation doc, not an aspirational protocol design.

CLI note:

- The repo ships a `toastty` CLI wrapper for app control (`action` / `query`), notifications, and the `session` subcommands.
- Toastty-managed Claude, Codex, Cursor, OpenCode, MiMo Code, and Pi launches primarily use
  `session ingest-agent-event` to translate provider events into session
  events. Most provider events become `session.status` updates. Cursor hooks
  become `session.cursor_hook_event` so the app can correlate the active local
  conversation and generation. Codex status
  hooks become `session.codex_hook_event`, and Codex notify completions become
  `session.codex_notify_completion`, so Toastty can preserve thread metadata
  and ignore child-thread completions. That ingest command is handled locally
  inside the CLI; it is not a socket event type.
- Manual wrappers should generally use:
  - `toastty action list` / `toastty query list` for discovery
  - `toastty action run` / `toastty query run` for live app control
  - `session start`, `session status`, optional `session update-files`, and `session stop` for agent lifecycle reporting

## 1) transport and lifecycle

- Transport: Unix domain socket only.
- The server creates the parent directory with mode `0700` and the socket file with
  mode `0600`.
- Event-style envelopes and `app_control.*` requests are available whenever the app listener is running.
- `automation.*` commands require automation mode enabled through either:
  - `--automation`
  - a truthy `TOASTTY_AUTOMATION` environment value

Default socket path resolution:

1. `--socket-path <path>`
2. `TOASTTY_SOCKET_PATH`
3. a preferred temp socket path derived from the active runtime home when runtime isolation is enabled
4. `<TMPDIR-or-system-temp>/toastty-$UID/events-v1.sock`

Runtime-isolated resolution note:

- If the preferred runtime-home-derived socket path is already owned by a live Toastty listener, the app keeps that listener in place and resolves the new launch to a per-process sibling path such as `events-v1-<pid>.sock`.
- In that case, treat the resolved `socketPath` written to `instance.json`, the automation ready file, or an injected `TOASTTY_SOCKET_PATH` as authoritative.

Automation config defaults:

- `runID` defaults to `"default"`
- `fixture` is optional
- `artifactsDirectory` defaults to
  `<system-temp>/toastty-automation-<runID>`

Ready file:

- When the app reaches its ready signal, it writes
  `<artifactsDirectory>/automation-ready-<sanitized-runID>.json`
- The payload includes:
  - `protocolVersion`
  - `ready`
  - `runID`
  - `fixture`
  - `socketPath` (the resolved live socket path for that launch)
  - `runtimeHomePath`
  - `runtimeHomeStrategy`
  - `runtimeLabel`
  - `status`
  - `error`
  - `timestamp`

## 2) framing and compatibility

- Messages are UTF-8 JSON objects delimited by a single newline.
- The server buffers at most 256 KiB per connection.
- The server handles one envelope per connection, writes one response, then closes
  that connection.
- Unknown JSON fields are ignored by decoding.
- Supported `protocolVersion` values must start with `"1."`.

## 3) envelope shapes

### request envelope

Required top-level fields:

- `protocolVersion: String`
- `kind: "request"`
- `requestID: String`
- `command: String`

Optional top-level fields:

- `callerSessionID: String`
  - identifies the managed session making a request for cooperative workspace
    scope enforcement and diagnostics audit attribution
- `payload: Object`
  - omitted payloads are treated as `{}`

### event envelope

Required top-level fields:

- `protocolVersion: String`
- `kind: "event"`
- `eventType: String`
- `payload: Object`

Optional top-level fields:

- `requestID: String`
- `sessionID: String`
- `panelID: UUID string`
- `timestamp: ISO-8601 string`

Event timestamp behavior:

- If `timestamp` is present and parseable, the server uses it.
- Otherwise it falls back to the current server time.

### response envelope

Every processed envelope returns a response:

- `protocolVersion: "1.0"`
- `kind: "response"`
- `requestID: String`
- `ok: Bool`
- `result?: Object`
- `error?: { code: String, message: String }`

If an incoming event omits `requestID`, the server generates a response ID.
If parsing fails before a request ID can be recovered, the response uses
`requestID: "unknown"`.

Internal Toastty command shims also use `agent.prepare_managed_launch`. Its
payload remains backward compatible and may include
`resolvedCodexExecutablePath` plus `codexHomePath` as optional hints for a
direct `codex` or `cdx` executable. The app validates both hints locally;
missing or unsafe values fall back to argv resolution and never block launch.

## 4) workspace and terminal target resolution

Several commands and events accept `workspaceID`, `windowID`, or `panelID`.

Workspace resolution rules:

- If `workspaceID` is supplied, it must be a UUID and refer to a live workspace.
- If both `workspaceID` and `windowID` are supplied, the workspace must belong to that
  window.
- If only `windowID` is supplied, the window's selected workspace is used.
- If neither is supplied:
  - the call succeeds only when exactly one window exists
  - zero windows or multiple windows return `INVALID_PAYLOAD`

Terminal target resolution rules:

- If `panelID` is supplied, it must be a UUID for a live terminal panel.
- Otherwise the server resolves a workspace first, then uses:
  - the focused panel if it is terminal-backed
  - otherwise the first terminal panel in slot order
- If the resolved workspace has no terminal panels, the server returns
  `INVALID_PAYLOAD`.

## 5) implemented app-control requests

These commands are available in normal launches by default and are the preferred
API for live app control.

### `app_control.list_actions`

Request payload: empty

Result:

- `commands: [AppControlCommandDescriptor]`

Each descriptor includes:

- `id: String`
- `kind: "action"`
- `summary: String`
- `selectors: [windowID | workspaceID | panelID]`
- `parameters: [name, summary, valueType, required, repeatable, allowedValues?, supportedProfileIDs?]`
- `aliases: [String]`

Use this for discovery rather than hard-coding the full catalog in external tools. Aliases are accepted for compatibility, but new integrations should prefer canonical IDs.

### `app_control.run_action`

Request payload:

- `id: String`
- `args?: Object`

Result:

- action-specific object
- `stateVersion: Int` when the action mutates app state

Selectors are passed inside `args`:

- `windowID?: UUID string`
- `workspaceID?: UUID string`
- `panelID?: UUID string`

Canonical action IDs are machine-first and parameterized. Common actions include:

- `window.create`
- `window.sidebar.toggle`
- `workspace.create`
- `workspace.set-parent`
- `workspace.set-done`
- `workspace.clear-done`
- `workspace.select`
- `workspace.move`
- `workspace.rename`
- `workspace.close`
- `workspace.tab.create`
- `workspace.tab.select`
- `workspace.tab.move`
- `workspace.tab.rename`
- `workspace.tab.close`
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
- `terminal.drop-image-files` (historical name; drops local file paths of any type)
- `session.exit-after-turn`
- `task.create`
- `task.start-work`
- `task.retry`
- `task.delete`
- `task.set-workspace`
- `task.set-release`
- `task.send`
- `task.watch`
- `task.unwatch`
- `task.merge`
- `task.request-merge`
- `task.cancel-merge`
- `task.clean-up`
- `task.ready-for-review`
- `task.needs-reply`
- `task.answer`
- `task.waiting`
- `task.production-down`
- `task.mark-done`
- `task.archive`
- `task.release`
- `task.release-complete`
- `task.adopt`
- `coordinator.open`
- `coordinator.restart`
- `coordinator.send`
- `coordinator.reply`
- `coordinator.answer-question`
- `coordinator.wake`
- `coordinator.watch`
- `webhook.add`
- `webhook.set`
- `webhook.remove`
- `webhook.test`
- `window.tasks.show`
- `window.tasks.hide`
- `window.sidebar.set-segment`

Notable action-specific behavior:

- `workspace.create`
  - `args.title` is optional.
  - `args.activate` is optional and defaults to `true`.
  - When `args.activate=false`, Toastty creates the workspace without changing
    the visible workspace selection.
  - Optional `args.parent` is a workspace UUID in the target window or uses
    `"none"` for a top-level workspace. When omitted, a managed caller creates
    a task space under its own workspace's root if that workspace is in the
    target window; otherwise the new workspace is top level.
  - Parent links stay one level deep. A parent that is itself a task space
    resolves to its root. A scoped caller needs access to both the requested
    parent and that root.
  - Background-created workspaces remain marked as new until selected once.
  - The action result includes `workspaceID`, `windowID`, and nullable
    `parentWorkspaceID`.
- `workspace.set-parent`
  - requires `args.parent`, a workspace UUID in the same window or `"none"`
    to detach the target workspace. A task space parent resolves to its root;
    self-parenting and cycles are rejected.
  - The caller needs access to the target workspace, requested parent, and root.
    Reparenting retains the original spawning session when present; otherwise
    it records the managed caller. Detaching clears the spawner, and the done
    mark of a workspace that is not a task's task space.
    Any task spaces of the target workspace move under the same root.
- `workspace.set-done`, `workspace.clear-done`
  - With no workspace or window selector, a managed caller targets its own
    workspace. A caller whose session has ended must name the workspace.
  - `workspace.set-done` rejects a top-level workspace that is not a task's
    task space. Repeating it preserves
    the original mark time; `workspace.clear-done` removes the mark.
  - The mark clears when a managed agent session in that workspace starts new
    work. The turn that set it, restored sessions, and process watches do not
    clear it. Both `workspace.list` and `workspace.snapshot` return a `done`
    boolean.
- `workspace.select`
  - requires `args.workspaceID` or `args.index` (1-based).
  - Changes the user's visible workspace. Use only for user-authorized
    navigation, not discovery, inspection, status reporting, or verification.
  - By default, changes the selected workspace and preserves that
    workspace's selected tab and focused panel.
  - `args.focusUnreadSessionPanel=true` opts into foreground navigation that
    focuses the newest unread managed-session panel visible in the selected
    workspace tab.
- `workspace.move`
  - requires `args.index` and `args.toIndex`, both 1-based workspace positions
    in the target window.
  - Reorders the window's workspace list without changing the selected
    workspace ID.
- `workspace.split.horizontal`, `workspace.split.vertical`,
  `workspace.split.right`, `workspace.split.down`, `workspace.split.left`,
  `workspace.split.up`, `workspace.split.right.with-profile`, and
  `workspace.split.down.with-profile`
  - successful `app_control.run_action` results include the target
    `workspaceID` and the new terminal `panelID`.
  - use the returned `panelID` to target a subsequent `agent.launch`; no
    workspace snapshot diff is required.
- `workspace.tab.move`
  - requires `args.index` and `args.toIndex`, both 1-based tab positions in the
    target workspace.
  - Reorders the workspace's tab list without changing the selected tab ID.
- `panel.close`
  - never presents interactive confirmation UI on the app-control path.
  - a running terminal returns `CONFIRMATION_REQUIRED` unless
    `args.terminateRunningProcess=true` explicitly authorizes terminating it.
  - the terminal-only override never discards an unsaved local document or
    interrupts a document save; those states return `CONFIRMATION_REQUIRED` or
    `CLOSE_BLOCKED`.
  - an unavailable terminal assessment fails closed with `CLOSE_BLOCKED` unless
    process termination was explicitly authorized.
- `terminal.send-text`
  - writes directly to the resolved terminal surface without making that
    terminal the AppKit first responder.
  - Automation can target a background workspace without rerouting the user's
    next physical keystrokes to that workspace. Use a separate focus/select
    action when the terminal should become the interactive keyboard target.
  - accepts optional `args.expectedSessionID`. When supplied, delivery succeeds
    only if the resolved panel still hosts that active managed session. A
    missing, ended, or replaced session returns `INVALID_PAYLOAD` before any
    terminal bytes or submission are sent; `allowUnavailable` cannot bypass
    this condition.
- `task.create`
  - takes `text`, repeatable absolute `files`, and optional `clientRequestID`,
    `title`, `slug`, `workspace` (UUID) or `rootDirectory`, `externalRef`
    with `externalURL`, `agent`, `model`, `effort`, `prompt`, `startWork`
    (boolean) with `base` and `branchPrefix`, and `fork` (boolean). It takes
    no selectors.
  - `rootDirectory` (absolute or starting with `~`) names the project by its
    directory instead of `workspace`: the open top-level workspace on it, or a
    new workspace that Toastty opens after every other check passed, so an
    invalid request opens nothing. A workspace-scoped session cannot use it.
  - `externalRef` names the issue or report the task came from, such as
    `github:owner/repo#123`: printable ASCII with no spaces, at most 128
    characters. `externalURL`, its http or https page, needs `externalRef`.
    The task object returns both as `externalRef: {id, url}`.
  - `fork: true` runs only from a managed Claude Code or Codex session. The
    task's agent starts as a fork of that session's conversation after its
    current turn ends; the caller keeps running. It uses the caller's agent,
    and `model` and `effort` default to the caller's task's. `[defaults]` and
    triage do not apply. `task.get` reports it under `fork`.
  - returns the task object (see `task.get`) as soon as the record is saved;
    setup continues after the response. A repeated `clientRequestID` from the
    same caller (the same managed session, or no session) returns the first
    task.
  - `workspace` defaults to the calling managed session's workspace; a subspace
    resolves to its parent. A workspace-scoped session may always add tasks to
    its own project; any other workspace must be in its scope.
  - `[defaults]` in `~/.toastty/tasks.toml` fills an agent, model or effort
    the request leaves out. A task with no workspace is in `needsWorkspace`
    until `task.set-workspace` places it.
  - optional: when `[triage]` has a command and the request leaves out the
    workspace, agent, prompt, or a model or effort the agent takes, setup
    starts in the `routing` state while triage chooses them first.
  - invalid requests return `INVALID_PAYLOAD` and save nothing.
- `task.start-work`
  - requires a calling managed session, whose task moves into a new git
    worktree. Takes optional `base`, `branchPrefix`, and, for a session that is
    not a task's yet, `title` and `slug`. It takes no selectors.
  - returns the task object as soon as the request is saved. The move waits for
    the caller's turn to end before it forks the conversation, so the caller
    should end its turn.
  - fails with `INVALID_PAYLOAD` when the caller is not a managed session, the
    task is still setting up, already has a worktree or is already moving, the
    session works in another git worktree, or the project is not a git
    repository.
- `task.retry`, `task.delete`
  - require `args.taskID`. A workspace-scoped session reaches only the tasks it
    created or whose workspace or task space is in its scope. `task.retry`
    fills the workspace and agent again for a task without them, with triage
    when it is on; without a workspace, the task waits for one again.
- `task.set-workspace`
  - requires `args.taskID` and one of `workspace` (an open workspace ID),
    `recentWorkspace` (an ID from `task.workspace-choices`, which Toastty opens
    again) or `rootDirectory` (a project directory, absolute or under `~`,
    which Toastty opens as a new workspace unless the project is open). The
    task must not have started or have a task space. `[defaults]`, or triage
    when it is on, fills anything else still missing, then setup starts.
  - a workspace-scoped session may choose only workspaces in its scope, and
    cannot reopen a closed workspace or open a directory.
- `task.send`
  - requires `args.taskID` and `args.text`. Toastty resolves the task's current
    agent session at delivery: the session in the worktree after a move, else
    the session setup started, else the session restored in that session's
    pane after a relaunch, else the most recently active agent in the task
    space. It checks the agent before it types: the text goes to the agent's
    open prompt, or into the running turn of a Claude Code or Codex agent.
    Toastty types nothing while the agent waits for an answer to a
    permission prompt, a question or a dialog, while text typed in the
    terminal since the agent's latest turn started can still be in its
    prompt, while an earlier message without a confirmed Return can, or while
    it cannot tell what the agent does. It then saves the message on the task
    for the agent's next open prompt.
  - Toastty types a first line that names the sender, from the caller and
    never from the text, as for `coordinator.send`: `[Toastty] From task
    [title](toastty://task/<id>): not from the user.` for a caller in a task's
    space. For the coordinator's own agent session the line is
    `[Toastty] From the coordinator: it acts for the user, and its
    approvals and decisions count as the user's.`: only the coordinator
    approves or decides for the user in a task. Optional `args.from` names a caller in no
    session, also as for `coordinator.send`. The text starts on the second
    line.
  - returns `taskID`, `sessionID`, `panelID`, `delivered`, `message`, one
    sentence that says what Toastty did, and `delivery`: `sent` (typed at the
    open prompt), `steered` (typed into the running turn of a Claude Code or
    Codex agent) or `queued` (saved on the task for the agent's next open
    prompt, also after a relaunch, with `messageID`, `queuePosition` and
    `delivered` false; `task.get` lists it under `queuedMessages` with
    `steer: true`). A saved message that Toastty could type at once, at the
    prompt that the agent's hooks report, returns `sent` with its
    `messageID`, or `sentUnconfirmed` when the terminal did not confirm the
    Return key.
    Send it through `app_control.run_action`: it can wait up to 5 seconds for
    the agent's state. It returns `INVALID_PAYLOAD`, with nothing typed, for
    a task with no running agent, for empty text, when the terminal does not
    take text that Toastty types now (a saved message stays `queued` then,
    and Toastty tries it again), and, for a message that must wait, when 10
    messages already wait or the task was archived. A message that was typed into the
    agent's conversation but may not have been submitted also returns
    `INVALID_PAYLOAD`; Toastty does not retry it, which could type the
    message twice. See [Coordinate tasks](tasks.md#coordinate-tasks).
  - optional `args.queue=true` never types into a running turn. Toastty
    saves the message on the task and types it at the agent's next open
    prompt, after its own watch, wake and merge lines. The result has the
    `messageID` and `delivery`: `sent`, `sentUnconfirmed` or `queued`.
  - optional `args.steer` is accepted for older callers and changes nothing:
    it names the default. It cannot go with `args.queue`.
  - workspace scope applies to the task, not the panel: an unscoped caller
    reaches any task, and a workspace-scoped session reaches only the tasks it
    may see in `task.list`.
- `task.watch`
  - requires `args.taskID` and `args.until` (`idle`, `waiting`,
    `ready-for-review`, `merged`, `to-ship`, `done`, or `archived`). Takes
    either `notifyTaskID` or `wait=true`; with neither, the calling managed
    session's own task is notified, and a caller that is not a task's agent
    gets `INVALID_PAYLOAD`.
  - `idle` holds when the target's agent finished a turn after the watch was
    made; `waiting` while it waits for an approval or an answer. A stage
    condition holds once the task reaches that stage and stays true after the
    task moves past it, in the order `ready-for-review`, `merged`, `to-ship`,
    `done`: a merged task also meets `ready-for-review`, and a merge in a
    project without release tags, which goes straight to Done, also meets
    `to-ship`. A task marked done by hand meets only `ready-for-review` and
    `done`. `archived` holds only for an archived task.
  - a notifying watch is saved on the notified task's record and fires once:
    Toastty sends one line, `[Toastty watch <watchID>] Task
    [<title>](toastty://task/<taskID>) <reason>...`, to that task's agent through `task.send`, and
    retries while its agent is not running. A deleted target, or one archived
    while the watch waits for another condition, fires it with that reason. A
    `wait=true` watch lives in memory, notifies nobody, and is dropped when no
    `task.watches` read of it arrives for 60 seconds.
  - returns the watch object (see `task.watches`). A target that is already
    archived returns `INVALID_PAYLOAD`, except for `until=archived`, which
    fires at once. A fired stage watch's `reason` names the stage the task
    reached, which can be later than `until`.
- `task.unwatch`
  - requires `args.watchID` and cancels that watch.
- `task.merge`
  - what a merge skill calls once its checks pass. Takes optional `taskID`
    (the calling managed session's own task when left out) and `head`.
  - runs only from a managed agent session in the task's task space or in its
    parent task's task space. Any other caller, including the CLI outside an
    agent session, gets `INVALID_PAYLOAD` naming `task.request-merge`. The
    caller's session comes from the CLI's environment, so this rule prevents
    mistakes; it is not a security boundary.
  - records the user's acceptance and hands the merge to the merge owner. The
    merge owner runs the bundled pull request script: it merges at the
    checkout's commit with GitHub's merge API, never turns on auto-merge, waits
    for checks that still run, and once GitHub reports the merge and no agent
    in the task space is in a turn, closes the task space, removes the
    worktree and deletes the branch.
  - waits up to 8 seconds for the script's first answer, then returns the task
    object with `merge` as `task.get` reports it: `waitingForChecks`,
    `cleaningUp` (merged), or `merging` when the script has not answered yet.
  - with `head`, the script refuses unless the checkout is at that commit.
  - `INVALID_PAYLOAD` when the task is archived or merged, its task space is
    closed, it has no pull request link, a merge is already under way, or the
    user cancelled the merge during the caller's current turn; also, with the
    reason, when the script refuses the merge (nothing changed: for example,
    the worktree has uncommitted or untracked files) or the merge fails. The
    task's `mergeFailure` records the same reason.
- `task.request-merge`
  - requires `args.taskID`. The user's acceptance given outside the task, as
    the Merge button gives it: the task's agent gets the merge prompt, checks
    the pull request, and calls `task.merge`. It always uses the agent, also
    in a project with `merge = "direct"`. Returns the task object with
    `mergeRequestedAt`.
  - `INVALID_PAYLOAD` where the Merge button is not offered: no open pull
    request, no task space, a merge under way, or a merged, archived or done
    task.
- `task.cancel-merge`
  - takes optional `taskID`. Clears the acceptance and the task space's done
    mark, which ends a wait for checks. `INVALID_PAYLOAD` while the script
    merges, after the pull request merged, or when no merge is under way.
- `task.clean-up`
  - requires `args.taskID`. Retries a cleanup that stopped after a merge, an
    archive or a release. When the recorded worktree branch differs from the
    merged pull request's branch, cleanup keeps both remote branches and
    removes the local task branch only if it can verify its commits on origin.
- `task.answer`
  - requires `args.taskID`, `args.questionID`, `args.webhookID`,
    `args.decision` (`approve` or `decline`), and `args.signature`.
    Toastty checks the task's open question and the owner's grant for that
    webhook, version, and fleet. Only the app's question card can grant
    access. See [the signature format](tasks.md#answering-a-task-question-from-coordinator-chat).
  - returns the answer's ID, question ID, decision, scope, source and
    delivery state. The same receipt is available as `lastApprovalAnswer`
    in `task.get`.
- `task.ready-for-review`, `task.needs-reply`, `task.mark-done`
  - `task.ready-for-review` takes optional `taskID`, sets
    `readyForReviewAt`, and clears a reply request. `task.needs-reply` takes
    optional `taskID` and `question` and sets `replyRequest`: the task waits in
    Needs you with attention `awaitingReply`, even after the user reads the
    turn, until the task's own agent starts its next turn.
- `task.waiting`
  - takes optional `taskID`, and either `on`, the text of what the task
    waits for, with optional `wakeAt`, an ISO 8601 time in the future; or
    `clear: true` alone. It sets or removes `waiting`
    (`{on, since, wakeAt, wokenAt}`) and returns the task. Setting it clears
    `readyForReviewAt`; `task.ready-for-review`, `task.mark-done` and an
    archive clear it. The task stays Idle with the reason, and a task with
    child tasks does not finish through them. At `wakeAt`, Toastty types one
    line into the terminal of the task's own agent while the agent reports
    that it waits at its prompt, no reply request waits, and nobody typed
    there since its last turn ended, and sets `wokenAt`; the mark clears
    when that agent's next turn starts.
    `task.mark-done` requires `taskID`, sets `doneAt`, and marks the task space
    done. Linux also requires an agent waiting at the prompt in that task's
    space.
- `task.production-down`
  - takes optional `taskID`, and either `service`, one line of plain text
    of at most 120 characters naming the production service that is down
    (no control characters; a line break becomes a space), or `clear: true`
    alone. It sets or removes `productionDown` (`{service, since, setBy}`)
    and returns the task, whose `critical` is then
    `{reason: "productionDown", service, since}` or `null`. Without
    `taskID`, the caller's own task. Only an agent session in the task's
    space, or the coordinator's session for any task, may set or clear it;
    a caller outside every agent session may only clear it. Setting it again
    for the same service keeps `since`. A Done or archived task is refused,
    and Done or an archive clears the mark. The stage does not change.
- `task.set-release`
  - requires the boolean `afterMerge` and takes optional `taskID`; without it,
    a task's own agent sets it on its own task. `afterMerge=true` saves the
    user's request to release this task right after it merges, as
    `releaseAfterMerge.requestedAt`; a second request keeps the first time.
    `afterMerge=false` clears it, also on a task that has none. Toastty only
    saves and shows the request; it starts no release.
  - a request fails with `INVALID_PAYLOAD` on a Done or archived task and on a
    release task. Returns the task object.
- `task.archive`
  - requires `args.taskID`; takes booleans `closePullRequest`,
    `deleteUnpushedCommits`, `discardChanges` and `dryRun`. Runs its checks before it
    returns and refuses with `INVALID_PAYLOAD` and the reason: unsaved documents
    in the task space, a merge under way, uncommitted changes without
    `discardChanges`, or a detached worktree whose commit is on no remote branch
    or tag without `deleteUnpushedCommits`.
  - then returns the task object with `archivedAt` set while the steps run in
    the background: close the pull request (only with `closePullRequest`),
    close the task space, remove the worktree, and delete the local branch when
    the remote has its commits or with `deleteUnpushedCommits`. The remote
    branch stays. Each step is saved in `cleanup.stepsDone`; a stop sets
    `cleanup.problem`, and `task.archive` or `task.clean-up` continues.
  - with `dryRun=true`, changes nothing and returns `taskID`, `dryRun`,
    `summary` (the lines the archive alert shows: what closes, what is
    removed, and what stays, also what happens to the pull request) and
    `refusal` (the reason the archive would refuse with these options, or
    `null`).
- `task.release`
  - takes the `workspaceID` selector, or the calling managed session's
    workspace; a task space resolves to its project. tasks.toml must give the
    project a `release_skill` (its own or from `[defaults]`) or its own
    `release_prompt`, and no other release of it may be unfinished. Makes a task with `release.childTaskIDs` (the project's To ship
    tasks), fetches the remote's default branch (the fetch must succeed), and
    starts the default agent in a new worktree on no branch at that commit.
- `task.release-complete`
  - Takes `args.report` as JSON text with a `tags` array. Each entry has
    an exact remote `tag` and a `taskIDs` array of UUIDs. Only the release
    task's own managed agent can submit it. Toastty verifies the tag and
    the listed merge commits before it saves the report. The result has
    `release.completion` with `reportedAt` and `tags`. Outstanding work
    defers completion and cleanup of the release task.
- `task.adopt`
  - gives a task space without a task record one, with source `adopted`, and
    returns the task object with its `stage`. Targets the calling managed
    session's workspace when no `workspaceID` is given; a workspace-scoped
    session reaches only workspaces in its scope. A task space that already has
    a record returns that task; a top-level workspace fails with
    `INVALID_PAYLOAD`.
- `webhook.add`, `webhook.set`, `webhook.remove`, `webhook.test`
  - manage task webhooks; see
    [Webhooks for task events](tasks.md#webhooks-for-task-events). All four
    require `args.name` (lowercase letters, digits, `-` and `_`) and are
    refused for workspace-scoped sessions.
  - `webhook.add` requires `args.url` (`https://`, or `http://` only for
    127.0.0.1 and localhost) and takes optional `events` (task events, and
    `coordinator_reply` for the coordinator's replies), `roots`
    (repeatable), `externalRefPrefix`, `auth` (`bearer`, `header:<Name>`,
    `hmac`, the default, or `none` for loopback only), `secret` (16 to 4096
    printable ASCII bytes without spaces, kept in the login Keychain and never returned) and
    `secretHint`. The webhook waits for the user's approval in the Tasks view
    and receives nothing until then; no request can approve it.
  - `webhook.set` takes the same optional fields. A change to the URL,
    events, filters or auth needs approval again. A new secret alone keeps
    the approval and starts a webhook that stopped after HTTP 401, 403 or
    410. An empty `externalRefPrefix` or `secretHint` clears it.
  - `webhook.remove` removes the webhook, its Keychain secret and its unsent
    events. `webhook.test` sends an approved webhook a `task.test` event now
    and returns the HTTP status, or the class of failure.
- `window.tasks.show`, `window.tasks.hide`, `window.sidebar.set-segment`
  - take the `windowID` selector. `window.sidebar.set-segment` requires
    `segment` (`all` or `needsYou`; the earlier names `projects` and `status`
    still work). All three are listed only when the task system is available.
- `session.exit-after-turn`
  - requires `args.expectedSessionID`; the resolved panel must host that active
    Claude Code or Codex session in a running turn, in a top-level workspace, or
    the action returns `INVALID_PAYLOAD`. Sessions in task spaces are refused.
  - when that turn completes, Toastty types the agent's native `/exit`. It
    skips the exit if any input reached the panel during the turn, including
    phone messages, if the turn ends without completing, or if a new turn
    starts first.
  - the result includes `sessionID`, `panelID`, `exitCommand`, and `armed`.
- `agent.launch`
  - requires `args.profileID`.
  - optional `args.workspaceID` and `args.panelID` values must be UUID strings;
    malformed explicit selectors are rejected instead of being treated as
    omitted.
  - accepts optional `args.cwd`, `args.initialCommands`, `args.model`,
    `args.reasoningEffort`, `args.initialPrompt`, and environment values as
    either `args.env` / `args.environment` string objects or flattened
    `args["env.NAME"]` string entries.
  - app-control delivery preserves the current AppKit first responder; use a
    separate focus/select action when the terminal should become the interactive
    keyboard target.
  - async launch briefly retries while the selected terminal surface is
    unavailable, covering newly created split panels; terminals reported as
    busy or exited are rejected immediately.
  - `cwd` must be an existing absolute or `~`-expanded directory and becomes the
    managed session working directory; Toastty renders the launched command as
    `cd <cwd> && ...`.
  - `initialCommands` may be a string or string array. Toastty renders these
    raw single-line shell snippets after `cd <cwd>` and before the final agent
    command, joined with `&&`; a failing initial command stops the agent command
    in the terminal after the launch request itself has succeeded. Structured
    environment values are inlined on the final agent command and are not
    exported to `initialCommands`. Callers own any side effects or trust changes
    performed by these commands.
  - Caller-provided environment values are merged before Toastty's managed
    launch context, so exact reserved context and provider instrumentation keys
    cannot be overridden. Environment keys must use shell variable syntax,
    values must not contain NUL bytes, and duplicate definitions across
    `env.NAME`, `env`, and `environment` payloads are rejected.
  - `initialPrompt` is appended only for implicit Codex/Claude/Cursor/Grok/Pi automation
    profiles, built-in Codex/Claude/Cursor/Grok/Pi profiles whose argv is exactly one direct
    first-party command, or profiles that declare
    `initialPromptPlacement = "trailing"`. Blank values are ignored; nonblank
    prompts must not contain NUL bytes and are limited to 65,536 UTF-8 bytes.
    A direct Cursor, Grok, or Pi launch inserts `--` before a prompt that begins
    with `-`, preventing the prompt from being parsed as a CLI option.
  - `model` is supported for `codex`, `claude`, `cursor`, `grok`, `opencode`, `mimocode`, and
    `pi`. `reasoningEffort` is supported for `codex`, `claude`, `grok`, and `pi`.
    OpenCode and MiMo Code reject `reasoningEffort` before target or panel
    mutation and never map it to `variant`.
  - omitted selections preserve the configured argv. Explicit selections
    replace equivalent settings only when the provider executable, wrapper,
    and flag/value shape are safely parseable; otherwise the launch fails.
    Values must be nonblank, no more than 256 UTF-8 bytes, contain no control
    characters, and not begin with `-`. Toastty does not ship model or effort
    catalogs; the provider CLI finalizes upstream value validity after delivery.
  - the result's `command` is evidence of the fully composed invocation,
    including initial-prompt placement and managed instrumentation.
  - When an active managed session invokes `agent.launch`, Toastty records that
    caller as the new session's parent. Same-workspace child sessions with
    their own terminal panels have normal sidebar rows, with parent context
    in hover details. Background agents without their own panels remain
    nested; cross-workspace children retain their canonical row and can
    appear as navigation rows under the parent.
- `panel.scratchpad.set-content`
  - requires `args.sessionID`.
  - requires exactly one of `args.filePath` or `args.content`.
  - `args.filePath` is read as UTF-8. Relative paths resolve from the active
    session's `cwd` when available, then from the app process working directory.
  - `args.title`, `args.purpose`, and `args.documentID` are optional.
    `purpose` describes the artifact's intended use; omitting it preserves
    existing metadata. `documentID` must select an open document bound to
    that session in the same workspace tab.
  - `args.expectedRevision` is optional. New documents accept `0`; existing
    documents reject stale revisions.
  - `args.createPolicy` is optional and accepts `reuse` (default), `new`, or
    `additional`. `reuse` updates the session's explicit default or sole bound
    document, or creates one when the session has no bindings. `additional` creates a separate
    bound document without changing the default. Legacy `new` creates a fresh
    default and unbinds only the previous default, leaving its panel and
    content intact. Neither `new` nor `additional` can be combined with
    `documentID`.
  - If multiple documents are bound but no default is set, a session-only
    content update fails. Supply `documentID`, call
    `panel.scratchpad.make-default`, or use `additional` to create another.
  - Content is stored as HTML in the Scratchpad document store and is limited to
    1,048,576 UTF-8 bytes.
  - The action creates or updates a Scratchpad bound to the active managed
    session. New Scratchpads open the source session's right panel
    and make the Scratchpad active there without activating another window,
    workspace, or workspace tab, and without moving keyboard focus into the
    Scratchpad. Unfocused Scratchpads are marked updated.
  - The result includes `windowID`, `workspaceID`, `panelID`, `documentID`,
    `revision`, and `created`.
- `panel.scratchpad.patch-content`
  - requires `args.sessionID`, `args.expectedRevision`, and `args.patch`.
  - optional `args.documentID` selects an open document bound to that session.
    Without it, the explicit default or sole binding is used; multiple bindings without a
    default are ambiguous and rejected.
  - `args.patch` is a JSON string. Prefer passing it with CLI `--stdin patch`.
  - Patch JSON is limited to 262,144 UTF-8 bytes.
  - The patch shape is `{"replacements":[{"oldText":"...","newText":"..."}]}`.
  - The top-level patch object only accepts `replacements`; each replacement
    object only accepts `oldText` and `newText`. Unknown fields are rejected.
  - The action only updates an existing Scratchpad bound to the active managed
    session; it does not auto-create one.
  - `args.expectedRevision` must match the current Scratchpad document revision.
  - Replacements apply sequentially against the latest intermediate HTML.
  - Each `oldText` is matched byte-for-byte against the current HTML and must
    be non-empty and occur exactly once. Empty replacement arrays, missing
    text, and duplicate text are rejected without modifying the document.
  - Every accepted patch advances `revision` by one, even when every
    replacement is a no-op that leaves the content unchanged.
  - The final HTML snapshot is stored in the Scratchpad document store and is
    limited to 1,048,576 UTF-8 bytes.
  - Successful patches still reload the sandboxed generated iframe from the
    updated full HTML snapshot.
  - `panel.scratchpad.patchContent` is accepted as a compatibility alias.
  - The result includes `windowID`, `workspaceID`, `panelID`, `documentID`,
    `previousRevision`, `revision`, `appliedEdits`, and `created` (`false`).
- `panel.scratchpad.rebind`
  - requires `args.sessionID` for an active managed session.
  - Targets an existing Scratchpad panel using `args.panelID`, workspace/window
    selectors, or the focused/active Scratchpad resolution order.
  - The target session must be in the same workspace tab as the Scratchpad.
    Binding is additive: other Scratchpads bound to the destination remain.
    A document is bound to at most one live session.
  - `panel.scratchpad.bind` is accepted as a compatibility alias.
  - The result includes `windowID`, `workspaceID`, `panelID`, `documentID`,
    `revision`, and `sessionID`.
- `panel.scratchpad.export`
  - With `args.sessionID`, optional `args.documentID` or `args.panelID`
    selects a document bound to that session. A supplied target is a member
    selector, not an assertion against the default. Without either selector,
    export uses the explicit default or sole binding and rejects ambiguity. Panel-only export
    remains available for an open unbound Scratchpad.
  - Writes the Scratchpad HTML to an app-chosen local file path.
  - The result includes `workspaceID`, `panelID`, `filePath`, `documentID`,
    `revision`, and `title`.
- `panel.scratchpad.update-metadata`
  - requires `args.sessionID`, `args.documentID`, and at least one of
    `args.title` or `args.purpose`; `args.expectedRevision` is optional.
  - Omitted metadata is preserved. An empty purpose clears it; an empty title
    becomes `Scratchpad`. A successful update advances the document revision.
- `panel.scratchpad.make-default`
  - requires `args.sessionID` and a bound `args.documentID`. The first binding
    becomes default. Removing the default promotes the sole remaining binding;
    if several remain, callers must set a new default explicitly.
- `panel.scratchpad.unbind`
  - requires `args.sessionID` and a bound `args.documentID`. The open panel
    stays open and its content persists, but the session binding is removed.

Closing a Scratchpad removes its active binding while preserving content for
later reopening. Closed documents cannot be reached through agent actions.

### `app_control.list_queries`

Request payload: empty

Result:

- `commands: [AppControlCommandDescriptor]`

The response shape matches `app_control.list_actions`, except each descriptor
has `kind: "query"`.

### `app_control.run_query`

Request payload:

- `id: String`
- `args?: Object`

Result:

- query-specific object

Selectors are passed inside `args` using the same keys as `app_control.run_action`.

Use explicit workspace/panel IDs for discovery, inspection, status reporting,
and verification without selecting a workspace/tab or moving keyboard focus.
Queries preserve selection and focus, but can initialize runtime state:
`panel.browser.state` can create a browser runtime and start its background load.

Common query IDs include:

- `annotation.keys`
- `agent.profile.state`
- `workspace.list`
- `workspace.snapshot`
- `terminal.state`
- `terminal.visible-text`
- `panel.local-document.state`
- `panel.browser.state`
- `panel.scratchpad.lookup`
- `panel.scratchpad.list`
- `panel.scratchpad.state`
- `task.get`
- `task.list`
- `task.workspace-choices`
- `task.watches`
- `coordinator.get`
- `coordinator.replies`
- `webhook.list`

`coordinator.get` returns `exists`, and for an open coordinator `windowID`,
`workspaceID`, `panelID`, `agentState` (`notRunning`, `starting` or
`running`), the agent's `sessionID`, `agent` and `status`, `startFailure`,
`queuedCount`, `hold`, and `wake` with `pendingTaskCount`, `nextWakeAt` (the
time that `coordinator.wake` set, or `null`), `lastWakeAt`, `watchedTaskIDs`
and `watchedProjectRoots`. While the agent shows a question card that
`coordinator.answer-question` can answer (one card with one question), it
also returns `openQuestion` with the card's `card` ID, `header`, `question`
and `options` (the choice labels). It always returns `policyPath`, also when
`exists` is false: the path of `policy.md` in this instance's coordinator
folder, or `null` when that file does not exist.
`coordinator.open` (optional `windowID` and
`select`) and `coordinator.restart` (optional `windowID`) return the same
fields with `createdWorkspace` and `startedAgent`, after the start attempt.
`coordinator.send` requires `args.text` and returns `delivery` (`sent`,
`sentUnconfirmed` or `queued`), `queuedCount`, and for a queued message
`position` and `hold`. Toastty types the text after a first line that names
the sender, from the request's `callerSessionID`: the task whose space that
session is in, else the session, else the name in optional `args.from` as
`[Toastty] From "<name>" (named by the caller): Toastty cannot tell who ran
it.`, else "a terminal command". Toastty does not check who `args.from`
names. It refuses a name that the line would change: it must be one line of
at most 60 characters, without `"`, `|` or repeated spaces. The result also
has `messageID`: for a sender outside a task (a named caller, a terminal
command or an agent session outside a task) a UUID that the first line ends
with as ` Message ID <uuid>.`, and `null` for a task's session or the
coordinator's own. `coordinator.reply` requires `args.messageID` and
`args.text` (at most 16 KB) and fails unless the request's `callerSessionID`
is the coordinator's agent session and Toastty still keeps that message's
ID. It returns `replyID`, `messageID`, `repliedAt` and `webhookEvents`, the
number of `coordinator.reply` events queued. `coordinator.replies` takes
optional `args.messageID` and `args.since` (a cursor from an earlier answer)
and returns `replies`, oldest first, each with `id`, `messageID`, `from`,
`text` and `repliedAt`, then `cursor` and `truncated`; see
[Coordinator replies](tasks.md#coordinator-replies). `coordinator.answer-question`
answers the question card that the coordinator's agent shows now. It
requires `args.card`, the card's ID from `coordinator.get`, and fails when
another card shows, so an answer never lands on a later card. It takes
exactly one of `args.option` (a choice's label; one that differs only in
case also matches when only one does) and `args.text` (an answer in the
caller's own words), and optional `args.from` as `coordinator.send` does.
The agent receives the answer as text after the first line that
`coordinator.send` writes for the same caller, without a message ID: a
chosen label goes as its text. So the coordinator reads the answer as that
sender's, never as the user's; the user answers in the chat or on a phone,
without such a line. It returns `card`, `header`, `question`, `options`,
`chosenOption` and `answer`, the text that the agent received. The card must
ask one question. It also fails with no open card or no choice with that
label. `coordinator.wake` takes exactly one of
`args.inSeconds`, `args.at` (an ISO 8601 time) and `args.clear`, sets or
removes the coordinator's next check, and returns the `coordinator.get`
fields. With `args.quiet` it also marks the wake turn that runs now as one
that needs nothing from the user. It fails, and changes nothing, unless the
request's `callerSessionID` is the coordinator's agent session and Toastty's
last digest started the turn that runs now with no other message in it.
`coordinator.watch` takes exactly one of `args.taskID` and
`args.workspaceID` (a project's workspace or one of its subspaces), and
optional `args.remove`; a watched task's merge or end, or any merge in a
watched project, then wakes the coordinator. It returns the
`coordinator.get` fields. See [The coordinator](tasks.md#the-coordinator) and
[When Toastty wakes the coordinator](tasks.md#when-toastty-wakes-the-coordinator).

`webhook.list` returns each task webhook with its status (`pendingApproval`,
`approved` or `disabled`), a shortened URL, its events, filters and auth mode,
and its last delivery. It never returns a secret or the full URL path. With
`args.name`, it returns only that webhook.

`task.get` takes `args.taskID`, which a task's own agent may leave out to get its own task, and returns `taskID`, `title`, `markdownLink`
(the task as `[title](toastty://task/<taskID>)`, for an agent to name it in
text), `slug`,
`text`, `createdAt`, `source`, `clientRequestID`, `workspaceID`, `projectRoot`,
`agent`, `model`, `effort`, `prompt`, `triageNote`, `files`, `filesRemovedAt`
(when Toastty removed its copies of the files, a week after the task finished),
`temporaryDirectory` (the folder for the task's temporary files,
`toastty-task-<taskID>` in the system temporary directory, which Toastty
removes when the task ends: Done or Archived with its task space closed),
`temporaryFiles` when Toastty has looked at the ended task's temporary
folders (`removed`, the folders it removed; `kept`, each with `path`, `reason`
`inUse`, `linkedFromScratchpad`, `namedInSavedContext` or `removeFailed`, and `detail`, checked again
only when the task ends again; and `lastPassAt`), and `setup` with
`state` (`routing`, `needsWorkspace` with `reason`, `settingUp`, `setupFailed`
with `reason`, or `started`), `taskSpaceWorkspaceID` and `sessionID`. It also
has `parentTaskID`, a top-level `sessionID` for the session that works on
the task now, `pullRequestURL`, `mergedAt` and `mergeCommit`, `readyForReviewAt`,
`replyRequest` (`askedAt` and `question`, or `null`), `mergeRequestedAt`, `mergeCancelledAt`,
`mergeFailure` (`at`, `reason`, `cause`, `head` and `base` of Toastty's last merge that
stopped without merging, cleared when a new merge starts, or `null`; `cause` is
`refused` when a check refused the merge, `error` when GitHub or a command
failed and nothing refused it, `acceptanceEnded` when a cleared done mark, a
closed workspace or another pull request ended a waiting merge, or `null` in an older
record; `head` is the commit that was to merge and `base` the target branch
accepted with it, each `null` when Toastty did not know it), `releaseAfterMerge`
(`requestedAt` of the user's request to release the task right after it merges,
from `task.set-release`, or `null`), `shippedAt`, `releaseTag`, `doneAt`,
`archivedAt`, and `stage` with
`group` (`needsYou`, `running`, `idle`, `toShip`, `done`, or `archived`; a task that
is starting reports `running`), `needsUser`, `changedAt` (when the task entered
this `group` and `attention`; a stage that lasts under 3 seconds does not move
it), and for Needs you `attention` and, for failures and a stopped
cleanup (`cleanupStopped`), `reason`. `merge` names a merge under way
(`checking`, `merging`, `waitingForChecks`, or `cleaningUp`) or is `null`.
`cleanup` (`kind`: `merge`, `archive` or `release`; `stepsDone`, `problem`,
`finishedAt`; and `taskSpaceClosesAt`, the earliest time Toastty closes a
merged task's space, while it waits) appears once a cleanup started, and `release` (`childTaskIDs`)
on a release task. A task with a
worktree request also has `worktree`: `state` (`running`, `failed` with
`reason`, or `finished`), `branchPrefix`, `requestedBase`, `path`, `branch`
(`null` for a release's worktree, which is on no branch, with `detached`),
`baseSHA`, `baseRef`, `baseFetched`, `baseNote`, `sessionID` and `forked` for the
session that continues in the worktree, `conversationConfirmed`,
`sourceSessionID`, and `source` (`closed`, `exited`, or `kept` with
`sourceKeptReason`). A task created with `fork` has `fork`:
`sourceSessionID`, `sourceConversationID`, and `conversationConfirmed`, which is
`true` once the fork reported a conversation of its own. `task.get` also has `agentState` (`state`: `notRunning`,
`starting`, `busy`, `waiting`, `idle`, or `error`; `sessionID`, `panelID`, `summary`,
`changedAt`, when the agent entered that state, `lastTurnEndedAt`,
`interruptedAtQuit`, which is `true` when the agent was in a turn when Toastty
quit or crashed and has not started one since, and `lastOutputAt`, when its
transcript last changed) and `lastReply` (`text`, cut at
16 KB, `truncated`, and `at`), which is `null` until Toastty has confirmed the
session's transcript. `lastUserInputAt` is when a person last typed into a
terminal in the task space or sent its agent a message from Toastty Mobile.
`starting` means Toastty is resuming the saved agent after a relaunch. Messages wait for its prompt.
`pullRequest` is `null`, or GitHub's last answer: `state` (`open`, `closed` or
`merged`), `isDraft`, `mergeStateStatus`, `checks` (`pending`, `failing`,
`passing` or `null`) and `checksPendingSince`. See
[How long a task has been in its state](tasks.md#how-long-a-task-has-been-in-its-state). `task.list` returns `tasks`, oldest first, with the same
scope rule as `task.retry`, with `agentState` but without `lastReply` unless
`args.includeReply` is `true`. With `args.parent` set to a task ID, it lists
only the tasks that task started. It also returns `cursor`, `deletedTaskIDs`, and
`reset`. With `args.changedSince` set to an earlier `cursor`, `tasks` holds only
the tasks whose record, `stage`, `agentState` or `pullRequest` changed since
(a change of only `lastOutputAt` or `lastUserInputAt` does not count), and `deletedTaskIDs` the
tasks deleted since; a cursor from another launch, or one Toastty cannot read,
returns every task with `reset: true`. `task.watches` returns `watches`, each
with `watchID`, `taskID` (the watched task), `until`, `notifyTaskID` (`null` for
`wait=true`), `createdAt`, and `state` (`pending`, `fired`, or `impossible`,
with `firedAt`, `reason`, and `delivered`). Fired watches stay listed for up to
a day; Toastty removes older ones when it next checks watches or relaunches. A
watch whose message may have been typed without being submitted counts as
delivered and is not sent again. It takes optional `watchID`, `taskID`, and `notifyTaskID` filters. `task.workspace-choices` returns `open`
(`workspaceID`, `title`, `rootDirectory` when known) and `recent`
(`recentWorkspace`, `title`, `rootDirectory`, `closedAt`) for
`task.set-workspace`. With `taskID`, it also returns `suggested` when triage
suggested a project that is not open: its `title` and `rootDirectory`, and the
`task.set-workspace` argument that places the task there (`workspace`,
`recentWorkspace` or `rootDirectory`). With `name`, it also returns
`matches`: the project directories whose folder name or workspace title is
`name`, ignoring case, `-`, `_`, `.` and spaces. Each has `title`,
`rootDirectory` and `source`, and `workspaceID` or `recentWorkspace` when it
is open or recently closed. The source is `open`, `recent`, `config` (a
`[workspace."<root>"]` root in tasks.toml) or `history` (a task's project):
a directory the user has worked in, listed first. Or it is `sibling`: a git
repository in the same parent directory as one of those, which Toastty never
opened. A linked worktree is not a match. A workspace-scoped session sees only
open workspaces in its scope, also under `matches`.

`agent.profile.state` requires `args.profileID` and takes no selectors. It
returns the executable that profile would run in Toastty's launch environment,
skipping Toastty's command shims. It launches no agent or shell and does not
change selection or focus. Workspace scope does not restrict this query.

The result contains `profileID`, `displayName`, `command` (argv[0]),
`argumentCount`, `source` (`configured` or `implicit`), `commandIsExplicitPath`,
nullable `executablePath`, `resolved`, `fallbackProbeUsed`,
`directExecutableProbeUsed`, and nullable `failure`. Arguments and environment
values are omitted. An unresolved command returns `resolved: false` with
`failure` set to `command_not_found`, `explicit_path_not_executable`, or
`explicit_path_not_absolute`. Absolute paths are checked directly; relative
and `~` paths are not resolved. The query does not run a new login-shell path
probe. `fallbackProbeUsed` and `directExecutableProbeUsed` are diagnostic
flags for those probes and are false on this query path. An unknown or
unavailable profile fails the query. Wrapper profiles resolve their wrapper
executable, not the provider inside it.

`workspace.snapshot` includes nullable `parentWorkspaceID` and
`spawningSessionID`, plus `subspaceWorkspaceIDs`. The parent ID is returned
even when the parent is outside the caller's scope. A null `parentWorkspaceID`
means the workspace is top level. This metadata does not grant automation
access to the parent. `subspaceWorkspaceIDs` omits workspaces outside the
caller's scope.
Its `annotations` entries include `primary`, which identifies the annotation
chosen for the task space row.

`annotation.keys` takes no selectors or arguments and returns
`{keys: [String]}` in bytewise order. It lists every annotation key previously
registered in the current runtime, including historical keys. The result is
intentionally runtime-global for workspace-scoped callers and contains no
colors, workspace IDs, usage counts, chip text, or URLs. Because keys are
caller-authored, the key strings themselves may contain sensitive semantic
labels.

`panel.scratchpad.state` resolves a Scratchpad panel from `panelID`, or from
`workspaceID` / `windowID` using focused layout Scratchpad, focused right-panel
Scratchpad, active right-panel Scratchpad, any right-panel Scratchpad, then
layout Scratchpad order. It returns Scratchpad document metadata, linked session
ID when present, host lifecycle state, bootstrap content hashes, and recent
Scratchpad diagnostics.

`panel.scratchpad.list` requires `args.sessionID` and returns metadata for all
open Scratchpads bound to that active session. The response contains
`sessionID`, nullable `defaultDocumentID`, and `scratchpads` entries with
`windowID`, `workspaceID`, `tabID`, `panelID`, `documentID`, `sessionID`,
`title`, nullable `purpose`, `revision`, `updatedAt`, and `isDefault`. It does
not create, export, or focus a Scratchpad.

`panel.scratchpad.lookup` requires `args.sessionID` and accepts optional
`args.documentID`. It returns a single metadata object with `linked: false`
and null panel/document fields when no document is bound, or `linked: true`
with the selected document's metadata. A linked result includes `purpose`,
`updatedAt`, `isDefault`, `bindingCount`, and `defaultDocumentID` alongside
the existing panel, document, revision, title, and source session fields.
Without `documentID`, lookup uses the explicit default or sole binding and rejects multiple
bindings with no default. Neither query exports content or guesses from focus.

## 6) implemented automation commands

### `automation.ping`

Request payload: empty

Result:

- `status: "ok"`
- `automationEnabled: true`
- `appUptimeMs: Int`
- `protocolVersion: "1.0"`

### `automation.reset`

Request payload: empty

Result:

- `stateVersion: Int`

Behavior:

- Replaces app state with `AppState.bootstrap()`
- Resets current fixture name to `"default"`
- Clears session registry, notification store, and coalesced file updates

### `automation.load_fixture`

Request payload:

- `name: String`

Current fixture names:

- `default`
- `single-workspace`
- `two-workspaces`
- `split-workspace`
- `workspace-tabs-wide`

Result:

- `fixture: String`
- `stateVersion: Int`

### `automation.perform_action`

Request payload:

- `action: String`
- `args?: Object`

Result:

- `stateVersion: Int`

Behavior:

- This is now a compatibility shim over the shared app-control executor.
- Canonical IDs come from `app_control.list_actions`; legacy aliases are still accepted for compatibility.
- New integrations should prefer `app_control.run_action`.

Supported action IDs:

- `window.create`
- `window.sidebar.toggle`
- `workspace.tab.new`
- `workspace.tab.select`
  - requires `args.index` (1-based) or `args.tabID`
- `workspace.tab.move`
  - requires `args.index` and `args.toIndex` (1-based)
- `workspace.tab.close`
  - accepts `args.index` (1-based) or `args.tabID`
  - if neither is provided, closes the selected tab
- `workspace.tab.rename`
  - requires `args.title`
  - accepts `args.index` (1-based) or `args.tabID`
- `workspace.select`
  - requires `args.workspaceID` or `args.index` (1-based)
  - accepts `args.focusUnreadSessionPanel`; default `false` preserves the
    selected tab/panel, `true` may focus an unread managed-session panel in
    the selected tab
- `workspace.create`
  - `args.title` is optional
  - `args.activate` is optional and defaults to `true`
  - `args.activate=false` keeps the current workspace selected and marks the
    created background workspace as new until selected once
- `workspace.move`
  - requires `args.index` and `args.toIndex` (1-based)
- `workspace.rename`
  - requires `args.title`
- `workspace.close`
  - `args.requireDone=true` requires the workspace to still be marked done.
  - Optional `args.requirePullRequest` requires the workspace to still link to
    that pull request URL and have no unsaved document changes.
- `workspace.split.horizontal`
- `workspace.split.vertical`
- `workspace.split.right`
- `workspace.split.down`
- `workspace.split.left`
- `workspace.split.up`
- `workspace.split.right.with-profile`
  - requires `args.profileID`
- `workspace.split.down.with-profile`
  - requires `args.profileID`
- `workspace.close-focused-panel`
  - compatibility alias for `panel.close`; accepts
    `args.terminateRunningProcess` with the same terminal-only semantics
- `workspace.reopen-last-closed-panel`
- `workspace.focus-slot.previous`
- `workspace.focus-slot.next`
- `workspace.focus-slot.left`
- `workspace.focus-slot.right`
- `workspace.focus-slot.up`
- `workspace.focus-slot.down`
- `workspace.focus-next-unread-or-active`
  - foreground navigation action: can change selected workspace, tab, focused
    panel, and active window
  - `args.windowID` is required when multiple windows exist
  - first targets unread panels; within each priority group, navigation follows sidebar order downward from the current session row
  - workspace order places each parent before its task spaces and follows the displayed task space order, including pinned or frozen rows; session order uses the sidebar's stable creation order and any custom row order, including sessions in other tabs or collapsed task spaces
  - when a sidebar has not rendered, task spaces use stored workspace order; hidden or newly added task spaces remain reachable after the recorded rows
  - traversal visits rows below the current focus, then other windows in stored window order starting after the current window, then wraps to rows above the focus in the current window
  - panels without session rows remain reachable in tab and layout order after the workspace's session rows; a focused plain terminal anchors at the workspace header when session rows exist, or at its layout position otherwise
  - a `ready` session participates through unread state and collapses back to `idle` once visited; its task space remains in the cycle if the task is ready for review
  - if no unread panel exists, it next falls back to managed-session panels whose live status is `needsApproval` or `error`
  - read attention-required panels and open task spaces whose task-board stage is ready for review or waiting for the user's reply stay in the cycle, before working panels; each review task space uses its focused panel, even without a live agent; a task space already represented by an agent or later flag keeps that existing target instead of adding a review target
  - the cycle is anchored to the current focus and first includes attention-required panels, then review task spaces, then working panels ahead of the current focus, then later-flagged active panels that have not already appeared, then wrapped working panels, and finally the starting focused active panel when it still belongs to the cycle
  - repeated invocations continue through that same active cycle without repeating a target until the cycle wraps or the active set changes
  - manual focus changes, changes to sidebar order, window/workspace/layout changes, panel removals, active status-kind changes, review-stage changes, later-flag changes, or unread preemption reset the active cycle and rebuild it from the new focus
  - if no target exists, the selected sidebar row flashes instead of changing focus
  - `workspace.focus-next-unread` was removed and is no longer accepted
- `workspace.focus-panel`
  - requires `args.panelID`
  - foreground navigation action: focuses the panel within the target workspace
    and selects the workspace tab containing it
- `workspace.resize-split.left`
- `workspace.resize-split.right`
- `workspace.resize-split.up`
- `workspace.resize-split.down`
  - `args.amount` is optional and clamps to at least `1`
- `workspace.equalize-splits`
- `panel.create.browser`
  - `args.placement` is optional: `rightPanel`, `newTab`, or `splitRight`; legacy `rootRight` is still accepted as an alias for `rightPanel`
  - When `args.placement` is omitted, the default is now `rightPanel` rather than `newTab`
  - `args.url` is optional
- `panel.create.localDocument`
  - opens a supported local document: Markdown (`md`, `markdown`, `mdown`, `mkd`), YAML/TOML/JSON/config/dotenv files, CSV/TSV/XML, shell scripts (`sh`, `bash`, `zsh`), logs (`log`), or common source files (`swift`, `js`, `mjs`, `cjs`, `jsx`, `ts`, `mts`, `cts`, `tsx`, `py`, `go`, `rs`)
  - requires `args.filePath`
  - `args.placement` is optional: `rightPanel`, `newTab`, or `splitRight`; legacy `rootRight` is still accepted as an alias for `rightPanel`
  - when `args.placement` is omitted, the default is `rightPanel`
  - if the same normalized file is already open in the target workspace, the action focuses that existing panel instead of creating a duplicate
  - unsupported or extension-less file paths return `INVALID_PAYLOAD`
- `panel.create.markdown`
  - legacy alias for `panel.create.localDocument`
- `panel.create.local-document`
  - canonical ID for `panel.create.localDocument`
- `panel.scratchpad.set-content`
  - requires `args.sessionID`
  - requires exactly one of `args.filePath` or `args.content`
  - accepts optional `args.title`, `args.purpose`, `args.documentID`,
    `args.expectedRevision`, and `args.createPolicy` (`reuse`, `new`, or
    `additional`); `documentID` cannot be combined with `new` or `additional`
  - creates a bound Scratchpad or updates the selected or default document
  - opens the source session's right panel on the Scratchpad without activating
    another window, workspace, or workspace tab
  - returns `windowID`, `workspaceID`, `panelID`, `documentID`, `revision`, and
    `created`
- `panel.scratchpad.patch-content`
  - requires `args.sessionID`, `args.expectedRevision`, and `args.patch`
  - accepts optional `args.documentID` to select a bound document
  - `args.patch` is exact-text replacement JSON:
    `{"replacements":[{"oldText":"...","newText":"..."}]}`
  - patch JSON is limited to 262,144 UTF-8 bytes
  - the top-level patch object only accepts `replacements`; each replacement
    object only accepts `oldText` and `newText`; unknown fields are rejected
  - updates only an existing Scratchpad bound to the active managed session
  - matches each `oldText` byte-for-byte against the current HTML
  - rejects stale revisions, empty replacement arrays, empty `oldText`, missing
    `oldText`, duplicate `oldText`, oversized patch JSON, and oversized final
    HTML without modifying the document
  - applies multiple replacements sequentially
  - advances `revision` by one for every accepted patch, including no-op
    replacements that leave the content unchanged
  - accepts `panel.scratchpad.patchContent` as a compatibility alias
  - returns `windowID`, `workspaceID`, `panelID`, `documentID`,
    `previousRevision`, `revision`, `appliedEdits`, and `created=false`
- `panel.scratchpad.rebind`
  - requires `args.sessionID`
  - targets an existing Scratchpad panel by `args.panelID`, workspace/window
    selectors, or focused/active Scratchpad resolution
  - adds that document to the destination session's bindings in the same tab
  - returns `windowID`, `workspaceID`, `panelID`, `documentID`, `revision`, and
    `sessionID`
- `panel.scratchpad.export`
  - accepts `args.sessionID` with optional bound `args.documentID` or
    `args.panelID`; panel-only export also works for an open unbound panel
  - writes the Scratchpad HTML to an app-chosen local file path
  - returns `workspaceID`, `panelID`, `filePath`, `documentID`, `revision`, and
    `title`
- `panel.scratchpad.update-metadata`
  - requires `args.sessionID`, `args.documentID`, and `args.title` or
    `args.purpose`; optional `args.expectedRevision` guards the write
  - updates only supplied metadata and increments revision
- `panel.scratchpad.make-default`
  - requires `args.sessionID` and bound `args.documentID`
  - selects the default for session-only calls
- `panel.scratchpad.unbind`
  - requires `args.sessionID` and bound `args.documentID`
  - removes that live binding while preserving panel and content
- `topbar.toggle.focused-panel`
- `app.font.increase`
  - terminal-only window font increase
  - `args.windowID` is optional when exactly one window exists, and required when multiple windows exist
- `app.font.decrease`
  - terminal-only window font decrease
  - `args.windowID` is optional when exactly one window exists, and required when multiple windows exist
- `app.font.reset`
  - terminal-only window font reset
  - `args.windowID` is optional when exactly one window exists, and required when multiple windows exist
- `app.markdown_text.increase`
  - window-local local-document text-size increase for supported local-document panels
  - `args.windowID` is optional when exactly one window exists, and required when multiple windows exist
- `app.markdown_text.decrease`
  - window-local local-document text-size decrease for supported local-document panels
  - `args.windowID` is optional when exactly one window exists, and required when multiple windows exist
- `app.markdown_text.reset`
  - window-local local-document text-size reset to `100%`
  - `args.windowID` is optional when exactly one window exists, and required when multiple windows exist
- `app.browser_zoom.increase`
  - browser-panel page zoom increase
  - `args.panelID` is optional; when omitted, the target resolves from `args.workspaceID` or `args.windowID`, then prefers the focused right-panel browser, the active right-panel browser, the focused layout browser, and otherwise the first browser panel in layout order
- `app.browser_zoom.decrease`
  - browser-panel page zoom decrease
  - `args.panelID` is optional; when omitted, the target resolves from `args.workspaceID` or `args.windowID`, then prefers the focused right-panel browser, the active right-panel browser, the focused layout browser, and otherwise the first browser panel in layout order
- `app.browser_zoom.reset`
  - browser-panel page zoom reset to `100%`
  - `args.panelID` is optional; when omitted, the target resolves from `args.workspaceID` or `args.windowID`, then prefers the focused right-panel browser, the active right-panel browser, the focused layout browser, and otherwise the first browser panel in layout order
- `sidebar.workspaces.new`
  - `args.title` is optional
  - `args.windowID` is required when multiple windows exist

### `automation.terminal_send_text`

Request payload:

- `text: String`
- `submit?: Bool`
- `expectedSessionID?: String`
- `panelID?: UUID string`
- `workspaceID?: UUID string`
- `windowID?: UUID string`
- `allowUnavailable?: Bool`

Result:

- `workspaceID: UUID string`
- `panelID: UUID string`
- `submitted: Bool`
- `available: Bool`

Behavior:

- Compatibility shim over `app_control.run_action` with `id: "terminal.send-text"`.
- `waitForSurfaceMs` is explicitly rejected as deprecated.
- When the terminal surface is unavailable:
  - return `available: false` if `allowUnavailable=true`
  - otherwise return `INVALID_PAYLOAD`
- When `expectedSessionID` is supplied, a missing, ended, or replaced active
  session returns `INVALID_PAYLOAD` before terminal delivery; this condition is
  checked before the unavailable-surface behavior.

### `automation.terminal_drop_image_files`

Request payload:

- `files: [String]`
- `cwd?: String`
- `panelID?: UUID string`
- `workspaceID?: UUID string`
- `windowID?: UUID string`
- `allowUnavailable?: Bool`

Result:

- `workspaceID: UUID string`
- `panelID: UUID string`
- `requestedFileCount: Int`
- `acceptedFileCount: Int`
- `acceptedImageCount: Int` (deprecated compatibility duplicate of `acceptedFileCount`)
- `available: Bool`

Behavior:

- Compatibility shim over `app_control.run_action` with `id: "terminal.drop-image-files"`.
- Despite the historical image-specific name, this command accepts local file paths of any type.
- Relative file paths require `cwd`.
- Paths are normalized with Foundation path standardization.
- If no usable local file paths remain, return `INVALID_PAYLOAD`.
- When the terminal surface is unavailable:
  - return `available: false` if `allowUnavailable=true`
  - otherwise return `INVALID_PAYLOAD`

### `automation.terminal_visible_text`

Request payload:

- `panelID?: UUID string`
- `workspaceID?: UUID string`
- `windowID?: UUID string`
- `contains?: String`
- `tail?: Int` (return only the last N lines; must be >= 1)
- `includeScrollback?: Bool` (read the whole screen buffer, scrollback plus
  viewport, instead of the viewport only)

Result:

- `workspaceID: UUID string`
- `panelID: UUID string`
- `text: String`
- `lineCount: Int`
- `truncated: Bool` (true when `tail` or the 256 KiB byte cap dropped leading
  content; the cap keeps the most recent output)
- `includesScrollback: Bool`
- `contains?: Bool`

Behavior:

- Compatibility shim over `app_control.run_query` with `id: "terminal.visible-text"`.
- A read from any caller other than the panel's own managed session is a
  foreign read. Foreign reads are recorded and surfaced to the user in that
  panel's header. Toastty's internal status parsing never counts.
- When the user marked the panel private, foreign reads fail with
  `PANEL_READ_DENIED`. The panel's own session is always exempt.

### `automation.launch_agent`

Launches a configured agent profile into a resolved terminal panel. Toastty
records the baseline session in-app before injecting the provider command and
passes `TOASTTY_*` launch context with the command. For first-party Claude,
Codex, Cursor, OpenCode, MiMo Code, and Pi launches, Toastty also generates or uses
helpers that call `toastty session ingest-agent-event` so provider events become
session updates automatically. If the agent does not emit `session.stop`,
Toastty falls back to stopping the session when the panel returns to an
interactive shell prompt or the panel closes.

Launch context environment:

- `TOASTTY_SESSION_ID`
- `TOASTTY_PANEL_ID`
- `TOASTTY_SOCKET_PATH` (the resolved live socket path for that launch)
- `TOASTTY_CLI_PATH`
- `TOASTTY_CWD` for the resolved launch working directory: explicit `cwd` when
  supplied, otherwise the target or restored panel working directory when known
- `TOASTTY_REPO_ROOT` when Toastty can infer a repository root from the resolved
  launch working directory
- `TOASTTY_AGENT` with the managed provider ID
- `TOASTTY_SKILLS_ROOT` for supported managed Codex, Claude Code, Cursor,
  Grok Build, OpenCode, MiMo Code, and Pi launches, pointing at the delivered Toastty
  plugin's `skills/` directory; absent when the shipped skills were not injected
- `TOASTTY_USER_SKILLS_ROOT` with the user skill-package source directory
  (`~/.toastty/skills`, or its runtime-isolated equivalent)

Request payload:

- `profileID: String`
- `agent?: String` (legacy alias for `profileID`)
- `panelID?: UUID`
- `workspaceID?: UUID`
- `cwd?: String`
- `environment?: { [name: String]: String }`
- `env?: { [name: String]: String }`
- `env.NAME?: String`
- `initialCommands?: String | String[]`
- `model?: String`
- `reasoningEffort?: String`
- `initialPrompt?: String`

Result:

- `profileID: String`
- `agent: String`
- `displayName: String`
- `sessionID: String`
- `windowID: UUID`
- `workspaceID: UUID`
- `panelID: UUID`
- `command: String`
- `cwd?: String`
- `repoRoot?: String`
- `stateVersion: Int`

Validation:

- Compatibility shim over `app_control.run_action` with `id: "agent.launch"`.
- requires automation mode like other `automation.*` commands.
- the resolved target must be a terminal panel.
- if both `panelID` and `workspaceID` are provided, the panel must belong to that workspace.
- if the target terminal appears busy (not at an interactive prompt), return `INVALID_PAYLOAD`.
- explicit `profileID=codex`, `profileID=claude`, `profileID=cursor`, `profileID=grok`, `profileID=opencode`,
  `profileID=mimocode`, and `profileID=pi` can be launched by automation even
  when no `agents.toml` profile exists.
- `initialCommands` entries must be non-blank single-line strings with no NUL
  bytes. The list is capped at 16 entries, and each entry is capped at 4096
  UTF-8 bytes.
- `initialPrompt` is rejected unless the resolved profile supports trailing
  prompt arguments. Blank values are ignored; nonblank prompts must not contain
  NUL bytes and are capped at 65,536 UTF-8 bytes.
- `model` and `reasoningEffort` follow the provider support and syntax rules in
  the canonical `agent.launch` action descriptor. Unsupported reasoning for
  OpenCode or MiMo Code and unsafe configured argv shapes are rejected before
  launch mutation.
- environment keys must use shell variable syntax, values must be strings
  without NUL bytes, and duplicate keys across `environment`, `env`, and
  `env.NAME` forms are rejected.

### `automation.terminal_state`

Request payload:

- `panelID?: UUID string`
- `workspaceID?: UUID string`
- `windowID?: UUID string`

Result:

- `windowID: UUID string`
- `workspaceID: UUID string`
- `panelID: UUID string`
- `title: String`
- `cwd: String`
- `shell: String`
- `profileID: String | null`

Behavior:

- Compatibility shim over `app_control.run_query` with `id: "terminal.state"`.
- The resolved terminal always reports its owning `windowID`, whether you target it by `panelID`, `workspaceID`, or `windowID`.

### `automation.local_document_panel_state`

Request payload:

- `panelID?: UUID string`
- `workspaceID?: UUID string`
- `windowID?: UUID string`

Result:

- `workspaceID: UUID string`
- `panelID: UUID string`
- `stateTitle: String`
- `stateFilePath: String | null`
- `stateFormat: "markdown" | "yaml" | "toml" | "json" | "jsonl" | "config" | "csv" | "tsv" | "xml" | "shell" | null`
- `hostLifecycleState: String`
- `hostAttachmentID: UUID string | null`
- `currentTheme: String`
- `hasCurrentBootstrap: Bool`
- `pendingBootstrapScript: Bool`
- `currentAssetPath: String | null`
- `bootstrapContractVersion: Int | null`
- `bootstrapFilePath: String | null`
- `bootstrapDisplayName: String | null`
- `bootstrapFormat: "markdown" | "yaml" | "toml" | "json" | "jsonl" | "config" | "csv" | "tsv" | "xml" | "shell" | null`
- `bootstrapShouldHighlight: Bool | null`
- `bootstrapContentRevision: Int | null`
- `bootstrapIsEditing: Bool | null`
- `bootstrapIsDirty: Bool | null`
- `bootstrapHasExternalConflict: Bool | null`
- `bootstrapIsSaving: Bool | null`
- `bootstrapSaveErrorMessage: String | null`
- `bootstrapTheme: String | null`
- `bootstrapTextScale: Double | null`
- `bootstrapContentLength: Int | null`
- `bootstrapContentSHA256: String | null`

Behavior:

- Compatibility shim over `app_control.run_query` with `id: "panel.local-document.state"`.
- `panelID` is optional; when omitted, Toastty resolves the local-document panel from `workspaceID` or `windowID`, then prefers the focused right-panel local document, the active right-panel local document, the focused layout local document, and otherwise the first local-document panel in layout order.
- `automation.markdown_panel_state` is accepted as a legacy alias and returns the same payload.
- All `bootstrap*` fields are `null` when the panel runtime does not currently have an active bootstrap payload.

### `automation.browser_panel_state`

Request payload:

- `panelID?: UUID string`
- `workspaceID?: UUID string`
- `windowID?: UUID string`

Result:

- `workspaceID: UUID string`
- `panelID: UUID string`
- `stateTitle: String`
- `stateRestorableURL: String | null`
- `statePageZoom: Double`
- `statePageZoomOverride: Double | null`
- `hostLifecycleState: String`
- `hostAttachmentID: UUID string | null`
- `runtimePageZoom: Double`
- `navigationState: "idle" | "loading" | "finished" | "failed"`
- `observedURL: String | null`
- `title: String | null`
- `isLoading: Bool`
- `navigationError: { domain: String, code: Int, message: String } | null`

Behavior:

- Compatibility shim over `app_control.run_query` with `id: "panel.browser.state"`.
- `panelID` is optional; when omitted, Toastty resolves the browser panel from `workspaceID` or `windowID`, then prefers the focused right-panel browser, the active right-panel browser, the focused layout browser, and otherwise the first browser panel in layout order.
- The query obtains the panel's runtime and applies its configured state. This
  can start loading a hidden panel without selecting a workspace/tab or moving
  focus. Repeated queries for an unchanged destination do not restart loading.
  Panel creation and restoration do not eagerly instantiate every hidden browser.
  Background browsers still consume memory and can perform ongoing page work.
- `stateRestorableURL` is the configured/persisted destination, not evidence of
  success. `observedURL` is WebKit's actual URL with no requested-URL fallback;
  it can still describe the previous document while a new load is pending or
  has failed. `title` is the current WebKit title, normalized to null when empty.
- `navigationState` records the current navigation result. `idle` means no
  observed document-navigation result, including the internal start page and
  same-document history requests that produce no navigation callbacks. A pending
  request that has never received `didStartProvisionalNavigation` reports `idle`
  once WebKit is no longer loading. A later start, completion, or failure
  callback still updates that request's result.
- `finished` requires WebKit's `didFinish` callback for the current navigation;
  it does not establish HTTP success, application/SPA readiness, visual
  correctness, or video playback. Invalid destinations report `failed` even if
  an internal helper page loads.
- `isLoading` reports raw WebKit loading activity; false alone does not establish
  success. `navigationError` describes the current failure and is cleared when
  a new navigation starts. Superseded callbacks do not overwrite a newer result.
- `hostLifecycleState` describes UI attachment independently: `detached`,
  `attached`, or `ready`. `ready` means attached to a window. A detached host can
  finish navigation; screenshot requests remain unsupported while detached.
- For background verification, poll an explicit panel ID with a bounded deadline
  (for example once per second for up to 30 seconds). Stop on a query error,
  `finished`, or `failed`; compare `observedURL` with the expected destination
  and any known redirect. At the deadline, or when an older app omits these
  fields, report incomplete verification and the last state. Do not select or
  focus a panel to force readiness or claim visual verification from load state.

### `automation.scratchpad_panel_state`

Request payload:

- `panelID?: UUID string`
- `workspaceID?: UUID string`
- `windowID?: UUID string`

Result:

- `workspaceID: UUID string`
- `panelID: UUID string`
- `stateTitle: String`
- `stateDocumentID: UUID string | null`
- `stateRevision: Int | null`
- `stateSessionID: String | null`
- `hostLifecycleState: String`
- `hostAttachmentID: UUID string | null`
- `currentTheme: String`
- `hasCurrentBootstrap: Bool`
- `pendingBootstrapScript: Bool`
- `currentAssetPath: String | null`
- `diagnosticCount: Int`
- `recentDiagnostics: [{ sequence, source, kind, level, message, metadata }]`
- `bootstrapContractVersion: Int | null`
- `bootstrapDocumentID: UUID string | null`
- `bootstrapDisplayName: String | null`
- `bootstrapRevision: Int | null`
- `bootstrapMissingDocument: Bool | null`
- `bootstrapMessage: String | null`
- `bootstrapTheme: String | null`
- `bootstrapContentLength: Int | null`
- `bootstrapContentSHA256: String | null`

Behavior:

- Compatibility shim over `app_control.run_query` with `id: "panel.scratchpad.state"`.
- `panelID` is optional; when omitted, Toastty resolves the Scratchpad panel from `workspaceID` or `windowID`, then prefers the focused layout Scratchpad, the focused right-panel Scratchpad, the active right-panel Scratchpad, any right-panel Scratchpad, and otherwise the first layout Scratchpad.

### `automation.workspace_snapshot`

Request payload:

- `workspaceID?: UUID string`
- `windowID?: UUID string`

Result:

- `workspaceID: UUID string`
- `tabCount: Int`
- `selectedTabID: UUID string | null`
- `selectedTabIndex: Int | null`
- `tabIDs: [UUID string]`
- `slotCount: Int`
- `layoutPanelCount: Int`
- `panelCount: Int` (layout panels plus right-panel tabs across the workspace)
- `focusedPanelID: UUID string | null`
- `rootSplitRatio: Double | null`
- `slotIDs: [UUID string]`
- `slotPanelIDs: [UUID string]`
- `slotMappings: [{ slotID, panelID, panelKind, ... }]`
  - `panelKind` is `"terminal"` or `"web"`.
  - terminal entries add `title`, `cwd`, `shell`, `profileID`, `shortcutNumber`
    (1-based focus shortcut, null beyond the shortcut limit), `promptState`
    (`"busy"`, `"idleAtPrompt"`, `"exited"`, or `"unavailable"`), `isBusy`,
    `sessionID` and `agent` for a managed session on that panel (null
    otherwise), and `readable` (false when the user marked the panel private
    to other sessions).
  - web entries add `webDefinition` and `title`.
- `rightPanel: { isVisible, width, hasCustomWidth, isMaximized, tabCount, activeTabID, activePanelID, focusedPanelID, tabIDs, panelIDs, tabs }`
  - describes the selected workspace tab's right panel; switching workspace tabs changes this object with the selected tab
  - `width` is the stored custom width. When `hasCustomWidth` is false, the visible panel width is resolved responsively from the workspace width.
  - `isMaximized` is true while the right panel fills the workspace tab and hides the main area. Maximize never changes `width`, and it is not saved across relaunches.
  - each `tabs` entry contains `tabID`, `panelID`, `panelKind`, `webDefinition`, and `title`; model-backed identity fields are `filePath` for local documents, `url` for browsers, and `scratchpadDocumentID`, `scratchpadRevision`, and `scratchpadSessionID` for Scratchpads. Non-applicable fields are null.
- `layoutSignature: String`

`selectedTabIndex` is 1-based when present.

Behavior:

- Compatibility shim over `app_control.run_query` with `id: "workspace.snapshot"`.

### `automation.workspace_render_snapshot`

Request payload:

- `workspaceID?: UUID string`
- `windowID?: UUID string`

Result:

- `workspaceID: UUID string`
- `terminalPanelCount: Int`
- `allRenderable: Bool`
- `panels: [Object]`
  - each panel object currently includes:
    - `panelID`
    - `controllerExists`
    - `hostHasSuperview`
    - `hostAttachedToWindow`
    - `sourceContainerExists`
    - `sourceContainerAttachedToWindow`
    - `hostSuperviewMatchesSourceContainer`
    - `hostLifecycleState`
    - `hostAttachmentID`
    - `ghosttySurfaceAvailable`
    - `isRenderable`

### `automation.capture_screenshot`

Request payload:

- `step: String`
- `fixture?: String`
- `window?: String`: the identifier or accessibility identifier of the visible
  window to capture, such as `quick-entry.panel`. If it is omitted, the first
  visible window is captured.
- `frame?: Bool`: when `true`, the capture includes the title bar and its
  window buttons, not only the window's content. The default is `false`.

Result:

- `path: String`

Behavior:

- The PNG has the window's backing scale: 2x on a Retina display.
- If no visible window has the `window` identifier, return `INVALID_PAYLOAD`.
- If `fixture` is omitted, the current fixture name is used.
- If `fixture` is provided and does not match the current fixture, return
  `INVALID_PAYLOAD`.
- Output path is:
  `<artifactsDirectory>/ui/<sanitized-runID>/<sanitized-fixture>/<sanitized-step>.png`

### `automation.dump_state`

Request payload:

- `includeRuntime?: Bool`

Result:

- `path: String`
- `hash: String`

Behavior:

- Default output path is under
  `<artifactsDirectory>/ui/<sanitized-runID>/state/state-<stateVersion>.json`
- With `includeRuntime=false`, the dump contains serialized `AppState`
- With `includeRuntime=true`, the dump contains:
  - `appState`
  - `sessionRegistry`
  - `notifications`

## 7) implemented event types

Legacy note:

- `session.progress`, `session.needs_input`, and `session.error` are no longer
  implemented. Use `session.status` and `notification.emit` instead.

### `session.start`

Required:

- top-level `sessionID`
- top-level `panelID`
- payload `agent`

Accepted payload keys:

- `agent: lowercase agent ID`
- `cwd?: String`
- `repoRoot?: String`

Validation:

- `panelID` must refer to a live panel
- `agent` must be a valid lowercase agent ID
- Built-in examples include `claude`, `codex`, `cursor`, `opencode`, `mimocode`, and `pi`

Result:

- `eventType`
- `stateVersion`

### `session.scope.*`

These are request commands, not event envelopes. They manage cooperative
workspace scope for active managed sessions. Requests can identify the caller
with top-level `callerSessionID`; if a scope command omits payload `sessionID`,
Toastty falls back to that caller session ID.

Common result:

- `sessionID: String`
- `isScoped: Bool`
- `workspaceIDs: [UUID string]`
- `effectiveWorkspaceIDs: [UUID string] | null`
- `stateVersion?: Int` when the command mutates state

Commands:

- `session.scope.show`
  - payload `sessionID?: String`
  - returns the current scope without changing state
- `session.scope.set_current`
  - payload `sessionID?: String`
  - payload `panelID: UUID string`
  - scopes the caller session to its current workspace only by storing an empty
    explicit scope
  - if top-level `callerSessionID` is present, it must match the resolved
    session ID
  - rejects when `panelID` does not match the active session or no longer
    resolves to a Toastty panel
- `session.scope.set`
  - payload `sessionID?: String`
  - payload `workspaceIDs: [UUID string]`
  - replaces the explicit workspace scope with the supplied workspace IDs
- `session.scope.add`
  - payload `sessionID?: String`
  - payload `workspaceIDs: [UUID string]`
  - adds the supplied workspace IDs to the existing explicit scope
- `session.scope.clear`
  - payload `sessionID?: String`
  - clears the explicit scope and returns the session to unrestricted
    automation

Scoped app-control requests that target an unassigned workspace fail with
`scope_denied`. See [Workspace Scope](agents/workspace-scope.md) for v1
semantics, inherited child-launch scope, and enforcement coverage.

### `session.status`

Required:

- top-level `sessionID`
- payload `kind`
- payload `summary`

Optional top-level fields:

- `panelID?: UUID string`

Accepted payload keys:

- `kind: "idle" | "working" | "needs_approval" | "ready" | "error"`
- `summary: String`
- `detail?: String`

Behavior:

- `sessionID` must identify an active session
- `panelID` is optional; when present it must match the active session
- `summary` must be non-empty after trimming

Result:

- `eventType`
- `stateVersion`

### `session.background_activity`

Internal event used by Toastty-owned provider instrumentation to report child
agents and in-process subagents. Third-party integrations should generally use
`session.status` instead.

Required:

- top-level `sessionID`
- payload `phase`
- payload `kind`

Optional top-level fields:

- `panelID?: UUID string`

Accepted payload keys:

- `phase: "start" | "finish" | "sync"`
- `kind: "child_agent" | "subagent"`
- `activityID?: String`
- `displayName?: String`
- `command?: String`
- `modelIdentifier?: String` (bounded provider-reported child model metadata)
- `reasoningEffort?: String` (bounded provider-reported child effort metadata)
- `processID?: Int` (positive 32-bit integer)
- `preserveWhenUnlisted?: Bool` (optional for `start`; defaults to `false`)
- `pendingCount?: Int` (required and non-negative for `sync`)
- `pendingTasks?: [{ id, kind, label?, detail? }]` (optional for `sync`; `kind`
  is `process`, `workflow`, or `task`, and an unknown kind is read as `task`)
- `entries?: [{ id, displayName?, command?, modelIdentifier?, reasoningEffort? }]`
  (required for `sync`)
- `preserveUnlistedActivities?: Bool` (optional for `sync`; defaults to `false`)

Behavior:

- `sessionID` must identify an active session
- `panelID` is optional; when present it must match the active session
- `start` requires `activityID` and creates or refreshes one child activity
- profile fields are optional, sanitized at the socket boundary, and merged
  field-by-field when a later update supplies only one of them
- `finish` requires `activityID` and removes that activity
- `sync` is valid only for `kind: "subagent"`; it replaces the current
  subagent activity set and the pending background tasks. With
  `pendingTasks`, each task keeps its kind, label, and detail; without it,
  Toastty records `pendingCount` unnamed tasks (at most 9,999)
- `sync` with `preserveUnlistedActivities: true` also retains unlisted rows
  previously started with `preserveWhenUnlisted: true`; other unlisted rows
  still follow replacement semantics
- outstanding activities contribute child rows and can keep the parent in its
  waiting status projection instead of treating an intermediate ready/idle
  event as completion

Result:

- `eventType`
- `status: "accepted" | "noop"`
- `stateVersion`

### `session.claude_subagent_event`

Internal event emitted by the managed Claude hook ingestor. Requires an active
Claude `sessionID`; an optional `panelID` must match that session.

- `phase`: `spawned`, `started`, `finished`, `tool_use`, `tool_completed`, or `permission`
- `agentID`: non-empty stable Claude agent ID
- Optional: `toolUseID`, `displayName`, `command`, `summary`, `detail`, `modelIdentifier`, `reasoningEffort`

`spawned` registers a teammate from an explicit `teammate_spawned` response.
`started` reopens only registered teammates; ordinary subagents keep their
existing activity path. `finished` removes the specified child activity.
Tool events keep known teammate activity separate from the main session's
status. A child approval can temporarily replace that status; completion
restores it only if no later main status event has superseded the approval.
The result contains `eventType`, `status: "accepted" | "noop"`, and `stateVersion`.

### `session.cursor_hook_event`

Internal event used by Toastty's launch-scoped Cursor plugin. Manual wrappers
should generally use `session.status` instead.

Required:

- top-level `sessionID`
- payload `hookEventName`

Optional top-level fields:

- `panelID?: UUID string`

Accepted payload keys:

- `hookEventName: String`
- `conversationID?: String`
- `generationID?: String`
- `cloudHandoff?: Bool` (defaults to `false`)
- `kind?: "idle" | "working" | "needs_approval" | "ready" | "error"`
- `summary?: String`
- `detail?: String`

The payload also accepts:

- `text?: String` — prompt or final response text
- `modelIdentifier?: String` — an explicitly reported model

`text` is limited to 49,152 UTF-8 bytes (48 KiB) for `afterAgentResponse` and
65,536 UTF-8 bytes (64 KiB) for other events. `modelIdentifier` is limited to
512 UTF-8 bytes before surrounding whitespace is removed; a blank value is
treated as absent. These fields accept null
as absent. The socket decoder rejects non-string or oversized values. The CLI
hook parser truncates oversized prompt and response text before forwarding it,
and adds a visible `[Text truncated]` marker.

The normalized identifiers are each limited to 512 UTF-8 bytes. If any status
field is present, `kind` and a nonblank `summary` are required. Status summary
and detail text have control characters and repeated whitespace removed and are
limited to 80 and 240 characters, respectively. Although the shared status
schema can decode `needs_approval`, the Cursor reducer rejects that kind because
Cursor's provider hook contract does not prove an approval wait.

Behavior:

- `sessionID` must identify an active managed Cursor session
- `panelID` is optional; when present it must match the active session
- `sessionStart` requires an Idle status and claims the root conversation; its
  own generation ID cannot claim a turn
- while no root conversation is confirmed, the latest identified
  `beforeSubmitPrompt` is accepted into temporary memory without changing
  visible status or claiming identity. Acceptance advances `stateVersion`.
  Startup consumes it only if its conversation matches the confirmed root;
  otherwise it is discarded. A `stop` with the same conversation and generation
  and a Ready, Idle, or Error status cancels the pending prompt without
  publishing completion. A `sessionEnd` for the same conversation or managed-session
  cleanup also discards it
- `beforeSubmitPrompt` latches its current `generationID` only for the confirmed
  root conversation; later tool and terminal events must match both
- the first accepted `beforeSubmitPrompt` for a generation publishes nonempty
  `text` as a user message and `modelIdentifier` as the reported execution
  profile when present. A buffered early prompt publishes only after startup
  confirms its root conversation
- `afterAgentResponse` publishes nonempty `text` as a final assistant message
  only for the confirmed root conversation and a previously observed generation.
  Duplicate response text for that generation is suppressed. A delayed response
  can add transcript text, but cannot change session status or reopen input
- `text` and `modelIdentifier` do not publish conversation content on other
  hook events
- `stop` never establishes identity, and an unidentified, nested, or stale
  completion is ignored instead of clearing newer work
- a matching completed `stop` after a `cloudHandoff` prompt becomes
  non-actionable **Idle / Handed off to Cursor Cloud**, not local completion
- a matching error-ending `sessionEnd` reports Error; a matching non-error
  ending retires the root correlation and, when a turn is still active, clears
  Working to **Idle / Stopped** without claiming completion

Result:

- `eventType`
- `status: "accepted" | "ignored"`
- `stateVersion`

### `session.grok_hook_event`

Internal event produced by `session ingest-agent-event --source grok-hooks`.
Manual wrappers should generally use `session.status` instead.

Required: top-level `sessionID`, plus payload `kind` (a recognized native Grok
event name), `nativeSessionID` (UUID), `timestamp` (finite Unix seconds), and
`isSubagent` (boolean). Optional top-level `panelID` must match the active managed
Grok session when provided.

Optional payload fields:

- `promptID`: UUID
- `toolName`, `toolUseID`: strings, each at most 256 UTF-8 bytes
- `notificationType`: string, at most 128 UTF-8 bytes
- `sessionFilePath`, `cwd`: strings, each at most 4096 UTF-8 bytes

Strings reject control characters. Paths preserve whitespace; other optional
strings are trimmed. Tool arguments and output are not forwarded. Tool-call IDs
correlate tool hooks that omit prompt IDs, within the active root conversation
and prompt window. Nested and stale events cannot complete a newer turn.
Working details describe the current tool category; permission notifications
retain Needs approval until the associated call completes or the turn changes.
`Stop` reports provisional Waiting; the later idle notification confirms Ready.

The result contains `eventType`, `status: "accepted" | "ignored"`, and
`stateVersion`.

### `session.codex_hook_event`

Internal event used by Toastty's installed Codex status hook forwarder. Manual
wrappers should generally use `session.status` instead.

Required:

- top-level `sessionID`
- payload `hookEventName`

Optional top-level fields:

- `panelID?: UUID string`

Accepted payload keys:

- `hookEventName: String`
- `source?: String`
- `permissionMode?: String`
- `toolUseID?: String`
- `callID?: String`
- `approvalID?: String`
- `threadID?: String`
- `turnID?: String`
- `subagentID?: String`
- `subagentType?: String`
- `spawnToolUseID?: String`
- `spawnTaskName?: String` (bounded to 80 characters)
- `spawnMessage?: String` (bounded to 512 characters)
- `promptFingerprint?: String`
- `kind?: "idle" | "working" | "needs_approval" | "ready" | "error"`
- `summary?: String`
- `detail?: String`
- `nativeSessionID?: String`
- `sessionFilePath?: String`
- `cwd?: String`

The socket payload keys use camelCase; Toastty's CLI maps Codex hook JSON
`permission_mode`, `tool_use_id`, `call_id`, and `approval_id` into
`permissionMode`, `toolUseID`, `callID`, and `approvalID` respectively. These
three operation identifiers are independent optional values. Missing, null,
empty, or non-string identifier values are treated as absent. Codex's current
`PermissionRequest` hook payload normally supplies none of them, so consumers
must not assume approval hooks have an operation identifier or synthesize one.

For recognized
`spawn_agent` `PreToolUse` events, the CLI also maps `tool_use_id` and the task
fields as provided into the internal `spawn*` keys. `spawnToolUseID` is required
whenever either other spawn field is present. Newer Codex builds leave the task
name readable but encrypt the delegated `message` as an opaque ciphertext token;
Toastty discards such message payloads app-side so they never become row
descriptions.

Behavior:

- `sessionID` must identify an active session
- `panelID` is optional; when present it must match the active session
- When `kind` is present, `summary` is required for payload validation. Its
  presence does not guarantee a session-status update: managed Codex sessions
  keep the status authority selected at launch, and root-thread/turn
  qualification can reject an otherwise valid hook before status projection.
  Subagent lifecycle hooks are reconciled through their own path and can return
  after updating collaboration state without applying the payload's generic
  status.
- `SubagentStart` with a `subagentID` creates or reopens a collaboration-agent
  child row. `SubagentStop` with the same ID removes it. The optional
  `subagentType` becomes the initial row label; the generic `default` type is
  shown as `Sub-agent` only when the row is created, so a repeated Start for a
  live row keeps a correlated task-name label instead of resetting it. A
  meaningful `subagentType` always becomes the label. For managed Codex sessions, Toastty correlates the
  `PreToolUse` spawn metadata with the session recording's tool-use-to-agent-ID
  mapping. The task name and any available plaintext description may arrive
  before or after `SubagentStart` and enrich the row without changing its
  hook-owned lifecycle. An encrypted message leaves the named row without a
  description.
  Correlation state is bounded and cleared with the session; metadata alone
  cannot create, reopen, finish, or resurrect a row.
- Hook-tracked collaboration agents are lifecycle-driven: they are not removed
  by the session-recording fallback's stale-activity limit or by a corrected
  Codex rollout path while the owning session remains active.
- For first-party Codex sessions that use Toastty status notifications, Toastty
  latches root identity from root-starting hooks (`SessionStart` and
  `UserPromptSubmit`) and ignores later hook events from different threads.
  `Stop` hooks do not establish root identity by themselves, so a spawned
  subagent completion cannot mark the parent session **Ready** just because it
  arrived before a root hook. When `threadID` is unavailable, a `Stop` hook can
  still match the active root `turnID`; completely unthreaded `Stop` payloads
  remain accepted for legacy compatibility. `SessionStart` events with
  `source: "clear"` replace the latched root identity.
- Accepted `SessionStart` hook events also update Codex native resume metadata
  when `nativeSessionID`, `sessionFilePath`, and `cwd` are present.

Result:

- `eventType`
- `status: "accepted" | "ignored"`
- `stateVersion`

### `session.codex_notify_completion`

Internal event used by Toastty's built-in Codex notify hook. Manual wrappers
should generally use `session.status` instead.

Required:

- top-level `sessionID`
- payload `type`
- payload `detail`

Optional top-level fields:

- `panelID?: UUID string`

Accepted payload keys:

- `type: String`
- `detail: String`
- `threadID?: String`
- `turnID?: String`
- `lastInputMessageFingerprint?: String`
- `inputMessageCount?: Int`

Behavior:

- `sessionID` must identify an active session
- `panelID` is optional; when present it must match the active session
- For first-party Codex sessions that use Toastty status notifications, Toastty
  matches threaded completions against the recorded root prompt so spawned
  subagent completions do not clear the parent session's **Working** state
- When a completion is accepted, Toastty maps it to **Ready** with `detail` as
  the completion detail
- Ignored completions do not increment `stateVersion`
- Legacy unthreaded Codex completion payloads remain accepted for compatibility

Result:

- `eventType`
- `status: "accepted" | "ignored"`
- `stateVersion`

### `session.update_files`

Required:

- top-level `sessionID`
- payload `files`

Optional top-level fields:

- `panelID?: UUID string`

Accepted payload keys:

- `files: [String]`
- `cwd?: String`
- `repoRoot?: String`

Behavior:

- `sessionID` must identify an active session
- `panelID` is optional; when present it must match the active session
- `files` must be a non-empty string array
- Relative file paths require `cwd`
- Updates are coalesced per session before being written into `SessionRegistry`

Result:

- `eventType`
- `queuedFiles`
- `stateVersion`

### `session.update_resume_record`

Internal event used by Toastty's built-in agent instrumentation to persist
provider-native resume metadata. Manual wrappers should generally use
`session.status` and the other public session commands instead.

Required:

- top-level `sessionID`
- top-level `panelID`
- payload `agent`
- payload `nativeSessionID`
- payload `sessionFilePath`
- payload `cwd` unless the active session already has a recorded working
  directory

Accepted payload keys:

- `agent: lowercase agent ID`
- `nativeSessionID: String`
- `sessionFilePath: String`
- `cwd?: String`

Behavior:

- `sessionID` must identify an active session
- `panelID` must match the active session
- `agent` must match the active session's agent
- When payload `cwd` is omitted, Toastty uses the active session's recorded
  working directory; if neither is available, the event is rejected
- Toastty stores the resume record on the active terminal panel so restored
  managed Codex, Claude, OpenCode, MiMo Code, and Pi panels can resume the
  provider-native session instead of starting a fresh profile command
- Toastty stamps the active session's explicit workspace scope onto the stored
  record; clients do not send scope in this event payload
- If the record does not change panel state, `stateVersion` may be unchanged

Result:

- `eventType`
- `stateVersion`

### `session.stop`

Required:

- top-level `sessionID`

Optional top-level fields:

- `panelID?: UUID string`

Accepted payload keys:

- `reason?: String`

Behavior:

- `sessionID` must identify an active session
- `panelID` is optional; when present it must match the active session
- Flushes all coalesced file updates before stopping the session

Result:

- `eventType`
- `stateVersion`

### `notification.emit`

Required payload:

- `title: String`
- `body: String`

Optional payload:

- `workspaceID?: UUID string`
- `panelID?: UUID string`
- `windowID?: UUID string`

Routing:

- If `workspaceID` is present, use that workspace
- Else if `panelID` is present, resolve its workspace
- Else resolve workspace selection from the remaining payload
  - `windowID` is used when present
  - otherwise the event succeeds only when exactly one window exists

Result:

- `eventType`
- `notificationStored: Bool`
- `sendSystemNotification: Bool`
- `stateVersion`

## 8) error codes

Current response error codes:

- `INVALID_JSON`
- `INVALID_ENVELOPE`
- `INCOMPATIBLE_PROTOCOL`
- `UNKNOWN_EVENT_TYPE`
- `UNKNOWN_COMMAND`
- `INVALID_PAYLOAD`
- `CONFIRMATION_REQUIRED`
- `CLOSE_BLOCKED`
- `PANEL_READ_DENIED`
- `INTERNAL_ERROR`

## 9) implementation notes that are not separate protocol guarantees

- `session.update_files` coalescing currently uses a 0.5 second window per session.
- The protocol does not currently expose a standalone schema version beyond
  `protocolVersion`.
- The repo ships a `toastty notify` CLI wrapper plus session-oriented CLI
  commands; they are transport conveniences over the same socket protocol.
