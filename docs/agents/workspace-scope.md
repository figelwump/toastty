# Workspace Scope

Toastty supports opt-in cooperative workspace scoping for orchestration automation. It is meant to help agent sessions stay inside user-assigned workspaces. It is not a hard security sandbox and does not isolate terminal processes, filesystems, credentials, or every legacy/debug automation command.

## Semantics

- Unscoped sessions are unrestricted.
- Scoped sessions are scoped at workspace granularity.
- A scoped session can automate its current workspace and every workspace explicitly assigned to it.
- A snapshot of the current workspace or an assigned workspace reports its parent ID even when the parent is outside the session's scope. This placement metadata does not grant automation access to the parent.
- The current-workspace allowance is live. If the session moves to another workspace, that implicit allowance follows the session.
- An empty explicit scope means the session is scoped to its current workspace only.
- Sessions in the same workspace share automation access to that workspace.
- Restored managed sessions keep their explicit scope across app restart while their native resume record remains valid.
- When the managed session exits, stops, or its terminal panel is closed, its scope is cleared with the session. A later unrelated session starts unscoped unless it inherits scope from a scoped parent or is explicitly scoped again.
- Requests without a caller session ID are unrestricted.
- Requests from an unknown or stopped caller session are unrestricted in v1, and Toastty logs a warning once for that caller.

Managed sessions stamp caller identity from their own `TOASTTY_SESSION_ID` environment. A session that clears or forges that value can bypass this cooperative scope, so workspace scope must not be treated as an authorization or security boundary.

## Child Launches

When a scoped parent launches a child session, the child inherits a snapshot of the parent's effective workspace scope at launch time. Later scope changes on the parent do not update the child automatically. Unscoped parents launch unscoped children.

If a scoped session creates a workspace through `workspace.create`, Toastty binds the new workspace into that session's explicit scope before returning success. A managed session's `workspace.create` also nests the new workspace under the caller's workspace as a task space (see `workspace.create` and `workspace.set-parent` in `docs/cli-reference.md`); pass `parent=none` to opt out. Agent launches into existing workspaces require access to the target workspace.

A delegation that requires a terminal reply to the parent must retain the parent workspace in the child's assigned scope when narrowing after launch: `terminal.send-text` to the parent's panel is a workspace automation like any other, and `expectedSessionID` prevents delivery to a replacement session but does not bypass scope. This grants automation access to the entire parent workspace. A session ID also changes when Toastty relaunches and restores the session, so a reply route that names one breaks after a relaunch.

Tasks avoid both problems. Toastty starts task-space sessions unscoped, unless the session that created the task was scoped; then the task saves that session's effective scope when it is created, and its agent gets that scope plus its own task space. `task.send` addresses an agent by task ID, resolved at delivery. Prefer `task.send` and `task.watch` over panel and session IDs for replies between agents; see `docs/tasks.md`.

## CLI

Use the bundled CLI from a managed session or pass `--session` explicitly:

```bash
toastty session scope show [--session <id>]
toastty session scope set-current [--session <id>]
toastty session scope set [--session <id>] --workspace <id> [--workspace <id> ...]
toastty session scope add [--session <id>] --workspace <id> [--workspace <id> ...]
toastty session scope clear [--session <id>]
```

When `--session` is omitted, the CLI uses `TOASTTY_SESSION_ID`. If neither is available, the command fails with a usage error.

Use `set-current` from inside a managed session to fence that session to its current workspace. It requires `TOASTTY_PANEL_ID`, verifies that panel still belongs to a Toastty workspace, and stores an empty explicit scope so future own-workspace access remains live. Use `add --workspace` only for additional pre-existing workspaces the user explicitly assigned, and `clear` to return to unrestricted automation.

## Enforcement Coverage

V1 enforcement focuses on orchestration-relevant app-control paths, including workspace and terminal targeting, reading terminal state or visible text, sending terminal text, browser/local-document/Scratchpad panel targets, workspace creation, and agent launch.

On Linux, `toastty browser list --all` returns only panels in workspaces the caller can automate. Explicit browser targets, including the destination of `toastty browser open --new`, must be in scope.

`workspace.set-annotation` and `workspace.clear-annotation` enforce access to
their target workspace. The read-only `annotation.keys` query is an intentional
exception: it returns runtime-global current and historical annotation key
strings to scoped callers, but never colors, workspace IDs, usage counts, chip
text, or URLs.

Legacy and debug automation-mode commands such as `automation.reset`, `automation.load_fixture`, `automation.dump_state`, `automation.capture_screenshot`, and session/status events are outside v1 scope enforcement unless they delegate through app-control. Treat workspace scope as cooperative guidance, not complete automation isolation.

When a scoped request targets an unassigned workspace, Toastty returns:

```json
{
  "code": "scope_denied",
  "message": "This workspace is outside your assigned scope. If the user explicitly assigned it, run toastty session scope add; otherwise stop and report."
}
```
