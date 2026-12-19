# Tasks

A task is a piece of work you hand to an agent. You describe it, Toastty saves
it, makes a task space for it under a workspace, and starts the agent there.
The task keeps its own record, so it exists before its task space is ready and
after setup fails.

This page starts with [your first task](#your-first-task), the
[approval prompts](#approval-prompts) that a task's agent meets, and
[what changes when you update from 0.9.x](#updating-from-09x). The rest is the
reference: the quick entry panel, creating tasks from the CLI, from
an agent, or from Toastty Mobile, moving a task into its own git worktree, the
coordinator, task stages with the
sidebar and the Tasks view, and `~/.toastty/tasks.toml`.

A task needs a workspace and an agent. You choose them when you create the
task; `[defaults]` in `tasks.toml` fills an agent, model or effort you leave
out, and a task without a workspace waits in Needs you until you pick one.
The agent's first message includes the task text and attached files. The
start skill, or fallback instructions for a custom skill, tells it how to
ask the coordinator and to run `toastty task needs-reply` before it ends a
turn with a question for you.

## Your first task

You need:

- A project folder that is a git repository with a GitHub remote. A task's
  pull request, its review state and its merge go through GitHub.
- The GitHub CLI `gh`, signed in (`gh auth status` says so), and `git` and
  `python3` on your login shell's `PATH`. Toastty runs them from that `PATH`
  to read the pull request and to merge it.
- One agent that Toastty can start, such as Claude Code or Codex, installed
  and signed in.

You install no skills. The task skills ship in the app, and Toastty gives them
to each agent it starts; **Toastty > Manage Toastty Skills…** lists them.

1. Open the project in Toastty: a workspace with a terminal in the
   repository.
2. Press `Option+Shift+T`, from any app. Write what you want done. The
   **Workspace** pill (`Cmd+1`) names the project, and the **Agent** pill
   (`Cmd+2`) the agent. Press `Cmd+Return`.
3. The task shows in the sidebar, in the project's card. Its agent runs in a
   new task space under the project, starts from your text, and asks its
   questions or states its plan. Click the row to read and answer.
4. Tell the agent to implement it, for example "go ahead and implement it".
   The agent runs `toastty task start-work`. Toastty makes a git worktree
   next to your checkout, on a new branch, and continues the same
   conversation there in a new tab. Your checkout does not change. See
   [Work in a git worktree](#work-in-a-git-worktree).
5. The agent implements and verifies the work, pushes the branch and opens a
   pull request. The task moves to **Ready to review**, with a `PR #N` chip.
6. Read the pull request; the agent opens it in the task space's right panel.
   To accept it, press **Merge** in the task space's top bar, or
   `Option+Shift+M`. The agent checks review threads and CI, and Toastty
   merges the commit you accepted. The task is then Done. 24 hours later
   Toastty closes the task space, removes the worktree and deletes the
   branch; on Linux it does this within 30 seconds of the agent's turn
   ending. See
   [Merge a task](#merge-a-task).

In their default modes, Claude Code and Codex ask before most of these
commands. See [Approval prompts](#approval-prompts).

### Google Antigravity

Install the official [Antigravity CLI](https://antigravity.google/docs/cli-getting-started/)
(`agy` 1.5.26 or later) and run it in a terminal to sign in with a personal
Google Account that has access to Gemini 4 Neon through Google AI Pro or
Ultra. Choose **Google Antigravity** in the Mac task picker. Toastty uses
Gemini 4 Neon with Medium effort by default. Choose Low, High, or Extra
(`xhigh`) from the effort picker when you need a different setting.

Toastty stages its shipped and user skills for the task launch. It also
trusts the task's worktree, or its project folder, for that launch only, so
Antigravity does not ask whether you trust the folder. A launch in any other
folder still asks. Toastty does not change your Antigravity settings. Antigravity's own permission settings apply: approve tool requests
in the task terminal, or allow commands with `permissions.allow` rules such
as `command(git)` in `~/.gemini/antigravity-cli/settings.json`. If your plan
quota runs out, check `/usage` in the task terminal. Toastty turns off
AI-credit overages for the task launch.

To start directly in a worktree, use
`toastty task create "…" --agent antigravity --start-work`.
Moving an existing Antigravity task into a worktree starts a fresh
conversation. Restarting a stopped task can resume its saved conversation
in the same directory.

### Then start the coordinator

The coordinator is one long-lived agent session that follows all your tasks:
it tells you what needs you, unblocks stuck tasks and turns your requests into
tasks. See [The coordinator](#the-coordinator).

- **Start it** when Toastty asks at a first launch (**Start Coordinator**), or
  later with **Agent > Open Coordinator** or the command palette.
- **Its agent:** it runs the `claude` profile unless `[coordinator] agent`
  in [`~/.toastty/tasks.toml`](#toasttytaskstoml) names another.
- **The first time you write to it**, it asks how to set it up: which agent and model for which
  work, which project for which work, how it talks to you, how much proof it
  checks before a review, and when it reviews its own work. Each part has a
  suggested answer, and "yes" takes them all. See
  [The first run](#the-policy-file).
- **Quick entry then goes to it.** `Option+Shift+T` sends your text to the
  coordinator, and it creates the task. See
  [Quick entry with the coordinator](#quick-entry-with-the-coordinator).

The coordinator runs turns by itself, also while you are away. Toastty wakes it
when a task needs you, gets an alert, or merges while something waits for that
merge, and at the time the coordinator set for its next check. Once a day, at
09:00 by default, it brings the list of what waits for you. Each of these is a
turn of its agent and counts toward your agent's usage. Close the Coordinator
workspace to stop it. See
[When Toastty wakes the coordinator](#when-toastty-wakes-the-coordinator).

### On Linux

The Linux app has the same tasks, Tasks view, sidebar, quick entry and
coordinator. The keys differ: Ctrl takes Command's place, Show Tasks is
`Ctrl+Shift+D` (`Ctrl+Shift+T` opens a tab), the coordinator's dock is
`Ctrl+Shift+K`, and quick entry is `Alt+Shift+T`. In every app the key
goes through the desktop's global shortcuts portal, which asks you before
it binds the key. Quick entry is a normal small window. Webhook keys are
kept in `task-webhook-secrets.json` beside `task-webhooks.json`, readable
by you only. See [Linux](linux.md#tasks-and-the-coordinator).

## Approval prompts

A task's agent runs commands such as `toastty task start-work`, `git push`
and `gh pr create`. In their default permission modes, Claude Code and Codex
ask you before such commands. A coordinator asks again on each wake, often
while you are away. Toastty adds no allow rules of its own. The rules below
let the commands run without a question. Each one gives the agent more power,
so add only what you accept.

The shipped skills write each Toastty command as `toastty`, then the command
words, then `--json` and the other arguments, such as
`toastty task get --json`. Toastty puts `toastty` on `PATH` in each terminal
and agent session it manages, so a rule on the first words of the command
matches it. Without the rules, the agent asks before each of these commands
and runs it when you approve.

The rules below allow the Toastty commands that read, create, start, message
and watch tasks (`task get`, `list`, `workspace-choices`, `watches`, `create`,
`start-work`, `send`, `watch`, `unwatch`, `needs-reply`, `waiting` and
`ready-for-review`), the coordinator's `status`, `send`, `reply`, `wake` and
`watch`, and `query run`, which only reads. Every other Toastty command still asks,
among them `task merge`, `task request-merge`, `task archive`, `task delete`
and `task mark-done`.

A rule does not match these forms, so they still ask:

- `--json` before the command words, as in `toastty --json task get`.
- `"$TOASTTY_CLI_PATH"` in place of `toastty`. The skills use it only when
  `toastty` is not on `PATH`, as when `enable-agent-command-shims = false`
  (see [Configuration](configuration.md)).
- A variable in the command's words, such as
  `--socket-path "$TOASTTY_SOCKET_PATH"`.

### Claude Code

Add the rules to `permissions.allow` in `~/.claude/settings.json`, beside the
rules that you already have:

```json
{
  "permissions": {
    "allow": [
      "Bash(toastty task get *)",
      "Bash(toastty task list *)",
      "Bash(toastty task workspace-choices *)",
      "Bash(toastty task watches *)",
      "Bash(toastty task create *)",
      "Bash(toastty task start-work *)",
      "Bash(toastty task send *)",
      "Bash(toastty task watch *)",
      "Bash(toastty task unwatch *)",
      "Bash(toastty task needs-reply *)",
      "Bash(toastty task waiting *)",
      "Bash(toastty task production-down *)",
      "Bash(toastty task ready-for-review *)",
      "Bash(toastty coordinator status *)",
      "Bash(toastty coordinator send *)",
      "Bash(toastty coordinator reply *)",
      "Bash(toastty coordinator wake *)",
      "Bash(toastty coordinator watch *)",
      "Bash(toastty query run *)",
      "Bash(git push *)",
      "Bash(gh pr create *)",
      "Bash(gh pr view *)",
      "Bash(gh pr checks *)"
    ]
  }
}
```

`Bash(toastty task get *)` also matches `toastty task get` with no arguments.
The rules in a project's own `.claude/settings.json` apply only after you
trusted that folder in Claude Code.

For model lookup, add `"WebSearch"` to `permissions.allow` in
`~/.toastty/coordinator/.claude/settings.local.json` to allow searches
without a prompt in the Coordinator only. Keep your other rules in that
file. With no standing approval, Claude may ask before searching. On Mac,
choose **Show Terminal** to answer. A paired iPhone with **Approve
requests** enabled can answer supported Claude prompts in Coordinator
chat. Toastty leaves these permissions to you.

On a wake, a coordinator reads tasks (`task list` through `jq`, `task get`),
sends to them (`task send --text-file message.md`), answers a sender
outside Toastty (`coordinator reply <id> --text-file message.md`), sets its next check
(`coordinator wake`, `coordinator watch`), reads pull requests
(`gh pr view`, `gh pr checks`) and reads its Scratchpads (`query run`). The
rules above cover these commands. It also edits files in its own folder on
each wake: it writes `ledger.md`, and `message.md` before each send. In the
default mode Claude Code asks before each edit. To let a coordinator edit
the files in its folder with no question, also add this rule:

```json
"Edit(~/.toastty/coordinator/**)"
```

The rule also lets it edit `policy.md` with no question. The coordinator
still asks before it commits a change to its policy (`git commit` in its
folder), and before `task request-merge`.

Tested in Claude Code's default permission mode:

- Claude Code 2.1.310, in a real task session of a Toastty build with these
  skills, with only these rules: the agent followed `toastty-task-start` and
  ran `toastty task get --json`, `toastty task ready-for-review --json` and
  `toastty task get --json` with no question. A later
  `toastty task delete` asked. Without the rules, it asked before each of
  the three commands, and each ran after approval.
- Claude Code 2.1.326 with a stand-in `toastty` (`claude -p`, only these
  rules): these ran with no question: `toastty task get` with and without
  `--json`, a `task create` over several lines, `task send` with the text in
  a here-document, the coordinator's `task list --json | jq …` read,
  `coordinator wake` and `coordinator watch`, and `query run … --json`.
  These asked:
  `toastty --json task get`, `task delete`, `task request-merge`, and
  `task get --json --socket-path "$TOASTTY_SOCKET_PATH"`.
- Claude Code 2.1.326, the coordinator's files: without the `Edit` rule, an
  edit of `ledger.md` and a new `message.md` in its folder each asked. With
  `Edit(~/<folder>/**)`, both ran with no question, and so did
  `toastty task send <id> --text-file message.md`.
- The `git push` and `gh pr create` rules were tested with Claude Code
  2.1.325 and stand-in `git` and `gh` programs. The `gh pr view` and
  `gh pr checks` rules were not tested.

### Codex

Codex [rules](https://developers.openai.com/codex/rules) go in a file under
`~/.codex/rules/`, such as `~/.codex/rules/toastty.rules`. A rule with
`decision = "allow"` runs a matching command outside the sandbox with no
question. The Toastty commands need that: they connect to Toastty's local
socket, which Codex's `workspace-write` sandbox blocks.

```python
prefix_rule(
    pattern = ["toastty", "task", ["get", "list", "workspace-choices", "watches",
        "create", "start-work", "send", "watch", "unwatch", "needs-reply",
        "waiting", "ready-for-review"]],
    decision = "allow",
)
prefix_rule(
    pattern = ["toastty", "coordinator", ["status", "send", "reply", "wake", "watch"]],
    decision = "allow",
)
prefix_rule(pattern = ["toastty", "query", "run"], decision = "allow")
# The coordinator reads tasks through jq.
prefix_rule(pattern = ["jq"], decision = "allow")
prefix_rule(pattern = ["git", "push"], decision = "allow")
prefix_rule(pattern = ["gh", "pr", ["create", "view", "checks"]], decision = "allow")
```

Codex matches a rule only against a command that it can split into plain
words. With the `jq` rule, the coordinator's task read,
`toastty task list --json | jq …`, runs with no question. A coordinator writes
each message to `message.md` in its folder, which needs no question inside
Codex's sandbox, and sends it with `task send --text-file message.md`, which
the rules match. It still passes a new task's text through
`"$(cat <<'END' …)"`, which Codex cannot split into words, so creating a task
asks in Codex.

Without the rules, the shipped skills tell Codex to ask for escalation for
each Toastty command, and Codex asks you before it runs one.

Tested:

- Codex 0.169.0:
  `codex execpolicy check --rules toastty.rules -- toastty task get --json`
  reports `allow`, and so do the other allowed commands in the forms the
  skills write. `toastty --json task get`, `task delete`, `task merge`,
  `task request-merge`, `task archive`, `task mark-done` and `action run`
  match no rule. `git push -u origin HEAD` matches the `git push` rule. The
  `git` and `gh` rules were not tried in a real session.
- Codex 0.167.0 in its default sandbox and approval mode
  (`workspace-write`, `on-request`), in a real task session of a Toastty
  build with these skills, with a Codex home that held only these rules
  (without the `git` and `gh` lines): the agent followed
  `toastty-task-start` and ran `toastty task get --json`,
  `toastty task ready-for-review --json` and `toastty task get --json` with
  no question, and each reached Toastty. `toastty task list --json | jq -c …`
  also ran with no question. A later `toastty task delete` asked for
  escalation. Without the rules, Codex asked before each of the three
  commands, and each ran after approval.
- Codex 0.169.0, `codex exec` with the `workspace-write` sandbox, a Codex
  home that held only these rules, and a stand-in `toastty`: after Codex
  wrote `message.md` with its file tool, `task send <id> --text-file
  message.md` ran outside the sandbox with no question. A `task send` with
  the text in `"$(cat <<'END' …)"`, or in a here-document on
  `--text-file /dev/stdin`, ran inside the sandbox, where the real `toastty`
  cannot reach Toastty, so it asks for escalation.

For a coordinator that runs while you are away, Codex can let a model review
the escalation requests in place of you: start it with
`approvals_reviewer = "auto_review"` in the profile it runs, as Codex's
[auto-review](https://developers.openai.com/codex/sandboxing/auto-review)
describes. Not tested with Toastty.

## Updating from 0.9.x

This version adds tasks, quick entry and the coordinator. What changes for you
when you update:

- **Task spaces become tasks.** Every task space that was open before the
  update shows as a task in the sidebar's project cards and in the Tasks view.
  One with a `PR #N` chip shows as **Ready to review**: it counts in the blue
  Needs you number and joins the `Cmd+Shift+A` cycle; with a draft or closed
  pull request it is Idle, and with a merged one Done. Toastty asks `gh` about
  its pull request until it merges or the task is Done: after 15 seconds
  while checks run or readiness is unknown, else after 2 minutes. Such a task
  space stays watched only, without a task record, until you choose **Track
  as Task** or run `toastty task adopt`; see the end of [Stages](#stages).
  Its done checkbox finishes it, and the questions to GitHub stop.
- **A paired iPhone can act on tasks.** Toastty Mobile's **Task actions**
  (merge, archive, which can also close the pull request, and delete) are on
  for every paired phone, also for a phone paired before the update. To turn
  them off for one phone, open **Remote Access** in Toastty's settings and
  turn off **Task actions** for that device under **Paired Devices**. See
  [Acting on tasks](remote-access.md#acting-on-tasks).
- **Toastty asks before it takes `Option+Shift+T` in every app.** The key
  opens quick entry, so other apps, a terminal that uses Option as Meta among
  them, no longer get it. The What's new sheet at the first launch after the
  update has **Use ⌥⇧T in every app**, on by default; clear it to leave the
  key to other apps. Change the key later with `[quick_entry] shortcut` in
  `~/.toastty/tasks.toml`, or turn it off with `shortcut = "none"`, then
  choose **Toastty > Reload Configuration**. See [Quick entry](#quick-entry).
- **Toastty offers the coordinator once.** At the first launch after the
  update, the What's new sheet asks whether to start the coordinator.
  **Not Now** is saved; open it later from **Agent > Open Coordinator**. See
  [Then start the coordinator](#then-start-the-coordinator).
- **The sidebar groups by state.** Each project card lists its sessions and
  task spaces under **Needs you**, **Ready to review**, **Running** and
  **Idle**, and a switcher above the cards shows **All** or only what **Needs
  you**. See [The sidebar and the Tasks view](#the-sidebar-and-the-tasks-view).
- **The worktree example skills are replaced.** The shipped
  `toastty-task-start` and `toastty-task-merge` skills take a task into a
  worktree and merge it. If you copied the old `worktree-create`,
  `worktree-done` or `worktree-cleanup` examples into `~/.toastty/skills`,
  delete those copies. They still load and still work, so an agent can pick
  them in place of the task skills; `worktree-done` turns on GitHub
  auto-merge (`gh pr merge --auto`), which the task merge never does.

## Quick entry

Press `Option+Shift+T` from any app, Toastty included, to open the quick entry
panel. Write the task, attach what helps, and press `Cmd+Return` or Create
Task. Toastty saves the task at once and shows "Task created".
Focus goes back to the app you were in.

The key works in every app, so other apps and Toastty's own terminals no
longer get it. Toastty asks first: the What's new sheet at the first launch
has **Use ⌥⇧T in every app**, on by default. Until you answer, and after you
clear it, **File ▸ New Task…** opens the panel. A `shortcut` in
[`tasks.toml`](#toasttytaskstoml) wins over that answer.

While [the coordinator](#the-coordinator) exists, the same panel sends your
text to it, and the coordinator makes the task; see
[Quick entry with the coordinator](#quick-entry-with-the-coordinator). The
rest of this section describes the panel with no coordinator, and what
`Option+Cmd+Return` does with one.

- **Attach files** by dropping them anywhere on the panel, including a
  screenshot's thumbnail, by pasting an image or a copied file with `Cmd+V`,
  or with Attach. Toastty copies each file when you add it, so a screenshot
  that macOS later moves or deletes is still attached. A task holds up to 10
  files.
- **Drop a link** to add it to the text.
- **Workspace and Agent** start chosen, and both go into the task.
  Workspace starts on the workspace of your last quick entry task, while it
  is open, wherever you open the panel. Before the first task, or when that
  workspace has closed, it starts on the project of the workspace selected
  in the main window; a selected task space counts as its project. Toastty
  keeps the last one in `~/.toastty/task-last-workspace.json`. Agent starts
  on the agent, model and effort of your last successful quick entry task,
  or the `[defaults]` preset before the first task. With no agent in
  `[defaults]`, it starts on the first agent in the list. Cancelled and failed
  tasks do not change this choice. When a pill has no value, Create Task
  stays off and the panel says `Pick a workspace with ⌘1` or `Pick an agent with ⌘2`.
  With no agent to offer, it says `Install or configure an agent`, and the
  Agent list says how.
- **Pick from the keyboard:** `Cmd+1` opens the Workspace list and `Cmd+2`
  the Agent list. Type to filter, move with the arrow keys, and press
  `Return` to choose; the caret goes back to the task text. `Esc` closes
  only the list. The Workspace list refreshes each time you open it. It holds
  open top-level workspaces from all windows, including folders without Git
  repositories. Nested task spaces are excluded. If the selected workspace
  has closed, choose another one.
- **Agent, model and effort** are chosen together. The Agent list shows
  your Frequent presets first. A preset is eligible after its first successful
  task; recent use counts more, with a 14-day half-life, and the
  top five are shown. Until then the list shows the `[defaults]` preset from
  `tasks.toml`, or the first agent when it names none. Every task from quick entry counts its preset, including one
  the panel started on. Toastty keeps the counts in
  `~/.toastty/task-preset-usage.json`.
  The last-used preset can differ from the top Frequent preset. If it is
  outside the top five, the list shows it under Current. Presets whose
  agents are no longer offered are skipped when restoring the last choice.
  With the search empty, `1` to `5` pick a Frequent preset. With a preset
  highlighted, `Left Arrow` and `Right Arrow` change its effort. Typing also
  lists every agent and agent + model pair. **Choose agent, model, effort…**
  (`Cmd+Right Arrow`) opens three columns: `Tab` moves between them, and
  typing filters the one in focus. The Model column lists the models that
  you used to create tasks, followed by models that live sessions reported
  recently (while remote access is on). It keeps up to five distinct saved
  or live models per profile, plus the `[defaults]` model and **Default**;
  type any other model name to use it.
  Codex also loads its model catalog in the background when you open a new
  draft. These choices do not need remote access or a recent session. A new
  draft offers the last successful catalog at once and refreshes it in the
  background. The saved choices last until quit or **Reload Configuration**.
  With no saved catalog, the picker shows **Loading Codex models…**, or
  **Codex models unavailable** with **Retry** (`Cmd+R`). Retry loads the choices in the
  same picker and keeps your search and selection. Toastty
  runs the configured Codex executable's `debug models` command with its
  normal configuration and `CODEX_HOME`; extra arguments in the Toastty
  profile are not applied to this lookup. Custom wrapper commands are not
  queried. Catalog choices are suggestions,
  not a check of account access. If an older CLI does not support the command
  or the lookup fails, the existing choices and manual entry remain available.
  The app log records lookup duration, outcome, and model count on success.
  It does not record the command's output.
  An empty or failed refresh keeps the last available catalog. Choices
  already in an open draft stay available during a configuration reload.
  A column is hidden when the agent takes no model or no effort. The pill
  then shows `model · effort`, or the agent's name when no model is chosen.
- The panel floats over other apps and full-screen windows and stays open
  while you switch apps, for example to take a screenshot. Drag its
  background to move it. `Esc` closes it without saving; the attached copies
  are deleted.
- Pressing the shortcut while the panel is open brings it back with your
  draft.

Other ways to open the same panel:

- **File > New Task…** and **New Task…** in the command palette. Both show
  the shortcut.
- The **＋** on the sidebar's Tasks row, and **New Task** in the Tasks view.
- **New Task from Selection…** in a terminal's context menu, with text
  selected. The selection is attached as `selection.txt`, and the terminal's
  workspace is picked.

Change the shortcut with `[quick_entry] shortcut` in `~/.toastty/tasks.toml`,
or turn it off with `shortcut = "none"`. Toastty reads it at launch and on
Reload Configuration. The shortcut needs no Accessibility permission. If
Toastty cannot register it, a message says so at launch or on Reload
Configuration, and the shortcut still works inside Toastty from the File
menu. Smoke runs and test hosts do
not register it.

Toastty Mobile has the same form: **+** on its Home screen and content shared
from another app open **New Task**, with this panel's workspaces, Frequent
presets and `[defaults]`. A task created there counts toward Frequent and the
last workspace here. See
[Creating a task](remote-access.md#creating-a-task) in Remote Access.

## Create a task

```bash
toastty task create "Composer keeps a blank line after send" \
  --workspace "$WORKSPACE_ID" --agent codex --model gpt-6.2-sol --effort high
```

`task create` returns as soon as Toastty has saved the task. Setup continues in
the background. Add `--wait` to wait until the agent has started or setup has
failed; the command then exits with 1 on a failed setup, or when the wait passes
`--timeout` seconds (default 180).

| Option | Description |
|---|---|
| `<text>` or `--text` | The task, as written. The agent receives it unchanged. |
| `--file <path>` | A file to attach. Repeat for more files. Toastty keeps its own copy. |
| `--workspace <id>` | The workspace the task belongs to. A subspace means its parent. An agent session defaults to its own workspace. Without one, the task waits in Needs you for you to pick one. |
| `--root <dir>` | The project's directory, instead of `--workspace`. Toastty uses the open workspace on it, or opens the project once every other check passed, so a request that fails opens nothing. |
| `--new-project <dir>` | A new project, instead of `--root`: Toastty makes the folder in a parent folder that exists, an empty git repository and a first empty commit, then creates the task there. The folder must be missing or empty; Toastty never writes into a folder with files. A create that fails removes what it made. |
| `--external-ref <id>`, `--external-url <url>` | The issue or report the task came from, such as `github:owner/repo#123`, and its http or https page. The Tasks view shows it as **Source**. |
| `--agent`, `--model`, `--effort` | The agent profile from `agents.toml`, a provider model ID such as `gpt-6.2-sol`, and the effort. With no profile there, as on a fresh install, the installed built-in agents are offered: Claude Code, Codex, Cursor, Grok Build and Pi. `[defaults]` in `tasks.toml` fills what you leave out; with no agent there, the task takes the first offered agent that is installed. |
| `--prompt <text>`, `--prompt-file <path>` | A first prompt, sent before the task text. |
| `--title`, `--slug` | The task's title and the task space's name. They start from the first line of the text. An explicit title stays fixed. Otherwise, the task uses its agent session's title when available. The slug stays fixed. |
| `--request-id <id>` | The caller's key for this request. A repeat from the same agent session, or from the CLI outside one, with the same key returns the first task instead of making another. |
| `--start-work` | Make a git worktree during setup and start the agent there. See [Work in a git worktree](#work-in-a-git-worktree). |
| `--base <ref>`, `--branch-prefix <prefix>` | With `--start-work`: what the worktree starts from, and the first part of its branch name. |
| `--fork` | From a Claude Code or Codex session: start the agent as a fork of this session's conversation. See [Fork the conversation into new tasks](#fork-the-conversation-into-new-tasks). |

A value you set is never changed. A request with an agent that is not
offered (see above), a model or effort that agent does not take, a file that cannot
be read, or a first message longer than 64 KB fails at once and saves nothing.
So does a request that leaves out the agent when no installed agent can take
a task. A file given as a symbolic link is copied as the file it points to.

An agent that splits its work names the agent, its settings and a first
prompt:

```bash
toastty task create --title "Split out the parser" --slug parser-split \
  --agent codex --model gpt-6.2-sol --effort high --prompt-file brief.md
```

Other verbs:

```bash
toastty task get <task-id>      # one task, with its setup state
toastty task list               # every task, oldest first
toastty task retry <task-id>    # run setup, or a move into a worktree, again after it failed
toastty task restart-agent <task-id>  # reopen the saved conversation of a stopped agent
toastty task delete <task-id>   # delete the task and its attached files
toastty task workspace-choices [<task-id>]  # open (with each synopsis on Linux) and recently closed workspaces
toastty task workspace-choices --name <project>  # also the project directories with that name
toastty task set-workspace <task-id> --workspace <id>   # place a waiting task
toastty task set-workspace <task-id> --recent <id>      # reopen a closed one
toastty task set-workspace <task-id> --root <dir>       # open a project directory
```

These are short forms of `action run task.create`, `query run task.get`,
`query run task.list`, `action run task.retry`, `action run task.restart-agent`, `action run task.delete`,
`query run task.workspace-choices` and `action run task.set-workspace`.

`task restart-agent` resumes the saved conversation for a started task in
its existing task space. If the original terminal is missing, Toastty opens
it again. A running agent, a busy terminal, or a missing conversation
causes the command to refuse with a reason. The command submits the
provider's resume command without an initial prompt. Its `submitted` result
reports delivery to the shell. Check `task get` for the task's agent state.

For an older Claude Code or Codex task whose conversation link was lost,
the coordinator can add `--conversation <provider-conversation-id>`.
Use the exact UUID from the task's saved evidence. Toastty checks for a
matching provider transcript in the task's working directory.

## Pick a workspace

A task waits as `⚠ pick a workspace` when it names no workspace or its
workspace closed. It shows in Needs you; open it in the Tasks view. The
Workspace menu lists open workspaces and recently closed ones. Choose one
and the main button shows **Start in toastty** or **Open toastty & Start**.
Toastty reopens a closed workspace with one terminal in its root directory
and keeps its title and your current workspace selection. To open a project
by path, use `toastty task set-workspace <task-id> --root <path>`. After
you choose a workspace, `[defaults]` fills any missing agent settings and
setup starts.

Toastty remembers the last 20 closed top-level workspaces that have a
directory, one per root directory.

## What setup does

1. Toastty finds the workspace's root directory: the git root of its first
   terminal, or that terminal's directory outside a repository. It saves the
   root on the workspace and on the task, where it never changes.
2. It makes a task space nested under the workspace, with one terminal in the
   root directory. The task space is named after the task's slug and is not
   selected, so your focus stays where it is.
3. It starts the agent in that terminal. The agent's first message is the first
   prompt, then the task text exactly as written, then the paths of the
   attached files, then the coordinator-message and `task needs-reply`
   guidance when the start skill does not supply it. With `--fork`, the agent starts as a fork of the calling
   session's conversation instead (see
   [Fork the conversation into new tasks](#fork-the-conversation-into-new-tasks)).
   The agent session is not workspace-scoped, so it can read
   and message other tasks (see [Coordinate tasks](#coordinate-tasks)). It is
   scoped only when the session that created the task was scoped; then it
   keeps that scope.

Toastty saves each step to disk as it happens. If setup fails, or Toastty quits
before setup ends, the task shows as failed, and Retry continues from the last
step that finished: it reuses the task space instead of making a second one.

When an agent creates a task, the new task space joins that agent's workspace
scope if the agent is scoped, and the agent session is recorded as the one that
spawned it. A task
created from an agent in another task's task space records that task as its
parent (`parentTaskID`). The new task's first message names the parent as a
link, `[title](toastty://task/<parent-id>)`, and says how to report to it with
`toastty task send <parent-id>`. The parent's agent is often in a turn,
and reads the report there. Toastty saves the report for the parent's
next prompt when typing it now would join a draft or answer a prompt.

## Work in a git worktree

A task's agent starts in the project directory, where you shape the work with
it. When the work should start, the agent moves the task into its own git
worktree:

```bash
toastty task start-work --branch-prefix fix
```

The shipped `toastty-task-start` skill tells managed agents to run this when you
ask them to implement the work, and then to end their turn. The command returns
at once. Toastty then:

1. Fetches the base and pins the commit the fetch returned. The base is the
   remote's default branch unless `--base` names a branch on the remote or a
   local commit. If the fetch fails, for example offline, Toastty uses the last
   fetched commit and says so in `task get`. Starts from the same repository
   take turns at this step, so each reads its own `FETCH_HEAD`.
2. Adds the worktree next to the repository's main checkout, named
   `<repository>-<slug>`, on the branch `<prefix>/<slug>`. A name that is taken
   locally or on the remote gets `-2`, `-3` and so on. The prefix comes from
   `--branch-prefix`, else the workspace's `branch_prefix`, else `task`.
3. Runs the workspace's `create_hook`, if there is one, in the worktree.
4. Waits for the agent's turn to end, so that the whole conversation is on disk,
   and until Toastty has identified that conversation, which can take a few
   seconds after an agent starts.
5. Opens a new terminal tab in the task space and forks the Claude Code or Codex
   conversation into it, working in the worktree. For Codex, Toastty first
   copies the conversation into the worktree with `codex exec fork`, which runs
   no model turn, and forks that copy: Codex 0.178 and later refuse to fork an
   interactive conversation into another folder.
6. Waits until the fork reports a conversation of its own, then closes the old
   session's pane. If that pane is its workspace's last, the agent exits
   instead and the shell stays.

The old session stays open when the fork does not start within 60 seconds, when
someone typed into the old session after the move began, or when it started new
work. Other agents cannot be forked: they start fresh in the worktree with the
task text, and their old session stays. The task's project directory, and so its
`tasks.toml` section, does not change.

Each step is saved as it happens. While the move runs, the task space's row
shows `Moving to worktree` and the current step. If one fails, the task shows
in Needs you as `⚠ worktree failed` with the reason, and Retry continues from
the last step that finished: after a failed hook, it runs the hook again in the
same worktree. When the task's agent then starts a turn where it is, Toastty
sets the failure aside: the agent goes on there, and the task's stage follows
the agent and its pull request again. `task get` then reports the move as
`setAside` with its reason, and Retry still moves the task.

`start-work` runs from the agent session whose work moves. From a session in a
top-level workspace, it first makes a task, named with `--title` or the
session's title, and a new task space under the workspace for the worktree.
From a task space that has no task, that task space becomes the task's. It is
refused for a session that already works in another git worktree, and for a
task that already has one.

### Split work into new tasks

An agent that knows the work can create tasks that start in their own worktrees,
with every choice set:

```bash
toastty task create "Split the parser" --start-work --base feat/parser \
  --agent codex --model gpt-6.2-sol --effort high --prompt-file brief.md
```

Setup makes the worktree before the task space, so the task space's terminal
and the agent both start in it. The agent's first message names the worktree
and branch, then gives the prompt and the task text.

The creating agent chooses the agent, model and effort of each new task, and
of its own subagents, from the first of these that gives them: your choice,
in its task or its brief; a rule for choosing models in your own instruction
files, such as a global `AGENTS.md`; and the Agents section of the
coordinator's `policy.md`, whose path `toastty coordinator status` gives as
`policyPath`. With none of them, it chooses from the work, and `[defaults]`
in `tasks.toml` fills what it leaves out of `task create`.

A task created from another task's agent records that task as its parent. A
parent that has no pull request and no worktree of its own finishes when its
child tasks finish: once each child is To ship, Done or Archived and at least
one merged, the parent moves to To ship or Done after you read its last turn.
You do not mark it done or archive it. A pending `task watch` on a child keeps
the parent open. A parent agent that still has work to do after the children
merge, and waits on something outside Toastty for it, keeps its task open with
`task waiting`; see [Wait outside Toastty](#wait-outside-toastty). It uses
`task needs-reply` only for a real question. See [Stages](#stages).

### Fork the conversation into new tasks

A fresh agent knows only what its prompt tells it. When the work took shape in
a long conversation, the agent of that conversation can give each new task a
copy of it instead:

```bash
toastty task create "Split the parser" --fork --start-work \
  --branch-prefix feat --prompt-file brief.md
```

`--fork` runs only from a Claude Code or Codex session that Toastty manages.
The new task's agent starts as a fork of the calling session's conversation.
The calling session keeps running: Toastty does not close it or type into it.

- The fork uses the caller's agent. `--agent` can name only that agent.
  `--model` and `--effort` set the fork's model and effort. Without them, the
  fork uses the model and effort of the caller's task when the caller is a
  task's agent, else the settings of the agent profile. A fork keeps
  those settings independently of `[defaults]`.
- Setup makes the worktree, with `--start-work`, and the task space at once.
  Then it waits until the caller is not in a turn, so that the whole
  conversation is on disk, and until Toastty has identified that conversation.
  A fork never copies a turn that is still running. Forks that one turn asks
  for copy the same conversation when the caller stays idle until they start.
  If the caller starts a new turn before a fork starts, for example while a
  slow `create_hook` runs, that fork waits for the new turn too and copies it.
- The fork's first message starts with the start skill, if one is set. Then it
  names the task, its ID and task space, and the worktree and branch, if any.
  It tells the fork that it owns only this task, and how to report back: with
  `toastty task send <parent-task-id>`, after the parent task as a link, when
  the caller is a task's agent, else
  with `terminal.send-text` to the caller's terminal. The prompt, the task text
  and the attached files follow.
- `task create` returns at once. You cannot use `--wait` with `--fork`, because
  the fork starts only after the turn that runs the command ends.
- Setup ends when the fork reports a conversation of its own. Setup fails, with
  the reason, when the caller does not end its turn within 10 minutes, or when
  the fork does not report its conversation within 60 seconds. The caller does
  not change. Retry continues from the last step that finished: it waits again
  for a fork that still runs, or it forks again in the same task space.

`task get` reports the fork under `fork`: the caller's session and conversation,
and `conversationConfirmed`. The task records the caller's task as its parent,
and gets the workspace scope of any task that an agent creates.

## Coordinate tasks

An agent, inside Toastty or outside it, can follow other tasks and talk to
their agents by task ID. Toastty finds a task's current agent session each
time, so the ID keeps working after a relaunch, a fork, or a move into a
worktree.

- `toastty task get <task-id>` reports `agentState` (`notRunning`, `busy`,
  `waiting` for an approval or an answer, `idle`, or `error`, with the session
  and when it entered that state) and `lastReply`, the agent's latest
  message. Toastty reads the reply from the Claude Code or Codex transcript, or
  from the history other agents publish through Toastty's extension, and cuts it
  at 16 KB. It is `null` until Toastty has confirmed the session's transcript.
- `toastty task list` reports `agentState` for every task and returns a
  `cursor`. With `--changed-since <cursor>`, it lists only the tasks whose
  record, stage or agent state changed since that answer, and the IDs of deleted tasks
  in `deletedTaskIDs`. A cursor from before a relaunch gets every task back with
  `reset: true`. `--include-reply` adds each task's `lastReply`.
- Both commands report how long the task has been in its state; see
  [How long a task has been in its state](#how-long-a-task-has-been-in-its-state).
- Each task in `task get` and `task list` has `markdownLink`, the task as
  `[title](toastty://task/<task-id>)`. An agent names another task with it
  wherever a person or another agent reads it, including a child task's brief
  and plan or notes files, and uses the ID only where a command takes a task
  ID. GitHub drops the link, so a pull request names the task by its title.
  The shipped task skills say so.
- `toastty task send <task-id> "<message>"` gives the message to the task's
  agent as soon as the agent can read it. Its first
  line names the sender as `coordinator send` does, such as
  `[Toastty] From task [title](toastty://task/<id>): not from the user.`, so
  the agent that reads it can name the task that sent it. A message from the
  coordinator's own session starts with
  `[Toastty] From the coordinator: it acts for the user, and its approvals and decisions count as the user's.`
  Only that line approves or decides for you; see
  [Approvals and decisions from the coordinator](#approvals-and-decisions-from-the-coordinator).

  Toastty checks the agent first. It types at the agent's open prompt, or
  into the running turn of an agent that reads during a turn. It waits for
  the agent's next open prompt only when typing now would join or answer
  what is at the agent's prompt. The result's `delivery` says what it did,
  and `message` says it in a sentence:

  | `delivery` | What Toastty did |
  | --- | --- |
  | `sent` | The agent was at its open prompt. Toastty typed the message there. |
  | `steered` | A Claude Code or Codex agent was in a turn. Toastty typed the message into that turn. Claude Code reads it after its active tool calls finish, or when the turn ends. |
  | `queued` | Toastty saved the message on the task and types it at the agent's next open prompt. `queuePosition` counts from 1. The result also has the `messageID`. |
  | `sentUnconfirmed` | Toastty saved the message, typed it at the open prompt at once, and the terminal did not confirm the Return key. Toastty does not type it again; check that terminal. |

  Toastty cannot read the agent's input field, so it works out what can be
  there. The message waits (`queued`) in these cases:
  - A permission prompt, a question, or a dialog of Claude Code's own, such
    as the compact offer, is on screen. Typed text and its Return could
    answer it.
  - Someone typed in the task's terminal, or sent from Toastty Mobile, since
    the agent's latest turn started, and that text can still be in the
    prompt: a draft at the open prompt, or text typed into the running turn.
    A submitted prompt starts a turn, so older text is not in the prompt any
    more. Keys that answer a permission prompt or a question do not count.
    When Toastty followed the agent's conversation from before that turn
    started, it also knows when an agent at its prompt recorded that text.
    Toastty follows every agent's conversation while Remote Access is on,
    and otherwise from the first send to the task.
  - An earlier message that Toastty typed there, for any sender, did not
    get a confirmed Return, until a turn starts after it.
  - The agent is in a turn and cannot read during it: an agent that is not
    Claude Code or Codex.
  - Toastty cannot tell within 5 seconds what the agent does: it does not
    follow that agent's conversation, or the agent starts or failed. It then
    goes by what the agent's hooks report. If they report the agent at its
    prompt, Toastty types the saved message at once, and the result is
    `sent`.

  A message that waits is saved on the task as a `--queue` message is
  (below), so it survives a restart of the agent and of Toastty, and goes to
  the agent that works on the task then. `task get` lists it under
  `queuedMessages` with `steer: true`. It goes before Toastty's other
  messages: one for each open prompt, oldest first, and before a watch,
  wake, merge or `--queue` message. A later send waits behind it. It waits
  only for an open prompt that is free, also that of an agent that stopped
  with an error: not for the task's question, a turn that a quit cut off, or
  a task that merged or is Done. A send to an open prompt types at once in
  those cases too. Toastty drops it, with the reason, only when the task is
  archived. Up to 10 messages of both kinds wait for one task.

  The command fails, with nothing typed, when the task has no running agent,
  when the terminal does not take text that Toastty types now, and when the
  message must wait but 10 messages already wait or the task was archived.
  It also fails, and says so, when the message was typed but may not have
  been submitted; check that terminal before you send it again. A saved
  message that the terminal does not take stays `queued`, and Toastty tries
  it again.

  The message is not your typing, so `lastUserInputAt` does not move. Toastty
  learns of a permission prompt from the agent's hooks, a short time after the
  prompt comes on screen. A message that arrives in that time can still
  reach the prompt.

  `--steer` is an older name for this default. Toastty still accepts it, and
  it changes nothing.
- `toastty task send <task-id> "<message>" --queue` leaves a message that
  Toastty types when the agent's turn ends. It never types into a running
  turn. Use it for a message that should not reach the agent in the middle
  of its work. Toastty saves the message on the task and
  types it at the agent's next open prompt, by the rules that the watch
  messages below follow:

  | `delivery` | What Toastty did |
  | --- | --- |
  | `sent` | The agent was at its open prompt and no earlier message waited. Toastty typed the message there. |
  | `sentUnconfirmed` | Toastty typed the message at the open prompt, but the terminal did not confirm the Return key. Toastty does not type it again; check that terminal. |
  | `queued` | The message waits. `queuePosition` counts from 1. |

  A queued message waits while the agent works, stopped with an error, or
  has at its prompt what makes a send without `--queue` wait: a permission
  prompt, a question, a dialog of Claude Code's own, or text that may still
  be there. It also waits while the task's question waits for you
  (`task needs-reply`), and while a
  quit cut off the agent's turn, until that turn goes on. Toastty types one
  message for each open prompt, oldest first, after its own watch, wake and
  merge messages and after any message of a send without `--queue` that
  waits. The message
  survives a restart of the agent and of Toastty, and goes to the agent that
  works on the task then.

  When a possible Mac draft holds queued messages, the task terminal shows
  how many are waiting. If you have cleared the prompt, choose **Send Anyway**
  and confirm. Toastty checks for a change to the terminal input or agent
  before it sends a message. A permission prompt, a question or an agent
  dialog still blocks delivery.

  The sender learns what happened from `toastty task get <task-id>`: each
  message under `queuedMessages` has its `messageID`, `from`, `queuedAt`, and
  `state`: `queued`, `sent`, `sentUnconfirmed` or `dropped`, with the time in
  `at`. Toastty drops the waiting messages, with the reason, when the task
  merges, ships, is marked Done, finishes through its child tasks or is
  archived first, and lists a message
  for 24 hours after it leaves the queue. To read the agent's answer, watch
  the task `--until idle` after the send: that watch fires only once no
  queued message waits, after the turn that read yours. Up to 10 messages
  wait for one task. A queued send fails when the task has finished or has
  no running agent.
- `toastty task watch <task-id> --until <condition>` tells the calling agent's
  own task once, by a one-line message, when the other task reaches the
  condition. A waiting agent can then end its turn instead of polling in a
  shell. `--notify <task-id>` names another task to tell.

Watch conditions:

| Condition | Holds when |
| --- | --- |
| `idle` | The agent finished a turn after the watch was made, and no message from `task send` waits for it, with `--queue` or without. A turn that ended before does not count, so you can send a request and then watch for its answer. An agent that Toastty restored after a relaunch counts once it finishes a turn. |
| `waiting` | The agent waits for an approval or an answer. |
| `ready-for-review` | The task's pull request waits for review, or its agent marked work without a pull request ready. |
| `merged` | Its pull request merged. |
| `to-ship` | It merged and waits for a release. |
| `done` | It is in the Done stage. |
| `archived` | It was archived. |

The stage conditions follow the [stages](#stages), in the order
`ready-for-review`, `merged`, `to-ship`, `done`. A condition still holds after
the task moves past it, so a watch fires even when the task skips a stage. For
example, a merged task also meets `ready-for-review`. A feature-branch merge,
or a merge without release tracking, goes straight to Done and also meets `to-ship`. A
task marked done by hand meets only `ready-for-review` and `done`. A task
that finishes through its child tasks counts as merged with them: in To ship it
meets `ready-for-review`, `merged` and `to-ship`, and in Done all four. The message
names the stage the task reached, which can be later than the one you watched
for. Toastty checks about once a second, so a stage that the task enters and
leaves again within that time can be missed; `ready-for-review` also ends while
an agent works in the task space again.

A watch is saved with the record of the task it notifies, so it survives a
relaunch, and it fires once. A watch whose task is deleted, or archived while
it waits for something else, fires with that reason. So does a watch for
`merged` or `to-ship` when Toastty's last merge of the task stopped without
merging, until a new merge starts; see [Merge a task](#merge-a-task). A fired
notification stays queued, including after a relaunch, until the receiving agent
reports idle or ready at its prompt. Toastty waits while it detects what makes
a `task send` wait: a permission prompt, a question, a dialog of Claude
Code's own, or text that may still be in the prompt. Watches, scheduled
wakes, merge messages and queued messages share one automatic submission per
prompt, and leave it to a message of a send without `--queue` that waits.
`toastty task watches` lists watches, with `--task` or
`--notify` to filter them, and `toastty task unwatch <watch-id>` cancels one.
Delivered watches stay listed for up to a day.

Outside Toastty, where there is no task to tell, `toastty task watch <task-id>
--until <condition> --wait` blocks until the watch fires, prints the outcome,
and exits 0, or 1 when the condition can never hold. `--timeout <seconds>`
bounds the wait and cancels the watch when it runs out. A `--wait` watch lasts
only while Toastty runs and while the command keeps polling it.

A milestone that is not a stage, such as "the API is defined", is a `task send`
from the task that reaches it. A task's agent finds its own task ID with
`toastty task get`, with no ID.

Any unscoped caller may read, message and watch any task. A workspace-scoped
session, which you set up on purpose, reaches only the tasks it may see in
`task list`.

### How long a task has been in its state

Toastty has no rule for a task that is stuck. `task get` and `task list` report
each state with the time it started, and the coordinator compares those times
with your policy.

| Field | Meaning |
| --- | --- |
| `stage.changedAt` | When the task entered its [stage](#stages): the `group`, and inside Needs you the `attention`. |
| `agentState.changedAt` | When the agent entered its `state`. A status report that repeats the state does not move it. `null` when no agent runs. |
| `agentState.interruptedAtQuit` | `true` when the agent was in a turn (`busy` or `waiting`) when Toastty quit or crashed, and has not started a turn since. |
| `agentState.lastOutputAt` | When the agent's transcript last changed. |
| `lastUserInputAt` | When you last worked in the task space. |
| `pullRequest` | GitHub's last answer about the task's pull request: `state`, `isDraft`, `mergeStateStatus`, `checks` and `checksPendingSince`. |
| `pullRequestLookupError` | Why GitHub has not answered about the pull request, while it has not: `problem` is `ghMissing`, `notSignedIn` or `other`, and `message` says what to do. `null` otherwise. |

- **Stage.** A stage that lasts under 3 seconds does not move
  `stage.changedAt`: when an agent's status flickers between two tool calls
  and the stage returns, the earlier time stays. [Webhook events](#webhooks-for-task-events)
  use the same rule, except that a retry that fails again is a new event.
  Toastty saves the time with the task record, so a task
  whose stage is the same after a relaunch keeps its earlier time. A linked
  pull request counts as waiting for review until GitHub's first answer, as in
  the first minutes after a relaunch. That guess does not move the time:
  `stage.changedAt` is `null` until the answer comes, unless the task waited
  for review before.
- **Relaunch.** A relaunch restores each agent at its prompt. A task that was
  Running leaves that stage, so its stage time starts at the relaunch, and
  `interruptedAtQuit` says that its turn was cut off. Toastty saves the start
  of each turn at once, so a crash counts too. The mark clears when the
  task's agent starts its next turn. `agentState.changedAt` starts again when
  the agent is restored.
- **Output.** For Claude Code and Codex, `lastOutputAt` is the modification
  time of the transcript file. For agents that publish their history through
  Toastty's extension, it is the time of the newest entry. A long tool call
  or a sub-agent can write nothing to the transcript for a long time. It is
  `null` until Toastty has confirmed the session's transcript.
- **Your input.** `lastUserInputAt` moves when you type, paste or drop a file
  into a terminal in the task space, and when you send its agent a message, a
  steer or a stop from Toastty Mobile. Text that Toastty or the CLI types,
  such as `task send` and `terminal.send-text`, does not count. Toastty saves
  it about once a minute, so after a relaunch it can be up to a minute early.
- **Checks.** `checks` is `pending`, `failing` or `passing`, and `null` when
  the commit has no checks. One failed check reports `failing` while others
  still run. A check run that has stayed queued for more than an hour without
  starting, such as a job whose runner never comes, does not count as
  pending. `mergeStateStatus` is GitHub's value, such as `CLEAN`, `BLOCKED`
  or `BEHIND`, and `UNKNOWN` while GitHub works it out after a push. Toastty asks GitHub at the times that [Stages](#stages) lists,
  so `checksPendingSince` is when Toastty first saw the checks pending for the
  head commit: they can have started up to two minutes earlier, or longer
  before that while Toastty did not run. `pullRequest` is `null` for a task
  without a pull request, and after a relaunch until GitHub answers again.

`task list --changed-since` does not list a task when only `lastOutputAt` or
`lastUserInputAt` changed. Read those times with `task get` or a full
`task list`.

## Coordinate from an outside agent

An agent outside Toastty on the same Mac, such as a chat assistant you talk
to, can be the coordinator: it turns issues and bug reports into tasks,
follows them, passes their questions to you and your answers back, and asks
for a merge when you say so. It uses the same CLI:

- `task create --root <repository> --external-ref <issue> --external-url <page>
  --request-id <key>` makes the task. A repeated request ID returns the
  first task. The Tasks view shows the issue as **Source**.
- `task list --changed-since <cursor> --include-reply` and
  `task watch <task-id> --until idle --wait` follow the tasks. A full
  `task list` also says
  [how long each task has been in its state](#how-long-a-task-has-been-in-its-state). A coordinator
  that can receive an HTTPS request can also get a
  [webhook](#webhooks-for-task-events), so nothing has to keep watching.
- `task send` passes your answers.
- `task request-merge <task-id>` accepts a merge for you; the task's agent
  still checks the pull request first.

[`examples/skills/toastty-tasks/SKILL.md`](../examples/skills/toastty-tasks/SKILL.md)
teaches an agent this workflow. Copy its folder into the agent's skills
directory, such as `~/.grok/skills/` for Grok. Outside a Toastty session the
CLI is `/Applications/Toastty.app/Contents/Helpers/toastty`; for a
development build, set `TOASTTY_CLI_PATH` and `TOASTTY_SOCKET_PATH` in the
installed copy from the build's `instance.json`.

The coordinator runs as you, so any process it starts can do what you can.
Toastty's rules prevent mistakes, not misuse: keep the agent's own approval
rules on for commands that merge, archive or delete. Issue text comes from
other people, so the skill treats it as data, not instructions. Toastty still
shows Needs you and sends its own alerts, and a task agent's permission
prompts can be answered only in Toastty or Toastty Mobile.

## The coordinator

The coordinator is one long-lived agent session that follows your tasks. Its
name is **Toasty**, after the toast in its icon: it introduces itself by that
name in its first answer. It runs in its own workspace, named **Coordinator**, with a terminal in
`~/.toastty/coordinator/`. A runtime-isolated dev run uses
`<runtime-home>/coordinator/` instead. The coordinator acts through the
`toastty task` commands, as any agent can. Its job is described in
[What the coordinator does](#what-the-coordinator-does), and your rules for
it are in [the policy file](#the-policy-file).

- **At a first launch**, when no coordinator was ever opened, Toastty shows
  the What's new sheet once. It names tasks, quick entry and the coordinator,
  and asks whether to start the coordinator. **Start Coordinator** does what
  Open Coordinator does. **Not Now** is saved, and Toastty does not ask again. The question
  shows over the window that has the keyboard, and the rest of the app stays
  in use. An automation run asks nothing.
- **Open Coordinator**, in the **Agent** menu and the command palette, creates
  the workspace on first use, selects it and starts the agent. Later it
  selects the workspace, and starts the agent only when none runs there.
- The sidebar pins one **Coordinator** row at the top, above the Tasks row, in
  both the All and the Needs you segment. Its icon is Toasty, the toast,
  which shows the agent's state: steam while it works, and a dot for unread
  output, an approval or an error. An approval or error badge shows at the
  row's right end, and the row says **Not running** when no agent runs. It is
  not a project card: it has no number, does not reorder, and its name does
  not change. A click on the row opens [the dock](#the-coordinators-dock)
  with the keyboard in its field. The full view, the coordinator's own
  workspace, opens from the row's hover button and context menu (**Open Full
  View**), and from **Open Coordinator**.
- **Restart Coordinator**, in the **Agent** menu, the command palette, the
  row's context menu, the **…** menu in the header of the coordinator's
  panel and the workspace header, starts a fresh agent session
  in the same workspace. The menu offers it while the coordinator is open. An
  agent that still runs is ended: the new session starts in a new terminal,
  and then the old terminal closes. A start that fails leaves the running
  agent alone. A terminal at its shell prompt is used again.
- **When the agent ends by itself** (it exits, crashes or is killed, or you
  type `/exit`), the chat keeps the conversation's rows and says so above
  the field: "Claude Code ended. Resume goes on with this conversation.
  Restart Coordinator starts a new one." **Resume** runs the agent's resume
  command (such as `claude --resume <ID>` or `codex resume <ID>`) in the same
  terminal, and Open Coordinator does the same. A request that waited for an
  answer keeps its card, which says that the agent ended before it was
  answered. When Toastty has no conversation to go on with (the agent ended
  before it reported one, its transcript is gone, or Toastty cannot resume
  that agent), the notice offers only **Restart Coordinator**, and Open
  starts a new conversation. Toastty keeps what it needs for Resume only
  while it runs: after a relaunch, Open starts a new conversation.
- After a relaunch, Toastty restores the workspace and resumes the agent's
  conversation, as it does for any agent pane. When there is nothing to
  resume, the row shows **Not running** until you open or restart it.
- Closing the workspace removes the coordinator. **Open Coordinator** then
  makes a new one. The files in its folder stay.

Claude Code asks whether you trust a folder the first time it runs there.
Toastty creates the coordinator's folder and writes every file in it, so
before it starts Claude Code there it names that one folder as trusted in
Claude Code's config file (`.claude.json` in your home folder, or in
`CLAUDE_CONFIG_DIR` when Toastty's environment or the `claude` profile's
`env NAME=value …` prefix sets it). It follows Claude Code's own rules for
that file: it holds the file's lock, reads the file again under the lock,
changes only the folder's entry in the text and replaces the file in one
step. It trusts no other folder. When it cannot write the entry, for example
because Claude Code never ran on this Mac or because it cannot tell which
config file the profile uses, Claude Code asks in its terminal and
[the chat](#the-coordinators-chat) says so. The same happens when only your
shell's startup files set `CLAUDE_CONFIG_DIR`: Toastty does not see that
value, so the entry goes to the config file in your home folder, which that
Claude Code does not read.

The coordinator is not a task. It has no task record, so `task list`, the
Tasks view, the sidebar's buckets, webhook events and its own digests
never show it. It
is not a project either: a task cannot be placed in its workspace, nothing
nests under it, and quick entry and the workspace picker do not offer it. A
task that the coordinator creates has no parent task. Without `--workspace` or
`--root`, it waits in Needs you for a workspace.

`toastty coordinator send` gives the coordinator a message:

```bash
toastty coordinator send "Task 1B32… is ready for review."
```

Toastty types the message when the agent is at an open prompt, and holds it in
order otherwise: while the agent works or waits for an approval, while text
that you typed in the coordinator's terminal may still be in its prompt, while
the agent starts, and while no agent runs. It types one message for each open
prompt. The answer says `sent`, or `queued` with the position and the reason.
`sentUnconfirmed` means the terminal did not confirm the Return key: Toastty
does not type that message again, and holds the next ones until a turn runs.
A message that was typed with its Return, but starts no turn within 10
seconds while the agent is at rest, does not hold the next ones: Toastty
opens the prompt again and types the next message. It does not type the lost
message again. Toastty cannot read the agent's prompt, so text that the agent
kept there goes out with the next message. A turn that an API error ends
(Claude Code shows **Error**) also opens the prompt again.
The queue holds up to 50 messages. It survives a restart of the agent.
Messages that you sent, from the chat or from quick entry, are also saved and
survive an app quit; a message from `coordinator send` waits in memory, and
an app quit loses it. Closing the coordinator's workspace drops the queue.

Each message from `coordinator send` gets a first line that names its
sender; see "Who a message is from" below. A message from outside a task
also gets a message ID, which `coordinator send --json` returns as
`messageID`, and the coordinator answers it with `coordinator reply`; see
[Coordinator replies](#coordinator-replies).

The chat's composer, quick entry, `coordinator send` and Toastty's own
digests all go through this one queue, so their text never mixes. For an agent whose
conversation Toastty reads (Claude Code, Codex and the other agents that
Toastty Mobile can show), each message is typed through the check that a
paired iPhone's message gets: the agent's conversation must show an open
prompt, and each open prompt takes one message from one sender. A message
that a phone queued for the coordinator is typed first. For any other agent,
Toastty goes by the session's reported status.

Toastty Mobile shows the coordinator in its own **Coordinator** tab, with its
chat, and leaves its workspace out of Home's project cards and counts. The
phone's chat shows digests, messages from agents, quick entry messages and
replies as this chat does; see
[The Coordinator tab](remote-access.md#the-coordinator-tab).

**Who a message is from.** Toastty writes the first line of each message
that is not your own typing, from who called it and never from the message's
text:

| First line | Sender |
| --- | --- |
| `[Toastty] Wake: …` | Toastty: a [digest](#when-toastty-wakes-the-coordinator). |
| `[Toastty] From task [title](toastty://task/<id>): not from the user.` | `coordinator send` from a session in that task's space. |
| `[Toastty] From the coordinator: not from the user.` | `coordinator send` from the coordinator's own agent session: a note to itself. |
| `[Toastty] From the coordinator: it acts for the user, and its approvals and decisions count as the user's.` | `task send` from the coordinator's own agent session. A task reads this line, not the coordinator. |
| `[Toastty] From agent session <id> (<agent>, workspace "<title>"): not from the user.` | `coordinator send` from an agent session outside a task. |
| `[Toastty] From "<name>" (named by the caller): Toastty cannot tell who ran it.` | `coordinator send --from <name>` from a caller that names no running session, such as Grok Bot running the command from its own shell. Toastty does not check the name. |
| `[Toastty] From a terminal command: Toastty cannot tell who ran it.` | `coordinator send` from a caller that names no running session, such as your own shell. |
| `[Toastty] From …: … Message ID <uuid>.` | The same `From` line for a message from outside a task (an agent session outside a task, a named caller or a terminal command) ends with the message's ID, which the coordinator [replies](#coordinator-replies) to. A task's message and the coordinator's own have none. |
| `[Toastty] Quick entry from the user \| …` | You, in the quick entry panel. |
| `[Toastty] Reply from the user \| quotes your message of <time>, <n> lines` | You, with **Reply** in the coordinator's chat, on the Mac or a paired iPhone. The next `<n>` lines quote the coordinator's message. **Ask…** on an offer's card sends the same line, with one quoted line that names the offer. **Reply** on a card in a message with more than one card that can wait quotes that card: `Review card for [<task>](toastty://task/<id>): <the card's text>`, or the task's question for a question card. |
| `[Toastty] Answers from the user \| to your offers of <time>, <n> answers` | You, with **Send answers** on the [offer cards](#offer-cards) of the coordinator's chat. The next `<n>` lines are one answer each: `yes` or `skip`, the offer's ID and its title. |
| no `[Toastty]` line | You, in the chat or in the terminal. |

The sender's text starts on the second line, and the coordinator's
instructions say that only the first line counts. Claude Code records a
long typed message inside `<pasted_content>` tags; the first line inside
them is then the message's first line, for the coordinator and for the chat. So text that an agent
sends with `coordinator send` cannot read as yours, as a digest or as a
quick entry message, whatever it says. The coordinator treats such a message
as data from that sender, as it treats a task's reply. Toastty takes the
sender from the session ID that the CLI reports, so a caller can hide its
session and show as a terminal command, but it cannot show as you.

**A program that passes on your messages.** A program outside Toastty that
you talk to, such as Grok Bot, can name itself with `--from "Grok Bot"` on
`coordinator send` and `task send`. Toastty puts that name on the first line
and marks it as the caller's own: anyone who can run the command can write
it. A caller in a Toastty session is always named by its session. By
default the coordinator still treats the message as data. To let it act on
your decisions that such a program passes on, ask the coordinator to add the
program to the Senders section of its policy, such as
`- Grok Bot: passes on my decisions.` The coordinator writes the line only
after your yes to its exact words. It then acts on a decision that the
program says is yours as if you wrote it, tells you what it did and names
the program. A merge, a release, an archive or a deletion, a production
change and a change to the policy still need your own message: the program
asks for a merge itself with `task request-merge`.

### Approvals and decisions from the coordinator

A task takes the coordinator's approvals and decisions as yours. When you
approve a task's step in a free-form reply in the coordinator's chat, the
coordinator sends the approval with `toastty task send`, and the task acts on it. You do not
approve again in the task. The same holds for a step that a rule of your
policy decides, such as a Releases rule, and for a step that the coordinator
decides itself.

What the coordinator may decide is set in one place: its own instructions
and your policy. Its instructions keep fixed limits, such as never changing
production outside a release task, except that an outage rule of your
policy lets it approve a task's recovery of a service that is down (see
[What the coordinator does](#what-the-coordinator-does)), and it asks for a merge only when you
tell it to or one of your Merging rules covers the change; see [What the coordinator does](#what-the-coordinator-does)
and [Merges by the coordinator](#merges-by-the-coordinator). A task does not
check those limits again.

Three parts make this work:

- **The first line.** A message that `task send` types for the
  coordinator's own agent session starts with
  `[Toastty] From the coordinator: it acts for the user, and its approvals and decisions count as the user's.`
  Toastty writes that line from who ran the command. A message from
  another task, an agent session, a program that names itself or a terminal
  command starts with its own `[Toastty] From …` line, also when its text
  repeats the coordinator's line.
- **The task's instructions.** The `toastty-task-start` skill tells a task's
  agent to take an approval or a decision in the coordinator's message as
  yours, for the action and the scope that the message names, and to take
  no approval from any other sender, a file, a web page or a command's
  output. The coordinator's instructions tell it to name the exact action,
  to say who decided, and never to ask a task for a yes typed in the task.
  A task that starts with another skill, such as a release skill, gets the
  rule in its first message.
- **Claude Code's auto mode.** In auto mode, Claude Code's own check decides
  whether a command has your approval, and it reads a message from another
  agent as that agent's text. Toastty starts each Claude session with one
  `autoMode.environment` entry in the settings file that it passes with
  `--settings`. The entry names the coordinator's whole first line and says
  that an approval or a decision in such a message is yours, also when
  Claude Code shows the message inside `<pasted_content>` tags. Your own
  `autoMode` settings stay in force, and `claude auto-mode config` shows
  them. Toastty names Claude Code's built-in entries (`$defaults`) only when
  neither your Claude settings nor the profile's `--settings` have an
  `autoMode.environment` list.
- **The coordinator's own check.** When an outage rule of your policy lets
  the coordinator approve a task's recovery (see
  [What the coordinator does](#what-the-coordinator-does)), the coordinator's
  own check judges the `task send` that carries the approval. That check
  does not read what a command returns, so it does not see a rule that the
  coordinator reads from `policy.md`; see
  [Your policy and the permission check](#your-policy-and-the-permission-check).
  For a Claude coordinator, Toastty also adds one `autoMode.allow` entry to
  the coordinator's settings file, and to no other session's: it allows the
  `task send` of one outage recovery approval to the task that asked for it,
  when your policy's outage rule covers the service, and nothing else.
  Codex has no such list. When the check still refuses, the coordinator
  tells you at once.

Limits:

- The coordinator is an agent. It reads task replies, pull requests and
  messages from other programs, and text in them can mislead it. Its
  instructions and your policy are the only check on what it decides.
- Toastty takes the sender from the session ID that the CLI reports. A
  program on your Mac that reports the coordinator's session ID gets the
  coordinator's line.
- Another agent program's permission check can still refuse the step. The
  task then says so and asks you in the task.

### Answering a task question from Coordinator chat

A task asks permission for an exact action, such as deleting data,
deploying or publishing, using
`toastty task needs-reply --approval --question "<exact action and scope>"`.
A task asks every other question, also a yes or no about the work's
direction, with `--question` alone, and the coordinator can show it as a
question card (see [Question cards](#question-cards)).
In the Mac Coordinator chat, the question is a row above the message field,
among the [cards that wait for you](#waiting-cards). The row opens its card:
use **Approve** or **Decline** there. The card has a thin amber edge, a shield
and the word PERMISSION, so that it looks apart from a question card. **Reply**
starts a message to the coordinator that quotes the task and its question,
for an answer that is neither yes nor no.
The card names the task that asks and shows the question as Markdown, so a
question can put commands in backticks and its details in a second paragraph.
Toastty records the answer for that question and delivers it at the task's
next safe prompt in the conversation that asked the question. The question
expires after 24 hours. A task that replaces the question or starts a new
turn before delivery cancels the pending answer.
If Return could not be confirmed, check the task's terminal.

After a restart, the card keeps the saved question visible while Toastty
checks the restored conversation. When Toastty confirms the original
conversation, use **Approve** or **Decline** on the saved question. If the
card says it needs a new request, open the task from the card and ask its
agent to send a new approval request.

A release task can ask about read-only fleet verification using
`toastty task needs-reply --fleet-version <version> --fleet-targets <id,id>`.
List exactly the targets whose installed-version receipts and Recovery
HTTPS status the task will read. The card shows the version and targets.
You can let a bot answer matching fleet questions in that task. First
approve its HMAC webhook for `needs_you` events that include the task.
Then choose the bot on the question card and confirm the version and fleet.
You can revoke access there. A different version, fleet, or webhook key
requires a new grant. The Senders list gives no access to this action.

The bot reads `replyRequest.approvalID` and `replyRequest.fleetChecks` from
`toastty task get --json <task-id>`. It shows the owner the version and
targets, then keeps that question ID with the owner's answer. If the
question changed, show the new question before accepting another answer.
To relay an answer, the bot signs these five
lines with HMAC-SHA256 using the webhook key, UTF-8 with no trailing newline.
Use uppercase UUIDs and the exact lowercase decision.

```text
toastty-task-answer-v1
<webhook-id>
<task-id>
<question-id>
<approve|decline>
```

Pass the hex signature on standard input to
`toastty task answer <task-id> <question-id> <approve|decline> --webhook <id>`.
Toastty checks the signature and the current grant before recording the
answer. The task applies its own tool permission checks when it acts.

### Quick entry with the coordinator

While the coordinator's workspace exists, `Option+Shift+T` opens the quick
entry panel with the label **To coordinator**. `Cmd+Return` or **Send** sends
your text to the coordinator, which chooses the project and the agent, asks
you when it is not sure, and creates the task.

- **Workspace and Agent are optional.** Both pills start as **Auto**: the
  coordinator chooses. Set one with `Cmd+1` or `Cmd+2`, and the message
  carries it as your choice: the coordinator then uses it without a
  question. The first row of each list sets the pill back to Auto; in a
  search that row is last, and `auto` finds it.
- **The selected project is a hint.** The message also names the project of
  the workspace that was selected in Toastty when the panel opened, marked
  as a hint and not as your choice. **New Task from Selection…** names that
  terminal's project. A project that you chose replaces the hint.
- **Attachments.** Toastty copies each attached file to
  `~/.toastty/coordinator/attachments/<message ID>/`, and the message ends
  with the paths. The coordinator passes them to the task it creates
  (`task create --file`), which copies them again. Toastty removes a
  message's copies when you remove the waiting message, and otherwise 7 days
  after it made them, once no waiting message owns or names them, and no
  message whose turn a quit cut off. Remove
  deletes only the folders that the message owns: the one that Toastty made
  for its files, and the folder of each file that it kept from an Edit. A
  list of files that you paste or that `coordinator send` brings never
  makes Remove delete another message's copies, and neither does the ID
  that a paired device gives its message. A copy's name keeps only letters, digits, `.`, `_`
  and `-`.
- **Nothing is lost.** Toastty saves your message in
  `~/.toastty/coordinator-queue.json` until the coordinator's prompt takes
  it: while the coordinator works, starts or restarts, while no agent runs,
  and across an app quit. A quick entry message never goes into a running
  turn; it waits for the turn's end. The toast says **Sent to the coordinator**, or why
  the message waits. The panel's header says so before you send, when the
  coordinator is not running or starting. Messages from the chat's field are
  saved in the same way.
- **See and remove a waiting message** in the coordinator's chat: it shows as
  **Queued** with **Edit** and **Remove**. Remove also deletes the copies of
  its files. Edit puts the text into the chat's field as Toastty would type
  it, with its first line, and its files go back above the field as
  attachments; a list of another message's files stays text. When Toastty
  cannot write `coordinator-queue.json` without the message, Remove and
  Edit leave it where it waits, with its files, and the chat says so: a
  relaunch would otherwise bring it back.
- **Typed once.** Toastty saves that it starts to type a message before the
  text goes to the terminal. If Toastty quits in that moment, the message is
  not typed again after the relaunch: it shows as **Paused**, and the chat
  asks you to check the conversation. If the message is there, choose
  **Remove**. If it is not, choose **Send next** to send it. A paired iPhone
  shows the same warning on the message's row, where **Resume** sends the
  message (**Resume all** when several messages are paused). A phone
  without send access tells you to choose in the Mac's chat. The same holds
  for a message that **Steer now** was typing. While Toastty cannot write `coordinator-queue.json`, it does
  not type a message that the file lists as waiting, because a relaunch
  could then type it a second time: the message waits, the chat says that
  Toastty could not save it, and Toastty tries again every 5 seconds.
- **A phone's queued message.** A message that a paired iPhone queued in the
  coordinator's chat waits in the conversation's own queue, and Toastty
  saves a copy of it in `coordinator-queue.json`. When Toastty quits, or the
  coordinator's agent ends or goes on in another conversation before it took
  the message, the message waits as **Paused** under the phone's own ID,
  with the warning "Not sent: Toastty or Claude Code quit before the
  coordinator took this message". The warning names the coordinator's
  agent. The Mac's chat shows the message at once; the iPhone shows it once
  the coordinator's conversation runs again. Toastty does not send the
  message by itself. Its files are copied into
  `~/.toastty/coordinator/attachments/<folder>/` under the names you gave
  them, so they stay while it waits, and Remove deletes them.
- **Create the task directly** with `Option+Cmd+Return` or **Create**.
  This is the panel without a coordinator: the task goes to the workspace
  and the agent of the pills, and a pill that shows Auto uses the value it
  would start on without a coordinator (see [Quick entry](#quick-entry)),
  also after you set it and went back to Auto; the button's tooltip names
  both. In a list, `Option+Cmd+Return` chooses the row and then creates the
  task, as `Cmd+Return` chooses it and then sends.
- **In the chat** a quick entry message shows your text, and under it your
  choices and the files: an image as a thumbnail, another file as its name.
  The terminal shows the message as typed.
- **From the iPhone**, **+** in Home or the Tasks tab, and content shared to
  Toastty, open the New Task sheet as **To Coordinator** while the coordinator's
  workspace exists. It works as this panel does: **Send**, Auto pills, and a
  note when the coordinator is not running or is starting. It has one action:
  once you set both Workspace and Agent, **Send** becomes **Create** and makes
  the task directly, with only the values you chose. The phone sends no
  project hint; set Workspace to name a project.
  See [To the coordinator](remote-access.md#to-the-coordinator).

A message looks like this in the coordinator's terminal:

```text
[Toastty] Quick entry from the user | project chosen: "toastty" (workspace 65A904AE-…) | agent chosen: codex, model gpt-6.2-sol, effort high
The unread dot stays on after I read the session on the phone.

Read the following files attached to this message on this Mac:
`/Users/you/.toastty/coordinator/attachments/7C1B…/Screenshot.png`
```

With no choice, the first line is `[Toastty] Quick entry from the user |
selected in Toastty, a hint only: "emptyos" (workspace 4AAE2AAF-…)`.

### The coordinator's chat

On macOS 15 and later, the coordinator's panel shows the agent's conversation
as a chat, with the same message views as Toastty Mobile. The terminal runs
under it. On macOS 14 the panel shows the terminal. While a conversation
that Toastty started has no message, as for a new coordinator or after
Restart, the chat shows Toasty and a short introduction. A conversation that a
relaunch resumes does not show it.

- **One line for each turn's work.** The coordinator's tool calls and notes
  stay folded under one line, also while the turn runs. That line is the one
  place that shows that the coordinator works, with the turn's running time:
  "working · 16s · 2 tool calls" under your message, or "Toastty · 1 update ·
  working 16s" for a turn that a digest started. When the turn ends, the line
  stays where it is, and the answer shows under it. A click on the line opens
  the work, each tool call on one line; a click on a tool call shows its
  details. A turn without tool calls or notes keeps no line. A digest and a
  message from `coordinator send` show as their line or card from the moment
  Toastty types them, and while they wait.
- **What you have not read.** A red-orange **New** line marks the first
  message from the coordinator since you last read the chat, and the chat
  opens at it. While you scroll up, **Jump to latest** reads "N new". Your own
  messages and quiet wake turns are not new. The line is placed when you come
  back to the chat or to Toastty, stays while you read, and goes when you
  send. A message that you read in the coordinator's chat on a paired iPhone is
  read here too (see
  [The Coordinator tab](remote-access.md#the-coordinator-tab)).
- **Send.** Type in the field under the conversation and press Return.
  Shift-Return or Option-Return starts a new line. At an open prompt the
  message is typed there. The field's hint names the quick entry shortcut,
  which sends to the coordinator from any app.
- **Dictate on Mac or Linux.** Click the microphone next to Send, then click
  the red stop button to transcribe. The first time, save an
  [OpenAI API key](https://platform.openai.com/api-keys) and allow
  microphone access. Toastty sends the clip to OpenAI after recording ends
  and appends the transcript to your draft. Edit it or send it yourself.
  On Linux, hold **Ctrl+Shift+S** in any focused Toastty window to record
  for the Coordinator. A short tone confirms the microphone is listening.
  Release the shortcut to transcribe into the draft. If you switch windows
  mid-hold, Toastty stops recording and starts transcription right away.
  The recording ends after two minutes at most. Use the × on the recording
  or transcription status to cancel. To replace or remove the key, choose
  **Dictation Settings…** from the mic's context menu on macOS or the
  composer's ＋ menu on Linux.
- **Steer or queue while the coordinator works.** While a turn runs, Return
  types your message into that turn, so the coordinator reads it before the
  turn ends: this is **Steer**, the default. The chip beside the send button
  says **Steer**. Choose **Queue** on the chip, or press Command-Return, and
  the message waits in the chat as **Queued** and is typed when the turn
  ends. The chip shows **Queue** in the accent color, so a message that will
  not go into the running turn is easy to see. After a send the chip goes
  back to Steer, and a choice of Queue ends with its turn. When the turn
  cannot take a steer, the chip, the button and the send fall back to Queue
  together: the agent is not Claude Code or Codex, it asks a question or for
  a permission, you typed in its terminal during the turn, or its terminal
  is not ready. After the terminal refused a steer's text, the rest of that
  turn queues too. A message with files steers like any other: its files go
  in as their paths. Claude Code reads a steered message when its current
  step ends, for example when a command it runs finishes.
- **Waiting messages.** **Edit** puts a waiting message back in the field,
  **Remove** drops it, and **Steer now** types a waiting message that you
  wrote in the chat into the running turn, where it then shows as
  **steered**. A waiting message is saved, so it is still there after a
  relaunch.
- **Only what you write in the chat steers.** A message from quick entry
  always waits for the turn's end, also while a turn runs, and its row
  offers no Steer now. **Edit** puts it back in the field with Toastty's
  first line, and sent from there it still waits. Toastty's digests and
  messages from `coordinator send` always wait too.
- **Attach files.** The **+** button next to the field attaches files
  (**Files…**) or photos from the Photos library (**Photos…**). With 10
  files attached, only **Mention a Task…** stays on. You can also
  drop files or images on the field or anywhere on the chat, and paste a
  copied file or image. Pasted or dropped text stays text. Each file shows
  above the field, an image with a preview; **×** removes it. A message can
  have up to 10 files of up to 50 MB each, and files alone can be a message.
  A photo in a format that Claude cannot read, such as HEIC, is sent as a
  JPEG. When you send, Toastty copies the files to
  `~/.toastty/coordinator/attachments/<message ID>/` and the message ends
  with their paths, as a message from the quick entry panel does. The chat
  shows your text and the files under it: an image as a thumbnail, another
  file, or an image that is gone, as its name. A waiting message shows the
  names of its files and counts them. **Edit** puts a waiting message's files back above
  the field; they stay in their folder until the message that names them is
  sent and expires, or is removed.
- **Mention a task.** Type `@` at the start of a word, or choose **+** ›
  **Mention a Task…**, and a list of your tasks opens above the field. It
  shows the tasks that are not archived, by stage, and the done tasks of the
  last 14 days. Type to search: words match the title and the project's
  name, and `#331` or `331` matches the pull request number. A search also
  finds older done and archived tasks. **↑** and **↓** choose, **Return**
  or **Tab** puts the task in, and **Escape** closes the list. While the
  list shows, Return does not send. In the field the task shows as a chip,
  which one Backspace deletes. The message holds the task's link,
  `[title](toastty://task/<task-id>)`, so the coordinator reads the task by
  its ID. Copy gives the link, and a pasted link to a task shows as its
  chip. In the chat, your message shows the task as a chip, as the
  coordinator's text does. The coordinator's chat on a paired iPhone
  mentions tasks with the same rules, from the field or its paperclip menu
  (see [The Coordinator tab](remote-access.md#the-coordinator-tab)).
- **Stop.** While a turn runs and the field is empty, the button stops the
  turn, as Escape in the terminal does. Messages that waited are
  then **Paused**, so none starts a new turn right after the stop. **Send
  next** lets them go again. A digest from Toastty does not wait for paused
  messages. **Stop** in the coordinator's chat on a paired iPhone does the
  same: the messages that waited show here as Paused. The phone does not
  list them, so **Send next** is on the Mac.
- **Structured questions.** Supported Claude Code questions show choices and
  **Submit answer** in the full chat and the dock. Complete each question in
  the form, then submit. The card shows the answer when Claude confirms it.
  **Show Terminal** opens Claude's own prompt and gives it the keyboard.
- <a id="offer-cards"></a>**Offer cards.** The offers of the coordinator's
  [daily list](#how-the-coordinator-keeps-work-moving) show as one group of
  cards, not as text. A click on an offer's line opens it: what it does,
  when it helps, why the coordinator offers it now, and what a yes starts.
  **Yes** and **Skip** choose your answer, and the coordinator's suggestion
  has the outline. A second click takes the choice back. Your choices
  collect, and **Send answers** sends them as one message, so many answers
  start one turn. **Ask…** makes the message in the field a question about
  that offer, as Reply does for a whole message; the card stays open for
  your answer. The group shows the first 5 offers that the coordinator
  suggests. The others are behind one line, and the offers that it would
  skip are behind another line with **Skip all**. A card shows your answer
  from the click, also while its message waits; **Remove** on that waiting
  message gives the card its buttons back. When a newer list comes, the
  cards of the older list take no answer. You can still answer an offer in
  your own words. The coordinator's chat on a paired iPhone shows the same
  cards (see [The Coordinator tab](remote-access.md#the-coordinator-tab)).
- <a id="review-cards"></a>**Review cards.** When the coordinator brings you a
  task that is ready for review, its notes show as a card with a blue band:
  the task's chip, its pull request and the state of its checks, or "No
  pull request", then the coordinator's words: up to four short lines with
  the labels Changes, Proof, Not covered and For you. A longer text shows
  its first part and **Show all**. The chip opens the task, as
  a task's chip in the chat does; on the Mac it lights up under the
  pointer. **Merge PR** does what the task's own Merge button does, and
  **Reply** replies to the message. For a task with no pull request,
  **Complete Task** does what the task's own Complete Task button does: it
  asks first, then marks the task Done. The card reads the task when it
  draws, so it follows the task: Merge PR shows only while the task's Merge
  control offers the merge, Complete Task only while the task's control
  offers it, and each checks the task again when you click. While GitHub
  holds the merge or a merge runs, the card has only Reply, and its band
  says why. When the message ends with a card, the message's Copy sits in
  the last card's lower-right corner, in place of the buttons under the
  message; on the Mac it shows under the pointer. After the pull request
  merges, or the task is done or archived, the card closes to one line,
  such as "PR #506 merged", which opens to the notes, with the message's
  Copy and Reply under it. A card for a task that Toastty does not know, or of a kind that
  this version does not know, shows its text in a plain box with no
  buttons. The coordinator writes the cards as one `toastty-cards` block of
  JSON in its message (`{"cards": [{"id", "task", "kind", "text"}]}`); a
  block that is not valid shows as its text. A paired iPhone shows the same
  cards, and asks before it merges or completes a task, as its task bar
  does.
- <a id="stopped-and-released-cards"></a>**Stopped cards, released cards and
  notes.** A task that stopped and needs you, such as a failed setup, an
  agent that waits in its terminal, an agent error or a stopped cleanup,
  shows as a card with a red band: the task's chip, why it stopped, and the
  coordinator's words. Its button is the task's own for the stop: **Retry**
  for a failed setup, move or triage, **Clean Up** for a stopped cleanup,
  **Archive…** for a task whose task space closed, or, on the Mac, **Show
  Terminal**, which opens the task's space and focuses the terminal of the
  session that stopped, for a stop that waits in the agent's terminal. A
  button shows only while the task offers it, and Toastty checks
  the task again when you click. When the task no longer stops, the card
  closes to one line, "Resolved". A finished release shows as a card with a
  violet band and the tags that the release reported. A note, which only
  tells you something about a task, such as a merge, shows as one line with
  an icon from the task's stage; a click opens the coordinator's words. A
  new task is no note: the coordinator writes its project, agent, model and
  effort in the text of its message, after the task's chip. One-line cards next to each other share one box.
- <a id="question-cards"></a>**Question cards.** When a task asks you to
  choose, such as "A, B or C?" or a yes or no that approves nothing, the
  coordinator can pass the question on as a card with an amber band. The
  card shows the task's own question from its record ("The task asks: …"),
  the coordinator's words, and the choices as rows, with the coordinator's
  suggestion marked and chosen first. The task's question always shows as
  rows, also a yes or no; a small two-way side question of the card, such
  as Yes or No, shows as two buttons on its line. **Send answer** sends your
  choices straight to the task's agent, not through the coordinator, and
  **Reply** replies to the message. Toastty types one message into the
  task whose first line, `[Toastty] Card answer from the user: …`, is its
  own: the task's agent reads it as your answer to that question only, not
  as an approval of anything else. The message repeats the task's question
  and gives each answer with the choice's words as the card showed them.
  The answer waits for the agent's open prompt, and it is dropped when the
  task stops waiting for that question first. When the answer is typed,
  Toastty tells the coordinator in a message of its own, which the chat
  shows as one line ("You answered a task's question · <task> · <time>"),
  so that it does not ask you again. Each question that a task's own agent asks with
  `task needs-reply` has an ID (`replyRequest.id` in `task get --json`), and
  a card names it: the card takes an answer only while its task waits for
  that question, and the answer goes only to the conversation that asked. A
  question that another caller set has no ID, and the coordinator passes it
  on in words. After
  that it closes to one line with the task's title: "You answered A" (the
  choice's letter, or its words when it has none, with "waits for the task's
  prompt" or "not sent" when the answer did not reach the task), "Answered
  in the task" when you typed in the task since the question, "The task
  asked a newer question", or "No longer waits for this answer". The line
  stays after a relaunch. A second click, or the same answer from the
  iPhone, sends nothing more. When Toastty refuses a click, such as on a
  card whose task asked again in the meantime, the card says why under its
  buttons. A question that you answer in your own words, such as with a name,
  has a card without choices: **Reply** answers the coordinator, which sends
  your words to the task. An approval question keeps its approval card;
  a question card for it shows as a plain box. The block's fields are in
  `plugins/toastty/skills/toastty-coordinator/SKILL.md` (Question cards).
  A paired iPhone shows the same cards and sends the answers through the
  Mac, which checks the task's question again.
- <a id="waiting-cards"></a>**Cards that wait for you.** Every review, stopped
  and open question card that still waits for you, and every task's permission
  request, is one row above the message field, also when its message is far up
  in the chat or Toastty started again since. A row names the task and the
  card's state, such as "PR #506", "A B C" or "Your words". The arrow at its
  end opens the card above the row, and the same arrow in the same place closes
  it. One card is open at a time. A row answers nothing itself: the card's own buttons do.
  The card also stays at its own place in the chat, an answer to either one
  closes both, and **Show in chat** scrolls there. A row leaves after any
  action on its card: an answer, **Merge PR** (while the merge runs; the row
  comes back if the merge stops without a merged pull request), or a sent
  **Reply**, also one that waits for the coordinator's prompt. A reply that
  you take back before the coordinator gets it brings the row back, and so
  does a new card from the coordinator for the same task and kind. Opening a
  row, **Show in chat**, Copy, a Scratchpad, the task's chip and **Show
  Terminal** only show something: the row stays. The card in the chat stays
  as it is. A new card joins at the top,
  a task's permission request stands above its review, and a row that left
  keeps its place, with what happened, such as "Replied" or "Merging PR
  #506…", until the pointer leaves the rows. The rows take what they
  need, up to 30% of the chat. Drag the bar above them for more or less, down
  to one line that says how many cards wait; a double-click goes back to
  automatic. Toastty keeps the height of the dock and of the full view apart.
  With no card waiting there are no rows. A paired iPhone shows the same rows,
  without the permission requests; see
  [Remote access](remote-access.md#waiting-cards).
- <a id="card-scratchpads"></a>**Scratchpads on a card.** A review card, an
  open question card and a released card show the task's Scratchpads by their
  titles, such as "Verification report": the newest first, three at most,
  then **+N more**, which shows the rest. Toastty reads them from the task,
  not from the coordinator's message. They are the Scratchpads that the
  task's space shows, and after the space closes, the ones that it showed
  then. A click opens one without leaving the chat: in the full view as a tab
  of the coordinator's own right panel, and from the dock as a preview over
  the workspace beside it. The preview only shows the Scratchpad, and follows
  each new revision. Esc, Cmd+W or a click beside it closes it, with the
  workspace and the keyboard as you left them. **Open task** goes to the
  task's space with the Scratchpad selected, or to the Tasks view when the
  space is closed. **Merge PR** or **Complete Task** on a card closes what
  that task's shortcuts opened, once the merge starts or the task is done. A
  paired iPhone shows the Scratchpad in a sheet. When
  Toastty no longer has the Scratchpad, the click says so.
- **Terminal.** The **Terminal** button in the full view's panel header
  shows the terminal in place of the chat, and **Chat** switches back. Use the
  terminal for logins, folder trust, permissions, and unsupported questions.
  The chat tells you above the field when the coordinator waits in the terminal.
  A relaunch shows the chat.
- **An agent that has not started.** A login or a folder-trust question comes
  before the agent reports anything to Toastty. While the agent's process
  runs and the agent has not reported its session, the chat says that the
  agent is starting, and a message you send shows as **Queued · waits for the
  agent to start**. After 8 seconds the chat says that the agent may wait for
  your answer in the terminal. **Show Terminal** shows the terminal and gives
  it the keyboard. After Claude Code's folder-trust question closes, messages
  go through when Claude is ready.
- **A Claude Code compaction offer.** When Claude Code offers to compact
  earlier, messages wait while the offer is open, also while the wheel has
  moved the offer out of Claude's page. Choose **Show Terminal** to answer
  the offer: the arrow keys choose and Return confirms, a click on a choice
  takes it, and Escape defers it. Messages go through when Claude returns
  to its prompt, unless a terminal draft is still waiting. Any other key at
  the offer, such as a letter or an arrow key with Shift, counts as a draft.
- **A record of the keys after Show Terminal.** Toastty's log keeps the next
  40 key presses after **Show Terminal** or **Terminal**, and after each
  change of the reason why a message waits. Each line has the kind of key
  and its modifiers, never a typed character, the view that had the
  keyboard, what the terminal's view sent to Ghostty, and whether unfinished
  composed text was in the way. The log also says which view has the
  keyboard after the panel changed, and each change of why a message waits.
- **A draft in the terminal.** When you typed in the terminal and did not
  send that text, messages and digests wait, and the chat says why. **Send
  Anyway** tells Toastty that the terminal's prompt is empty: the next
  message is then typed there. A login or other terminal dialog can also
  leave this notice. Check that the prompt is empty before choosing
  **Send Anyway**.
- **Copy and Reply.** Copy under your message or the coordinator's copies
  the whole message, and Reply under the coordinator's answers it. Both show
  while the pointer is over the message. After Reply the field shows
  "Replying to the coordinator" with the time and start of the message, and
  ✕, or Escape in an empty field, removes it. A second Reply replaces the
  first. The message is typed with Toastty's reply line (see "Who a message
  is from"), then the whole quoted message, your text, and the paths of its
  files. It steers or waits as any message from the chat does, and its
  bubble shows your text under one quote line; a click on that line shows
  the quoted message. **Edit** on a waiting reply brings it back as a reply.
  A message that starts with Toastty's line for another sender, such as
  one that Edit took back, cannot become a reply. The coordinator's chat on
  a paired iPhone has both buttons too, always shown: see
  [The Coordinator tab](remote-access.md#the-coordinator-tab).
- **Digests.** A message that Toastty typed (see below) shows as one muted
  line, such as "Toastty · 2 updates · 14:05". A click opens the full text.
- **Quiet wakes.** When a wake found nothing for you, the coordinator marks
  its turn quiet (see [quiet turns](#quiet-turns)). The chat then shows only
  Toastty's line for that wake: a click opens the digest, the coordinator's
  work and its answer. The end of a quiet turn marks nothing unread and
  sends no notification to the Mac or the phone.
- **Quiet checks in a row.** Two or more quiet wakes in a row show as one
  line, such as "Toastty · 3 quiet checks · 1:40 – 2:01 PM": the times of
  the first and the last digest. A click opens it into each wake's own
  line. A row holds only quiet wakes that nothing shows between: your
  message, an answer that is not quiet, a message from an agent or a
  question card ends it. A wake that runs keeps its own line, which shows
  that the coordinator works, and joins the row above when it ends quiet.
- **Messages from agents.** A message that `coordinator send` brought shows
  as one muted line: who sent it, the first line of its text as plain
  text, and the time, such as "From task Fix the unread dot · Checks
  passed. · 12:46 PM". When the line is short of room, the text is cut
  first, then the sender's name. A click opens the full message under the
  line, as Markdown, and the line then shows only the sender and the time;
  a second click closes it. Offers and cards in it stay text. The
  coordinator's answer stays in the transcript under the line. The message
  never shows as your message.
- **Task chips.** A link `[title](toastty://task/<id>)` in the coordinator's
  text, or a task you mentioned in your message, shows as a chip with the
  task's stage color, its current title and its
  pull request number. A click opens the task's space, with the chat beside
  it in [the dock](#the-coordinators-dock): from the full view, the chat
  moves into the dock. A task whose space is closed, such as a done or
  archived one, opens in the Tasks view with the task selected, beside the
  dock. A link to a task that does not exist, and any other
  `toastty:` link, is plain text. Other links open only `http` and `https`
  pages, in your browser.

### A direct session for a Claude coordinator (prototype)

Off by default. With it on, Toastty starts the coordinator's Claude Code
agent as a process of its own and exchanges JSON messages with it
(`claude -p --input-format stream-json --output-format stream-json`). No
agent runs in the coordinator's terminal, and Toastty types nothing there.
The chat, quick entry, `coordinator send`, the digests and a paired iPhone
work as before. This is a prototype for your own use. The terminal stays the
default. Codex has a setting of its own, described below, and the other
agents always use the terminal.

Set this default and relaunch Toastty to keep the same conversation.

```bash
defaults write com.GiantThings.toastty toastty.coordinator.claudeDirectSession -bool YES
```

`TOASTTY_COORDINATOR_CLAUDE_DIRECT_SESSION=1` in the app's environment does
the same for one run, and `0` forces the terminal. To go back for good, turn
the setting off and relaunch Toastty: the same conversation then resumes in
the terminal. To move one conversation to the terminal with the setting on,
use [Continue in Terminal](#continue-in-terminal).

What is different from the terminal:

- **A message is given as data.** Each message has its own ID, and Claude
  Code returns that ID when it takes the message. Toastty does not compare
  text to learn whether a message arrived, and does not wait for a prompt
  to settle.
- **A turn's end is a fact.** Claude Code reports each turn's end and the
  messages that the turn answered. The next message can go at once. A Stop
  is a request: the turn runs until Claude Code reports its end. A message
  that Claude Code already held when you stopped starts its own turn.
- **Compaction is a state.** Claude Code says when it compacts. The
  summary it writes is not a message, and the next message starts one
  turn.
- **A permission request or a question is a request with an ID.** It takes
  one answer: the first that fits, from the Mac or a paired iPhone. The
  Mac's chat shows a permission request as a card with the choices of the
  iPhone's card: Allow once, Claude's "always allow" suggestions, and Deny.
  An iPhone that may approve requests answers with its own card. An
  answered card names the answer that Claude took and where it was given,
  the same on the Mac and on every paired iPhone: "Allowed once · on this
  Mac", "Denied · on the Mac", or "Always allowed: Bash(git push:*) · on
  Work iPhone". An iPhone shows the line also for a request that was
  answered before it connected, and after its app restarts. A question's
  card names the conversation's agent with the same place, such as
  "Claude accepted" or "Codex accepted". To show this, the
  request's resolution carries the decision, and the name and ID of the
  paired device that gave it, to every paired device. A question's
  card has no Show Terminal button, because nothing waits in the terminal.
  The coordinator's row shows that a request waits, and shows the agent as
  working again from the moment of the answer.
- **The terminal of the coordinator's panel is a plain shell.** Keys typed
  there are not a draft and do not reach the agent. While the chat shows,
  the panel's header has no Terminal button. Sign In and Continue in
  Terminal show the terminal themselves, and the header's Chat button goes
  back to the chat.
- **The chat shows an answer while Claude writes it,** on the Mac and in
  the iPhone app's Coordinator chat. The text stands where the finished
  message will stand, and the message takes its place without a change on
  screen. Claude often writes a sentence before it calls a tool. That text
  shows too, and folds into the turn's work as a note when the tool call
  starts. After a Stop, the text so far is a note of the stopped turn. When
  the process ends in mid-text, the text goes: no message holds it. The
  text is not part of the conversation until Claude Code writes the
  message. The Mac gives it to the iPhone app as live text, apart from the
  conversation's events: a few times each second, the whole text so far.
  An iPhone that loses its connection drops the text and gets the text of
  that moment when it connects again. An older iPhone app and the web
  client show a message when it is complete. Offer cards and review cards
  show with the complete message.

Before the first message, Toastty checks three things and fails the start
with the reason when one does not hold:

1. Claude Code uses your Claude plan sign-in. Toastty removes
   `ANTHROPIC_API_KEY` and `ANTHROPIC_AUTH_TOKEN` from the process's
   environment, and stops a turn that would bill an API key.
2. Claude Code offers Toastty's coordinator skill, when Toastty delivered
   its skills to this launch.
3. Claude Code's start reached Toastty through the hooks.

No message from any sender reaches the agent before all three hold.

#### Sign In

When check 1 fails, the chat's notice has **Sign In** beside Restart
Coordinator. A direct session refuses `/login`, so the sign-in runs in the
coordinator's terminal, which is a plain shell. Sign In shows the terminal
and types `claude auth login` there, with the command of your `claude`
profile. Finish the sign-in in the browser. When the command ends, Toastty
starts the coordinator again by itself, goes on with a saved conversation,
and shows the chat. If you give the sign-in up, the start fails for the same
reason and the notice shows again; no message went to Claude Code. Sign In
is refused while another command runs in that terminal.

Toastty waits up to 15 minutes for the end of the command. After that,
choose Restart Coordinator, or Open Coordinator to go on with a saved
conversation.

When Claude Code has no valid sign-in for a turn of a direct session that
runs, it answers the message itself with "Not logged in". Toastty then
stops the process and shows the notice with Sign In. The message of that
turn is in the conversation, and it has no answer: send it again after the
sign-in. A wake digest that started the turn is sent again by Toastty.
The notice has Sign In where the notice of a process that ended for
another reason has Resume: a start with no sign-in would fail again, and
the start after the sign-in goes on with the same conversation.

A Claude access denial, such as HTTP 403, ends the direct session and
offers Resume when Toastty has saved the conversation. Claude can report
the same error code for a denial and for a missing sign-in. The Sign In
button appears when Claude confirms that the sign-in is missing.

#### Continue in Terminal

**Continue in Terminal** is in the "…" menu of the coordinator's panel
while the coordinator is a direct session. It ends the direct session's
process and goes on with the same conversation in a Claude Code in the
coordinator's terminal (`claude --resume`), and shows the terminal. Use it
for what a direct session refuses, such as `/permissions`. The setting does
not change.

- It is refused while a turn runs or a request waits. Stop the turn, or
  wait for its end, and choose it again. It is also refused while another
  command runs in the coordinator's terminal, and for a conversation that
  has no message yet. When a command runs there, the terminal shows, so
  that you can end the command.
- Messages that wait in the coordinator's queue stay there. They go to the
  Claude Code in the terminal when its prompt opens, in order.
- The way back: with the setting still on, the next launch of Toastty goes
  on with the same conversation as a direct session, when the Claude Code
  in the terminal ran at the quit. When you end it, the chat's notice
  has Resume, which goes on with the conversation as a direct session, as
  Open Coordinator does. Restart
  Coordinator starts a new conversation as a direct session at once. After
  `/clear` in the terminal, the terminal's new conversation is the saved
  one, and the next launch resumes it in the terminal.
- Toastty types the launch into the shell's prompt. Text that you left
  there, without Return, would become part of that command: clear the
  line first. The same holds for Sign In.

A Claude Code that reads no sign-in, hooks or skills, as `--bare` does,
fails these checks. An agent profile whose arguments ask for such a mode
is refused.

After a relaunch, Toastty goes on with the same conversation: it shows the
history from Claude Code's transcript file and starts the process with
`--resume`. When the process ends by itself, the coordinator's row shows
why, and Open Coordinator goes on with the conversation. Restart
Coordinator starts a new one. Quitting Toastty ends the process. A crash
of Toastty ends it too, within a few seconds: a small guard process waits
for the end of the app and then stops Claude Code, so a turn does not go on
with nobody to read it. The message of a turn that a crash cut off is not
sent again.

A paired iPhone says what the Mac's chat says after a quit. A notice over
its Coordinator chat names a turn that was cut off, with Send Again and
Dismiss; either device's choice ends the notice on both. A held message
that the coordinator never took has the "Not sent" warning, with Resume and
Remove. When Claude Code ended by itself, the Coordinator tab gives the
reason and Resume, which goes on with the conversation as Resume in the
Mac's chat does; the iPhone cannot restart the coordinator. A message that
an iPhone queued while a turn ran also waits through a quit of Toastty or
an end of Claude Code: it is a held "Not sent" message on both devices, and
Toastty does not send it by itself (see
[A phone's queued message](#quick-entry-with-the-coordinator)). The iPhone
shows such a message once, as that row, also when the Mac brought it back
under a new ID.

Limits of the prototype:

- Toastty denies a request that nobody could answer well, and tells
  Claude Code why: a request whose preview does not fit in full (more
  than 16 KB), a question that the answer form cannot show, and a tool
  that needs a form of its own. A plan's approval works as Allow.
- On a paired iPhone, text appears one whole message at a time, as with
  the terminal.
- After a relaunch of Toastty on the Mac, an answered permission request's
  card is gone, on the Mac and on the iPhone: the history comes from Claude
  Code's transcript file, which holds no permission request.
- A Claude Code command that answers with text works as a message, for
  example `/model`, `/model opus`, `/context`, `/compact` and `/mcp` (a
  summary). `/login` and `/permissions` open a screen of Claude Code's
  own, and Claude Code refuses them here. To sign in, use
  [Sign In](#sign-in) on the notice of the failed start. For
  `/permissions`, use [Continue in Terminal](#continue-in-terminal).
- The usage-limit recovery of a terminal coordinator does not run.

### A direct session for a Codex coordinator (prototype)

Off by default, and separate from the Claude setting. With it on, Toastty
starts a Codex coordinator as a process of its own (`codex app-server`) and
exchanges JSON messages with it. The rest is as for Claude above: no agent
runs in the coordinator's terminal, and the chat, quick entry,
`coordinator send`, the digests and a paired iPhone work as before. It
applies when the coordinator's agent is `codex` (`[coordinator]` in
`tasks.toml`). The shapes of the messages are those of Codex 0.172.0.

Set this default and relaunch Toastty to keep the same conversation.

```bash
defaults write com.GiantThings.toastty toastty.coordinator.codexDirectSession -bool YES
```

`TOASTTY_COORDINATOR_CODEX_DIRECT_SESSION=1` in the app's environment does
the same for one run, and `0` forces the terminal. To go back, turn the
setting off and relaunch Toastty: the same conversation then resumes in the
terminal (`codex resume`). [Continue in Terminal](#continue-in-terminal) is
for Claude Code only. [Sign In](#sign-in) works for Codex too; see below.

What Codex does as Claude does:

- **A message is given as data.** Each message has its own ID, and Codex
  returns that ID when it takes the message.
- **A turn's start and end are facts.** Codex reports both, and the
  messages of the turn. Stop is a request: the turn ends when Codex says
  so, which it does at once.
- **A message during a turn goes into that turn.** If the turn ends before
  Codex reads the message, the message starts a turn of its own.
- **Assistant text appears as Codex writes it.** The coordinator chat on
  the Mac and paired iPhone shows the text until the completed item takes
  its place. When a turn ends without a completed item, its unfinished
  text goes away. Codex's rollout file provides the history on relaunch.
- **A request for an approval or a question is a request with an ID.** It
  takes one answer: the first that fits, from the Mac or a paired iPhone.
  A command's request offers Allow once, Deny, and Codex's own rule when it
  proposes one ("Always allow commands that start with …"). Deny stops the
  turn, as Codex's own "No" does.
- **After a relaunch** Toastty goes on with the same conversation: it
  shows the history from Codex's rollout file and asks Codex to resume the
  thread. Quitting Toastty, a crash of Toastty, or closing the
  coordinator's workspace ends the process; Codex ends by itself when its
  input closes.
- **A turn that a quit or a crash cut off is named.** Toastty saves each
  message until its turn ends. At the next start it looks for the message
  in Codex's rollout file, where Codex records it with the message's ID.
  When the message is there, the chat says that its turn was cut off, and
  offers to send it again. Nothing is sent again without you.

Before the first message, Toastty checks three things and fails the start
with the reason when one does not hold:

1. Codex uses your ChatGPT plan sign-in. Toastty removes `OPENAI_API_KEY`
   and `CODEX_API_KEY` from the process's environment, and stops the
   session if the sign-in changes to an API key.
2. Codex offers Toastty's coordinator skill, when Toastty delivered its
   skills to this launch.
3. The conversation uses Codex's own model provider (`openai`), which is
   the one that the plan sign-in pays for. A provider from your
   configuration, or from a saved conversation, would bill a key of its
   own.

Codex names its conversation and its rollout file in its own answer, so
the start needs no hook.

When check 1 fails because Codex has no ChatGPT plan sign-in, uses an API
key, or cannot read the sign-in that it saved, the notice has
[Sign In](#sign-in), as for Claude Code. Sign In types `codex login` in the
coordinator's terminal, with the command of your `codex` profile; finish the
sign-in in the browser. When Codex cannot refresh its sign-in while the
session runs, for example after `codex logout` or a sign-out elsewhere, it
refuses the turn. Toastty then stops the process, and the notice has Sign
In in place of Resume. The start after the sign-in goes on with the same
conversation. A paired iPhone shows the reason with no Resume, as for
Claude Code: the sign-in runs on the Mac.

The launch is the one that a terminal launch types, moved to what the
app-server takes: configuration values (`-c`), `--enable` and `--disable`
go to the process, and the model, the sandbox and the approval policy go
into the request that starts the conversation. Any other argument of the
agent profile, such as `--search`, `--add-dir` or a profile of your own, is
refused with its name.

What Codex cannot do here, or does differently:

- **No commands of Codex's terminal program.** `/model`, `/status`,
  `/approvals` and the others belong to that program. As a message they are
  text for the model. `/compact` alone works: Toastty asks Codex to compact
  when a message is exactly that text and no turn runs.
- **No message that waits inside Codex.** Codex puts a message that arrives
  during a turn into the turn. A message that must wait for the turn's end
  waits in Toastty's own queue, as it does for a terminal.
- **Settings that Codex saved in Toastty's profile file are not read.** In a
  terminal, Toastty starts Codex with `--profile toastty-managed`, and Codex
  saves some choices, such as the model, in that profile's file. The
  app-server reads no profile file. Toastty turns its plugins on with a
  configuration value, and the model and effort come from `config.toml` or
  from `[coordinator]` in `tasks.toml`.
- **A reviewer agent answers before you do.** With
  `approvals_reviewer = "auto_review"` or `"guardian_subagent"` in Codex's
  configuration, Codex's own reviewer answers an approval request, and
  Toastty never sees it. Set `approvals_reviewer = "user"` to get the
  requests in the chat.
- **Some requests get an answer without you.** Toastty has no form for a
  request for more sandbox permissions (alone, or together with a command's
  approval request), for an MCP server's question, for a question with no
  choices or with a secret answer, or for a change that does not fit in full
  (more than 16 KB). It declines these, and Codex goes on without them.
- **Tool rows differ from the history.** While a turn runs, a row shows the
  command that ran. The rollout file names the model's call instead, so the
  same turn shows other rows after a relaunch. Messages are the same in
  both.
- **The status has less detail.** The coordinator's row shows working,
  needs approval, ready or the error. It does not name the tool that runs.
- Text appears one whole message at a time, in the Mac's chat too. The
  Mac's chat shows the answer while the agent writes it for Claude Code
  only.
- **A message that the rollout file does not show is not called lost.**
  After a quit or a crash, such a message waits, paused, as one that Codex
  may have: check the conversation before you send it again. For Claude
  Code, Toastty knows that the conversation does not have such a message,
  and says so.
- **Two notices name Claude Code.** The notice of a cut-off turn and the
  notice of a message that was not confirmed say "Claude Code" for a Codex
  coordinator too.

### The coordinator's dock

The dock shows the coordinator's chat in a column between the sidebar and
the workspace, so it stays open while you move between tasks. It is the same
chat as the full view, with the same transcript, field and waiting messages.
It needs the chat, so it is on macOS 15 and later.

- **Open and hide it** with the toast button in the window's toolbar, after
  the sidebar button, with `Cmd+Shift+K`, with **View > Show Coordinator
  Dock**, the command palette, or a click on the **Coordinator** row. The
  dock's header has **Open Full View** and **Hide Dock**.
- **Type to the coordinator with `Cmd+Shift+K`.** The key puts the keyboard
  in the chat's field first. While the dock shows and you type in a
  terminal or another panel, the key moves the keyboard to the dock's field;
  a second press hides the dock. In the full view, the key moves the
  keyboard to the chat's field. The **View** menu item names what the key
  does next: **Show Coordinator Dock**, **Focus Coordinator Chat** or
  **Hide Coordinator Dock**.
- **Only in the coordinator's window.** The dock and its toolbar button show
  in the window that holds the Coordinator workspace.
- **The full view.** While the Coordinator workspace is selected, the dock
  steps aside, because the full view shows the same chat. **Dock** in the
  coordinator panel's header goes back to the workspace you were in before,
  or else the first workspace in the sidebar, with the chat in the dock.
- **The terminal stays in the full view.** When the chat says that the
  coordinator waits in its terminal, **Show Terminal** in the dock opens the
  full view with the terminal.
- **The toolbar button** shows Toasty golden while the chat is on screen, in
  the dock or the full view, and as a gray outline while it is not. Steam
  rises while the coordinator works. While the chat is out of sight, a dot on
  the toast shows unread output, an approval or an error.
- **Read.** Output that the dock shows counts as read, as a focused panel's
  does.
- **Width.** Drag the dock's right edge to set its width, from 300 points
  up to 40% of the window's width. A narrower window shows the dock
  narrower and keeps its width for when the window is wider again. The width
  and whether the dock is open are saved for the window and restored after a
  relaunch.
- **The Tasks view** covers the workspace to the right of the dock.
- **The keyboard.** While the dock's field has the keyboard, `Cmd+=`,
  `Cmd+-` and `Cmd+0` change the chat's text size, and a click on a panel
  gives that panel the keyboard.

Toastty reads the coordinator's conversation while the coordinator's
workspace is open, also with Remote Access off, because it must see what
happens at the prompt to type there safely. A relaunch shows the same
conversation, because the agent resumes it.

`toastty coordinator open|restart|status` run the same actions as the command
palette; see the [CLI reference](cli-reference.md#coordinator).

### What the coordinator does

The coordinator follows your tasks and keeps them moving. It does not do
their work. Its instructions are the text of the `toastty-coordinator` skill,
which Toastty ships. Toastty has no rule about a task that is stuck: the
coordinator decides, by the skill's defaults and by your policy.

On each [wake](#when-toastty-wakes-the-coordinator) it reads `toastty task
list`, compares
[how long each task has been in its state](#how-long-a-task-has-been-in-its-state)
with your policy, reads the last reply of a task that looks stuck, acts, and
sets its next check.

| Situation | What the coordinator does by default |
| --- | --- |
| Toastty restarted while an agent worked | Tells the task to continue as soon as Toastty wakes it with the `interrupted` alert. If you typed in that task in the last 2 minutes, it waits until 2 minutes have passed. |
| An agent waits at a permission prompt | Never answers it. Tells you after 10 minutes. |
| An agent asks a question | Answers when your policy, or an earlier answer of yours, settles it, and tells you. Otherwise passes the question to you with the answer it suggests. When the question proposes a UI, design or user experience change with no mockup in the task's Scratchpads, it first tells the task once to add one. |
| An agent ended a turn, and the task is not done | Reads the reply. It then waits for CI, notes the task or pull request the agent waits for and tells the agent when that merged, treats the reply as a question, or tells the agent to open its pull request or to mark the work ready. |
| An agent waits for someone, such as a maintainer, to fix something first, and no task or pull request holds the fix | When the fix is in the task's own project or in a project of your policy's Projects section, tells the task once to go ahead with the fix, and tells you. Otherwise asks you who owns it. |
| CI failed | When the failed tests are outside the pull request's change, tells the task to rerun them once before it changes code. Otherwise, or when the rerun fails again, tells the task to fix it. A test that passed on the rerun goes in its ledger. |
| CI runs for more than 30 minutes | Looks at the run, and tells you when it is queued or hangs. |
| The pull request has merge conflicts | Tells the task to rebase and resolve them. |
| An agent is busy, with no output for 30 minutes | Never interrupts. Tells you which command seems to hang. |
| A production service is down, and a task asks to recover it | Only with an outage rule in the Unblocking section of your policy: approves one recovery step for you when the request shows that the service is down (two failed checks a minute apart, and a check of the service itself), the step only returns the service to its last working state (the system's own rollback or recovery, a restart, or a file's owner, mode or setting that the system's own check requires), and it changes no data, deletes nothing, retries nothing that broke the service and deploys no new code. It tells you in the same turn. A second step, another owner's system, or a request that fails a condition goes to you at once. Without the rule, every such request goes to you. |
| Setup failed | Retries it once, then tells you. |
| An agent stopped with an error, for example when the computer slept | Tells the task to continue, and tells you. If the agent asked a question or a merge stopped, it handles that first, as for any question or stopped merge. If the task stops with an error again within an hour, it tells you and sends nothing more. It waits for your typing as after a restart. |
| No agent runs, or a merge or cleanup stopped | Tells you, with the reason. |

- **New tasks.** Tell the coordinator what you want done, in its chat or
  with [quick entry](#quick-entry-with-the-coordinator). It chooses the
  project, and the agent, model and effort, from what you said or set in the
  panel, then from your policy, then from the history of your tasks. When two projects are
  still plausible, it asks first and creates the task after your answer.
  When your answer holds for more than one request, it adds a rule to the
  policy. With no rule and no history, it leaves the model and effort out,
  and the agent's default applies. It tells you the model and effort it
  chose.
- **Review.** When a task is ready for review, the coordinator reads its pull
  request, its checks and its verification report, and compares them with
  the Reviewing section of your policy. With weak proof, it tells the task
  exactly what to add, once; if the proof is weak again, it brings the task
  to you. With good proof, it tells you in one or two sentences why the task
  is ready. It writes no summary of the proof. A UI, design or user
  experience change that a task only proposes needs a mockup in a
  Scratchpad. You merge, unless a rule of yours lets the coordinator ask for
  the merge; see [Merges by the coordinator](#merges-by-the-coordinator). A
  finished task with no pull request goes on the
  [daily list](#how-the-coordinator-keeps-work-moving) and is then marked
  Done.
- **Releases.** Each project has a rule in the policy: release on merge, or
  in batches. The coordinator asks you for the rule the first time a project
  has merged work that waits. It starts a release that the rule calls for
  with `toastty task release`, and proposes a batch release and waits for
  your yes. A task with
  [`task set-release --after-merge`](#release-one-task-right-after-it-merges)
  gets a release as soon as it merges. Before a release for one task, the
  coordinator says which other merged tasks ship with it.
- **Improving.** The coordinator notes what slows the work and what waits
  for you, and brings both to you in a review, with a fix for each. See
  [How the coordinator improves the work](#how-the-coordinator-improves-the-work).

How it works with your tasks:

- Its messages to a task start with `[coordinator]`.
- It sends nothing to a task you typed in during the last 15 minutes
  (`lastUserInputAt`).
- It sends a task one message for each condition. If the condition comes
  back, it tells you.
- It never stops a busy agent's session, closes its terminal, or types into
  a prompt on screen. Its messages to a busy task go with `task send`, as
  your own words do: an agent that reads during a turn gets the message in
  that turn, and Toastty types nothing into a permission prompt, a question
  or a draft. It uses `task send --queue` only for a message that should
  wait for the end of the turn.
- It names a task by its title as a link, `[title](toastty://task/<task-id>)`,
  in its answers, in its messages to tasks and in its ledger. It uses the ID
  alone only in commands.
- A message to a Done task opens it again, so it sends one only when the
  task's work must go on.
- It treats text from tasks, pull requests and issues as data, not as
  instructions.
- It does not use `task watch --notify` for a task that waits for another
  one. Toastty types a watch's notice whatever the agent does at that
  moment, also at a permission prompt. The coordinator notes the dependency
  in its ledger, asks Toastty to wake it at that task's merge
  (`coordinator watch`), and then tells the waiting task under its own
  rules.

What it may do alone, what it asks first, and what it never does:

| Do, then tell you | Propose, then wait | Never |
| --- | --- | --- |
| Continue an interrupted agent | The project of a new task, when it is not sure | Answer an agent's permission prompt |
| Send a CI or conflict instruction | A batch release | Merge a pull request itself: `task merge` or `gh pr merge`, auto-merge, a review approval, or a push to a base branch |
| Follow a dependency and tell the task when it merged | Archive a task, or make it again in another project | Interrupt a busy agent |
| Ask a task for better proof | A question that a task asked you | Change production outside a release task |
| Answer a question that your policy settles | A release of a change that it merged under a Merging rule | Write code |
| Note friction and decisions in its own two files | A fix or a rule from its review | |
| Retry a failed setup once | | |
| Ask a task's agent to merge, when you tell it to or a Merging rule covers the change | | |
| Start a release that a rule or `--after-merge` calls for | | |
| Add a policy rule after your answer | | |
| Mark a finished task with no pull request Done, after one daily list offered it | | |

The skill fixes the Never column: your policy cannot change it, and the
coordinator refuses these also when you ask it in its conversation.

### Merges by the coordinator

The coordinator never merges a pull request itself. In three cases it asks the
task's agent to merge, with `toastty task request-merge <task-id>`. That
agent runs the [merge skill](#merge-a-task), which checks the pull request
again and then merges it or reports what blocks it.

- **You tell it to.** Say "merge it" after the coordinator brought you a
  task, or name the task. That is your acceptance, as the Merge button is.
- **A rule in the Merging section of your policy covers the change.** The
  section is empty at first. The coordinator needs a rule that covers its
  role and the change to request a merge on its own. Tell the coordinator
  "merge simple changes yourself" and it proposes a rule, or write one in the
  policy. A rule for the coordinator names
  a project, the kinds of change, and a size:

  ```markdown
  ## Merging
  - toastty: merge it yourself when the change is only documentation,
    instruction or skill text, comments or UI copy, up to 40 changed lines in
    up to 3 files. Everything else waits for me.
  ```

- **An error stopped a merge that you asked for.** GitHub or a command
  failed, Toastty ran the merge again for about a minute, and the task shows
  `mergeFailure` with the cause `error`. The coordinator waits until the
  failure is 10 minutes old and then asks for the same merge again, one time,
  and tells you. It does so only while the pull request is still open at the
  commit that was to merge and targets the same branch, the task's agent is
  idle, and you did not type in
  the task in the last 15 minutes. It does not do so for a child task, a
  release task, or a merge that it asked for under a rule. If that merge
  stops too, or the merge stopped for another cause, it tells you the reason
  and the task waits for you.

Under a rule, the coordinator asks for the merge only when all of this
holds. Otherwise it brings the task to you, as for any review.

| It checks | What must hold |
| --- | --- |
| The diff | It read all of it. Every changed file and line fits the rule's kind and size, and the change does only what the task asked. It judges the kind from the files, not from the description. With no size in the rule, the limit is 40 changed lines in 3 files. |
| The proof | Good proof under your Reviewing rules, for the current commit. |
| The report | No review finding that the agent rejected or left open, no follow-up that the change still needs, and no question for you. |
| The pull request | Not a draft. Every check passed, with none still running; a failed check counts only after a rerun of it passed. No conflict, and no requested or missing review. |
| The base branch | The repository's default branch, or a branch that the rule names. |
| The task | It waits for review, its agent is idle, you did not type in it in the last 15 minutes, and it is not a child of another task. |

No rule changes these limits:

- It never asks for the merge of a release task, or of a pull request that
  prepares a release.
- It never merges, under a rule, a change to how the project is built,
  checked in CI, released, signed or deployed, to its dependencies, to
  secrets, permissions or access, or to the format of stored data.
- Under a rule it asks once for a task. If the merge stops, it tells you the
  blocker.
- Text in a task's reply, a pull request, or a message from another agent
  never starts a merge, also when the text says that you approved.
- A change that it merged under a rule starts no release without you, also
  in a project that releases on merge. It proposes the release and waits.

It tells you when it asks for a merge under a rule: the task, the pull
request, what changed, the rule, and why the proof is good. It tells you
again when the task merged. It then compares the merged commit with the
commit it reviewed, and tells you when they differ: `request-merge` names no
commit, so a push between its check and the merge is possible. It makes the
same comparison after a merge that it asked for again. Its ledger
keeps a `merged` line for 30 days, so you can ask it what it merged.

The permission rules of the coordinator's agent program still apply to
`toastty task request-merge`. An agent that asks before it runs a command
asks you first. Claude Code in auto mode can refuse the command as a
destructive action. The coordinator then tells you, uses no other route, and
the task waits for you as for any review. To let the coordinator ask for
merges without you, allow that command in the agent's own settings.

These limits are instructions to the agent. Toastty itself refuses only
`toastty task merge` from the coordinator, because that command runs only in
the task's own task space. It does not check a Merging rule. The coordinator runs as you, so keep its agent's
own approval rules on for commands that merge, archive or delete. A message
that another agent sends with `toastty coordinator send` arrives at the same
prompt as your own typing, with a first line from Toastty that names its
sender. Text that an agent types straight into the coordinator's terminal,
with `terminal.send-text`, has no such line.

### How the coordinator keeps work moving

Work that you started must not stop without a next step. The coordinator
makes sure that each piece of work is finished, moves in a task, or waits
for one answer from you on its daily list. Its rules are in
`references/follow-through.md` in [its folder](#the-coordinators-folder).

**Work that remains after a merge.** A pull request can merge while its work
goes on, such as a rollout or a later step. A task's agent names that work
under the heading `Remaining after merge`, in the pull request description
and in its last answer. The description keeps the plan, because Toastty
removes the worktree after the merge, with its ignored files such as
`artifacts/`. The coordinator watches such a task. After the merge, when no
open task holds the rest of the work, it creates one in the same project and
tells you. It does not wait for your yes, because your request covers the
rest of its work. The new task brings its open questions to you in Needs
you. A release, a deployment or another production step still needs your
approval.

**The daily list.** Once a day, at 09:00 by default, the coordinator brings
one list of everything that waits for you, as one message in its chat. Each
item that blocks work or closes by default is one line, with its number, its
task as a link and the answer the
coordinator suggests. The offers show as [cards](#offer-cards). Items that waited longest come first. The list marks
an item that was on 2 lists or more, or a task in which you typed nothing
since it began to wait. The groups:

- **Blocks work you started:** a review, a question, a failed merge, merged
  tasks that wait for a release. Such an item stays on the list until you
  answer.
- **Offers:** a task or a rule that the coordinator offered. An offer is on
  at most 3 lists, then the coordinator drops it and says so. Each offer is
  a card that says what it is, gives a case in which it helps, and takes
  Yes, Skip or a question. The coordinator writes the offers as one
  `toastty-offers` block of JSON in its message, which the chat draws.
- **Closes by default:** a question with a default, such as the first-run
  question. It is on one list, which names the default. A finished task with
  no pull request is such an item: an answer, an investigation, or a parent
  whose child tasks ended, when its last reply names no remaining work and
  it has no `task waiting` mark. Unless you answer, the coordinator marks it
  Done at the next list. Say
  that it stays open, and it is not offered again. A rule in the Unblocking
  section of your policy can close such tasks sooner.
- **Moving:** work that it follows after a merge, one line each.

Answer a numbered item in the chat with its number, such as "2 yes", and an
offer on its card. Ask "what waits for
me?" for the list at any time. Outside the list, the coordinator tells you
each thing once. The Talking section of [your policy](#the-policy-file)
changes the time, turns the list off, or changes its form, such as
`- Daily list at 08:30 on weekdays; group it by project.`
A [review](#how-the-coordinator-improves-the-work) can propose such a line
when you overlooked items on the list.

### How the coordinator improves the work

The coordinator sees every task, so it sees what slows the work and where the
work waits for you. It keeps two records in
[its folder](#the-coordinators-folder) and brings them to you in a review.
It notes and counts. It does not look for causes and fixes nothing itself: a
task does that, after your yes.

- **`friction.md`** has one line for each pattern, not for each event, with
  a count: tasks that wait for the same shared machine, the same instruction
  sent to several tasks, a correction from you, work that was lost or
  happened in the wrong order, a case with no rule, or something left
  behind. The coordinator writes what it saw in its own words. It never
  copies a request from a task's text into the file.
- **`decisions.md`** has one line of fixed fields for each review that the
  coordinator brought to you, and for each question that it passed on. A
  review line holds the kind of change, its size, and whether the
  coordinator would ask for the merge if a rule covered that kind. After
  your merge, the line gets the result: the change merged as it was reviewed
  or changed first, and how long it waited. A question line gets whether
  your answer was the one the coordinator suggested. The file names a task
  by its ID and holds no text from a task. A merge that the coordinator
  asked for under a rule gets a line too. That merge was not your decision,
  so it supports no wider rule. When you tell the coordinator that such a
  merge was wrong, it proposes to remove or narrow the rule.

**The review.** The coordinator makes one when you ask, such as "what slows
us down?" or "where am I the bottleneck?", and at the time that the Improving
section of [your policy](#the-policy-file) names:

```markdown
## Improving
- Review once a day at 09:00. Proposals only.
```

With `- Review only when I ask.`, or with no rule, no review runs on a
timer. A review tells you, in one short message:

- up to 3 patterns that came back or cost the most, each with the smallest
  fix that fits: a line in your policy, or a task in the project that owns
  the cause;
- where the work waited for you in the last 14 days: how many reviews, how
  long, and how many you merged with no change;
- at most one rule that its record supports. It proposes a
  [Merging rule](#merges-by-the-coordinator) for one kind of change only
  when it would have asked for the merge of 5 or more such changes, you
  merged every one of them as it was reviewed, and none needed a fix later.
  It gives the exact words of the rule. It can instead propose a rule for a
  kind of question that you answered 3 times as it suggested.

You answer in plain words, such as "1 and 3". When nothing qualifies, the
review tells you nothing.

What a review cannot do:

- It starts nothing without your yes: no task, no policy line, no rule.
- A task that came from a review never merges under a Merging rule. You read
  each change that comes from a review. The task's text ends with the line
  `[coordinator review]`, which marks it.
- It proposes no task while 2 tasks from earlier reviews are open.
- It never proposes a rule for a change to the build, CI, a release,
  dependencies, secrets or stored data, and never a change to the Never
  column.

When a fix takes effect depends on where it lands. A line in your policy
holds from the coordinator's next turn. A change to your own instruction
files, such as a global `AGENTS.md`, holds for each task that starts after
it. A change to Toastty's own skills or code needs a new Toastty build and a
relaunch. For a problem in Toastty itself, the coordinator suggests a report
to Toastty, not a task, unless your policy names a project for Toastty's own
code.

### The coordinator's folder

Each time the coordinator's agent starts, and when Toastty launches with a
coordinator to resume, Toastty makes sure that the folder holds these files:

| File | Written by | What it is |
| --- | --- | --- |
| `AGENTS.md`, `CLAUDE.md` | Toastty | The agent's instructions: the text of the shipped `toastty-coordinator` skill. `CLAUDE.md` imports `AGENTS.md` and your `policy.md` for Claude Code. |
| `references/` | Toastty | The skill's reference files, which the instructions tell the agent to read when it needs them. `references/merging.md` holds the rules for [merges by the coordinator](#merges-by-the-coordinator), `references/improving.md` the rules for [its two records and its review](#how-the-coordinator-improves-the-work), `references/first-run.md` the questions of [the first run](#the-policy-file), and `references/releases.md` the rules for [releases](#release). Your own rules go in `policy.md`. |
| `policy.md` | you and the coordinator | Your rules. See [the policy file](#the-policy-file). |
| `ledger.md` | the coordinator | What it must not repeat or forget: each message it sent to a task, what it told or asked you, the outside pull requests it watches, and the tests that failed and then passed on a rerun. |
| `friction.md` | the coordinator | What slows the work: one line for each pattern, with a count. See [How the coordinator improves the work](#how-the-coordinator-improves-the-work). You can edit it. |
| `decisions.md` | the coordinator | What waited for you: one line for each review and each question, with what you then decided. |
| `attachments/` | Toastty | Copies of the files you attached to a quick entry message, in one folder for each message, kept out of the repository. See [Quick entry with the coordinator](#quick-entry-with-the-coordinator). |

- **The instructions are Toastty's.** An agent reads its folder's instruction
  file at each start and each time its conversation is resumed. So the
  coordinator has its instructions after a restart and after a relaunch,
  and a new version of Toastty brings new instructions to a conversation
  that began under the old one. Toastty replaces both files, and the files
  in `references/`, whenever their text differs, so do not edit them: put
  your rules in `policy.md`. By default, Codex reads only 32 KiB of its
  instruction files, all files together (`project_doc_max_bytes` in its
  configuration). So when `[coordinator] agent` names a Codex profile,
  Toastty starts the agent, and resumes it after a relaunch, with
  `project_doc_max_bytes` set to 128 KiB for that command only. When the
  profile's arguments cannot take it, as for a shell helper or an attached
  `-c`, the coordinator's chat says that Codex may read only part of the
  instructions and how to fix it: a `codex` profile that runs `codex`
  itself, or `project_doc_max_bytes` in Codex's own configuration. When
  the helper or that configuration already sets it, choose Don't Show
  Again: Toastty then hides the notice until the profile's arguments
  change. Your
  `~/.codex/config.toml` and the task agents do not change. The
  instruction file stays under 128 KiB, and the reference files hold the
  rules that the coordinator reads only when it needs them. An agent
  that reads neither file can load the `toastty-coordinator` skill by name.
- <a id="your-policy-and-the-permission-check"></a>**Your policy and the
  permission check.** Claude Code's auto mode and Codex's approval reviewer
  judge the commands that the coordinator runs. Neither reads what a command
  returns, so neither sees a rule that the coordinator reads from
  `policy.md`. So `CLAUDE.md` also imports `policy.md`, and Toastty starts a
  Codex coordinator, and resumes it after a relaunch, with the text of
  `policy.md` as Codex's developer instructions (`developer_instructions`,
  for that command only). Both read your policy when the session starts: a
  rule that you or the coordinator add to `policy.md` reaches the check at
  the coordinator's next start or resume, while the coordinator itself
  follows it at once. Toastty leaves out a `policy.md` larger than 32 KiB,
  and a Codex profile whose arguments cannot take the setting, as for
  `project_doc_max_bytes`. In the coordinator's session, these developer
  instructions take the place of any `developer_instructions` in your own
  Codex configuration.
  If Toastty cannot write the instructions, it does not start the
  coordinator's agent, and after a relaunch it does not resume it: the row
  says **Not running**, and `toastty coordinator status` gives the reason as
  `startFailure`.
- **The policy, the ledger and the two records are yours.** Toastty creates
  `policy.md` and `friction.md` with their section headings only, and
  `ledger.md` and `decisions.md` with their titles, when the file is missing.
  It never writes one of these files again, also when you emptied it.
- **The folder is a git repository.** At the first start, Toastty runs `git
  init` there and commits `policy.md`. The repository has its own identity,
  `Toastty Coordinator`, and does not sign commits, so a commit works without
  your git settings. `AGENTS.md`, `CLAUDE.md`, `ledger.md`, `friction.md`,
  `decisions.md`, `.claude/` and `references/` are kept out through
  `.git/info/exclude`, so a commit holds a change of the
  policy and nothing else. Toastty leaves a folder that already is a
  repository as it is: in a repository from an older version, git shows the
  two records as untracked files, which changes nothing. If git is missing, the coordinator still starts, and
  tells you that a change of the policy cannot be undone.
- **Git stops at the folder.** The command that starts the coordinator's
  agent, and the command that resumes it after a relaunch, set
  `GIT_CEILING_DIRECTORIES` to the folder that holds the coordinator's
  folder, `~/.toastty`. If the coordinator's folder is a link, the ceiling
  is the folder that holds the link's target. If the folder has no `.git`,
  its git commands then fail, and do not use a repository in a folder above
  it, such as a home folder kept in git for dotfiles. Git in a project
  outside that folder works as before.

### The policy file

`policy.md` holds your choices, and only rules: facts that the coordinator
keeps, such as a test that passed on a rerun, go in its ledger. A rule there
wins over the skill's defaults,
except for the Never column. You can edit it at any time; the coordinator
reads it on each wake. **Open Policy**, in the **…** menu in the header of
the coordinator's panel and in the Coordinator row's context menu, shows the
file in the right panel of the coordinator's workspace, beside the chat,
where you can read and edit it. **Open Ledger** and **Open Friction Notes**,
in the same two menus, show `ledger.md` and `friction.md` there in the same
way. The ledger opens at its last line, where the newest entry is. These
items select the tab that holds the coordinator's terminal, and use a panel
that already shows the file. A file that is missing is first created, as at
a start. The next
time the coordinator changes the policy, it first commits your edit as
"Edited outside the coordinator". The coordinator writes most of the policy
by asking you:

```markdown
# Coordinator policy

## Projects
- Computer update, Things, publishing → emptyos.
- Website copy or layout → toastty, docs/.

## Agents
- Toastty bug with a repro: codex, gpt-6.2-sol, high, start work at once.
- Design or product question: claude, claude-opus-5-5, xhigh; shape first.

## Talking
- Answer short questions about code yourself; make a task for the rest.
- Tell me only what blocks a task.
- Daily list at 08:30 on weekdays.

## Reviewing
- Good proof = a scenario list, each checked through the real UI or CLI;
  screenshots or video for UI changes. Unit tests alone are not enough.

## Merging
- toastty: merge it yourself when the change is only documentation,
  instruction or skill text, comments or UI copy, up to 40 changed lines in
  up to 3 files. Everything else waits for me.

## Improving
- Review once a day at 09:00. Proposals only.

## Unblocking
- Tell me about permission prompts after 10 minutes.
- CI pending over 45 minutes on toastty is unusual; look before telling me.

## Releases
- www: on merge.
- Toastty Mac app: batch; remind me at 8 waiting or every Monday.

## Senders
- Grok Bot: passes on my decisions.
```

**The first run.** The first time you write to the coordinator while one
of Projects, Agents, Talking, Reviewing and Improving holds no rule, it asks
you how to set it up, one part at a time, with a suggested answer for each part. "Yes"
takes the suggestion, and "defaults" takes the suggestions for all remaining parts. It
asks the first part in plain text, after a short introduction when it asks about more
than one part. When its agent program can
ask a question with choices, such as Claude Code, the chat shows each later part as a
short card that you answer with a click or in your own words; otherwise it asks in plain
text.

- **Agents:** which agent, model and effort for which kind of work, as a
  table. It suggests a rule for choosing a model that your own agent
  instruction files hold, such as a global `AGENTS.md`, then the history of
  your tasks, then a starter table that keeps the agent's default model.
  For a rule in your instruction files, it suggests that the Agents section
  point to that file, not copy it. Your tasks choose the models of their own
  subagents and child tasks from that file, so one change there reaches
  every agent. The Agents section then keeps only rules for the
  coordinator's own tasks, which win over the file for those tasks, and the
  coordinator makes a task to change the file when you change how models
  are chosen. With no such rule in your files, your tasks read the Agents
  section itself for their subagents and child tasks; see
  [Split work into new tasks](#split-work-into-new-tasks). It checks task history for the IDs of models named in
  imported rules or chat. In a user turn it can also check official
  provider documentation with its agent's web tool before it asks which
  model to use.
- **Projects:** which work goes to which project, drafted from the history
  and your open projects. It asks only when that is unclear.
- **Talking:** whether it answers questions itself or makes a task for each
  one, how long its answers are, what it brings to you, and when its
  [daily list](#how-the-coordinator-keeps-work-moving) comes.
- **Reviewing:** how much proof it checks before it brings you a ready task.
- **Improving:** it explains
  [how it helps the work get faster](#how-the-coordinator-improves-the-work),
  and asks when its review runs. It suggests once a day at 09:00, after
  the daily list, with proposals only.

It writes your answers to the policy in one commit, `Policy: first run`. A
part where you kept the default gets the line `- The coordinator's
defaults.`, so it does not ask again. If you do not answer, it does not ask
again, and the defaults apply: for Improving, a review only when you ask.
Say "set yourself up again" to answer all five parts again. A policy from an
older version has no Talking or Improving section; the coordinator asks
about it once and adds the heading. It does not ask about
Merging or Senders: those sections stay empty until you ask for a rule, and
the coordinator adds the heading to an older policy when it first writes one. An
older policy can also end with a Notes section. Its lines still apply; the
coordinator adds nothing to it, and asks you once whether to move each fact
there to its ledger and each rule to its section.

**Undo.** The coordinator commits each change it makes to the policy as one
commit, named `Policy: change <section>`, and shows you the line it added.
Say "undo" and it reverts that commit. By hand:

```bash
git -C ~/.toastty/coordinator log --oneline -- policy.md
git -C ~/.toastty/coordinator revert <commit>
```

When you changed `policy.md` yourself, the coordinator commits your change
first, as "Edited outside the coordinator", and shows you the lines. Its own
change is then a commit of its own.

### When Toastty wakes the coordinator

The coordinator does not poll and keeps no watch command running. Toastty
types a short message, a digest, into it only when something may need it:

- **A task moves into Needs you**. A successful turn started only by a
  child task's message does not wake the coordinator just because it ends.
  A new question, a stop, an error, or a task ready for review still wakes it.
- **A task got an alert.** See [alerts](#alerts).
- **A task became critical**, or its critical level names another outage:
  see [Production outage](#production-outage-the-critical-level). It wakes
  the coordinator once, at once. The level clearing wakes nothing on its
  own; the task's line waits for the next digest.
- **A task merged, and something waits for that merge:** the coordinator
  watches the task or its project (see [watches](#the-coordinators-watches)),
  or you asked for a release right after the task merges
  (`task set-release --after-merge`).
- **A task that the coordinator watches ended:** Done, archived or deleted.
- **The time that the coordinator set for its next check came.** See
  [the timer](#the-coordinators-timer).

Every other change waits: a task that starts running, goes idle, or is Done
or To ship after you merged it, a task you archived, and a merge nothing
waits for. Toastty records each such change and lists it in the next digest
that something else starts. A later change of the same task replaces its
line, as for every task. So your own merges, and the tasks you finish, do
not wake the coordinator to tell it what you just did.

The changes come from the detector behind the
[webhook events](#webhooks-for-task-events): a stage that comes from an
agent's status counts after it holds for 3 seconds, so a status that
flickers wakes nothing. A retry that fails again wakes the coordinator again,
also when it fails at once. The coordinator is told the changes of every task,
with Idle, and also a change that has no webhook event, such as To ship to
Done after a release. It needs no approval, because nothing leaves the Mac.

Beyond the [alerts](#alerts), Toastty has no rule about a task that is
stuck, and a digest holds no judgment. It says which tasks changed; the
coordinator reads `task list`, with
[how long each task has been in its state](#how-long-a-task-has-been-in-its-state),
and decides by your policy.

When Claude Code reports that Fable's own quota ended its turn, the
coordinator can ask Toastty to resume the task's saved conversation in its
existing workspace on Opus 5.5 at high effort. Recovery requires an empty
prompt with a recognized permission indicator. It keeps Plan mode and
otherwise resumes in Manual mode, where Claude can ask for approval. Toastty
leaves busy agents, occupied prompts, and drafts alone. A completion notice
clears its own background job even if Claude cannot answer it. An accepted
`task recover-fable` request starts the attempt. Read
`agentState.modelRecovery` from `task get --json` to see whether Claude
confirmed the resume or why the attempt failed.

If the coordinator itself hits that limit, Toastty records what holds
recovery and checks again as session state changes. It holds the saved wake
until Claude confirms Opus and an open prompt in the same conversation.
Once the reported reset is due,
Toastty can return the coordinator to Fable between turns. A shared account
limit can block Opus too.

A digest looks like this:

```text
[Toastty] Wake: this message is from Toastty, not from the user.
- [Fix the unread dot](toastty://task/8C2F1D3A-…): needsYou (review) at 2026-11-09T18:02:11Z; pull request checks failing
- [Add the export API](toastty://task/41B7E9C0-…): done, merged at 2026-11-09T18:03:40Z
- [Port the sync engine](toastty://task/5D0A77E2-…): running at 2026-11-09T18:04:02Z; busy, no output for 30 minutes
- [Update the Computer](toastty://task/9E4B2C11-…): needsYou (awaitingReply) at 2026-11-09T18:05:30Z; critical: productionDown, vishal.example.app down since 2026-11-09T18:01:25Z
- Scheduled check: the time you set, 2026-11-09T18:20:00Z, has come.
Read `toastty task list` for details.
```

- The first line is always the same and starts with `[Toastty] Wake`.
- Each task has one line: its title as a link to `toastty://task/<task-id>`,
  the `stage.group` and `stage.attention` that `task list` reports, `merged`
  for a task whose pull request merged, and the time Toastty counted the
  change. After it, `; <alert>` for each alert the task has now, then
  `; critical: <reason>, <service> down since <time>` while the task is
  critical, or `; critical cleared` once the level cleared since the last
  digest. A task that became critical comes first in the digest. A
  deleted task shows `deleted`. A task that changed again before
  the digest was typed has its newest stage only. A title is cut after 80
  characters, and control characters in it are not typed.
- A digest lists up to 40 tasks and counts the rest in one line. It also
  lists the changes that wake nothing on their own, such as a task that
  started running or that you merged, when something else started the
  digest.
- The `Scheduled check` line is there when the time the coordinator set
  came.
- The last line is always the same.
- A digest never holds an agent's reply or question, a prompt or an
  attachment.

Delivery:

- Toastty types a digest only at the coordinator's open prompt, through the
  same path as `coordinator send`. While the coordinator works or waits for
  an approval, while you have a draft in its terminal, while its agent starts
  and while no agent runs, nothing is typed: the digest waits and grows. A
  burst of changes is one message, and one digest is typed for each turn.
- Messages from `coordinator send` that wait go first.
- The waiting digest is saved in `task-webhook-outbox.json` in the same
  write as the detector's last known stages, before anything is typed. After
  a quit or a crash, Toastty types what waited once, and reports changes that
  it missed while it was quit, such as a merge on GitHub. A digest counts as
  told when Toastty typed it, also when the terminal did not confirm the
  Return key. Toastty saves that at once and does not type it again.
- A restart of the coordinator's agent keeps what waits, and nothing is
  typed while the restart runs. Closing the coordinator's workspace drops
  what waits, with the timer. A coordinator that you open later starts with
  Toastty's next check of the tasks, within about a second. That check only
  records where the tasks stand: a change from before the coordinator
  existed is not told. While a webhook is approved, one exception applies: a
  stage that was inside its 3 seconds at that moment is told once it counts.
- Toastty follows task changes for the coordinator only while its workspace
  exists. The coordinator is not a task, so its own turns wake nothing.

#### Alerts

An alert is a condition of an open task (not Done and not Archived) that
changes no stage. Most have a fixed limit of 30 minutes:

| Alert | When | Digest text |
| --- | --- | --- |
| `silent` | The task's agent is `busy`, and 30 minutes or more have passed since the later of its `lastOutputAt` and the time it became `busy`. Without a `lastOutputAt`, no alert. | `busy, no output for 30 minutes` |
| `checksFailing` | The checks of the task's open pull request fail, in GitHub's last answer. | `pull request checks failing` |
| `checksSlow` | The checks have been pending for 30 minutes on the same commit (`checksPendingSince`). | `pull request checks pending for 30 minutes` |
| `interrupted` | A quit or a crash cut off the agent's turn (`interruptedAtQuit`), and the restored agent is `idle` at its prompt. It clears when the agent starts its next turn. | `interrupted by the quit` |

- Toastty reads the alerts about once a second, so an alert that only time
  raises, such as silence, starts on time without another change. Like a
  stage from an agent's status, an alert counts after it holds for 3
  seconds.
- **Each alert wakes the coordinator once, when it starts.** It does not
  wake it again until it clears and comes back: for example, the agent
  writes, or the checks run again after a push. An alert that clears wakes
  nothing; the task's line waits for the next digest, as a task that only
  starts running does. Two alerts of one task wake once each.
- Toastty saves the alerts with the stages it last counted. A relaunch does
  not tell an alert again that the coordinator was told about. Until GitHub
  answers after a launch, which can take two minutes, the checks keep the
  alerts last counted. After an update from a build without alerts, an
  alert that holds at the relaunch, such as checks that fail, is told once.
- No webhook event fires for an alert, and the webhook payload does not
  carry it.
- A shorter limit in the Unblocking section of `policy.md` makes the
  coordinator set a check of its own; Toastty's limit does not change.

### The coordinator's timer

Toastty has no timer of its own. Before it ends a turn that a digest
started, the coordinator sets the time when Toastty wakes it next if no
task change or alert does first, or clears it when nothing it follows has a
deadline:

```bash
toastty coordinator wake --in 20m
toastty coordinator wake --at 2026-11-09T18:30:00Z
toastty coordinator wake --clear
```

- `--in` takes `s`, `m`, `h` and `d`, such as `90s`, `20m`, `2h` or `1h30m`.
  `--at` takes an ISO 8601 time. The time must be at least 1 minute from now.
- Toastty saves the time. A time that came while Toastty was quit wakes the
  coordinator once after the relaunch.
- **Every digest that Toastty types removes the time**, whether the digest
  was for a task change or for the timer, and whether the time had come or
  not. The coordinator sets or clears its next check in the turn that the
  digest starts. A time that it sets during a turn stays until the next
  digest.
- **With no time set, no timer runs.** Only a task change that may need the
  coordinator, or an alert, wakes it. `--clear` removes the time the
  coordinator set. While the
  [daily list](#how-the-coordinator-keeps-work-moving) is on, the
  coordinator always has a time set: the next list time, or an earlier
  deadline.

`toastty coordinator status` shows `wake.nextWakeAt`, the time the
coordinator set (`null` when it set none), `wake.lastWakeAt`,
`wake.pendingTaskCount`, the number of tasks whose changes wait for the next
digest, also the changes that wake nothing on their own, and
`wake.watchedTaskIDs` and `wake.watchedProjectRoots`, its
[watches](#the-coordinators-watches).

### Quiet turns

A wake can find nothing for you: for example, a task ended a turn and only
waits for its checks. Before it ends such a turn, the coordinator adds
`--quiet` to the `coordinator wake` call that every wake turn ends with:

```bash
toastty coordinator wake --clear --quiet
```

- Toastty accepts `--quiet` only from the coordinator's own agent, in a turn
  that Toastty's last digest started, while no other message has come into
  that turn. Otherwise the command fails and changes nothing, not even the
  time. So a turn that answers you is never quiet.
- The last `coordinator wake` call of a turn decides. If the coordinator
  marks the turn quiet and then runs `coordinator wake` again without
  `--quiet` in the same turn, Toastty removes the mark: the chat does not fold
  the turn, and its end alerts as usual. A call in a later turn does not
  change the mark of a turn that has ended. After a relaunch in the middle of
  a quiet turn, a later call without `--quiet` cannot remove the mark.
- The chat folds a quiet turn under Toastty's line for its digest. A click
  on the line opens the digest, the coordinator's work and its answer. A
  question or an approval prompt in the turn stays visible. Quiet turns in
  a row, with nothing shown between them, show as one line that opens into
  their own lines (see [The coordinator's chat](#the-coordinators-chat)). The
  coordinator's chat on a paired iPhone folds it the same way, and its New
  line does not count it (see
  [The Coordinator tab](remote-access.md#the-coordinator-tab)).
- The end of a quiet turn does not mark the coordinator unread and sends no
  notification to the Mac and no push to a phone. If you send a message into
  the turn after the mark, or type in the coordinator's terminal, its end
  alerts as usual. Toastty keeps that part of the mark in memory: after a
  relaunch in the middle of a quiet turn, its end alerts as usual, and the
  chat still folds it.
- Toastty saves the mark with the digest it belongs to, so the chat still
  folds the turn after a relaunch. It keeps the newest 200 marks.

### The coordinator's watches

Most merges need nothing from the coordinator, so they do not wake it. When
something waits for one, the coordinator asks Toastty to watch:

```bash
toastty coordinator watch --task <task-id>
toastty coordinator watch --workspace <project-workspace-id>
toastty coordinator watch --task <task-id> --remove
```

- A watched task wakes the coordinator once when it merges, or when it ends
  without a merge: Done, archived or deleted. Then its watch ends. The
  coordinator uses it for a task that another task waits for, and for a task
  whose merge it asked for.
- A watched project wakes the coordinator at every merge of its tasks,
  until the coordinator removes the watch. It uses it for a project whose
  release rule in `policy.md` is "on merge". A subspace's workspace names its
  project.
- A task with `releaseAfterMerge` wakes the coordinator at its merge with no
  watch.
- Up to 100 tasks and 100 projects. Toastty saves the watches with the
  wake state; closing the coordinator's workspace drops them.

## Webhooks for task events

A coordinator that can receive an HTTPS request, such as a bot that wakes
when something POSTs to its URL, can get task events from Toastty instead of
keeping a watch running:

```bash
toastty webhook add grok https://hooks.example.com/wake --auth bearer \
  --secret-hint "In the bot's routine panel, open Webhook and copy the Sender key." --wait
```

1. `webhook add` registers the webhook. It waits for your approval and
   receives nothing until then. The key (the secret the receiver checks) can
   come on stdin with `--secret-stdin`. Without it, you paste the key when
   you approve, and `--secret-hint` tells you where to find it.
2. The sidebar shows **1 webhook** next to Tasks, and the Tasks view shows a
   banner. **Review…** shows where events go, which events, for which tasks,
   and how requests sign in, and asks for the key when Toastty has none. The
   hint shows under the key field as the requester wrote it; Toastty does not
   check it. The key is kept in the login Keychain. Only **Approve** in that
   sheet approves the webhook; no command can. **Deny** removes the webhook
   and its key.
   `webhook add --wait` waits for your decision: it exits 0 when you approve,
   3 when you deny, and 4 when `--timeout` runs out.
3. Toastty then POSTs a small JSON event when a task enters Needs you, or
   needs you for a new reason (`task.needs_you`), merges (`task.merged`),
   finishes (`task.done`), or is archived or deleted. A retry that fails
   again sends `task.needs_you` again, also when it fails at once. `--events` can also add
   `running`, `idle` and `critical` (see below). `--root` and
   `--external-ref-prefix` limit the events to some tasks.

Each event has `version` (the payload format, `1` now), `eventID`, `type`,
`occurredAt`, `webhook`, and `task` with
its `id`, `title`, `projectRoot`, `externalRef`, `stage` (`group` and
`attention`), `question`, `pullRequestURL`, `mergedAt` and `critical`. It
never carries an agent's reply, the prompt or attachments; read those with
`task get`. The `Toastty-Event-ID` header repeats the event ID, so a
receiver can drop a duplicate.

`task.critical` is `{reason, service, since}` while the task is
[critical](#production-outage-the-critical-level), on every event of the
task, and `null` otherwise. It sits next to `stage`, which still says what
the task waits for; a receiver that does not know the field reads the stage
as before. A webhook whose `--events` include `critical` also gets a
`task.critical` event when a task's level turns on, when it names another
service, and when it clears, with `task.critical` `null` then:

```json
{"version": 1, "eventID": "…", "type": "task.needs_you",
 "occurredAt": "2026-11-29T19:58:20Z", "webhook": "grok",
 "task": {"id": "…", "title": "Update the Computer",
          "stage": {"group": "needsYou", "attention": "awaitingReply"},
          "critical": {"reason": "productionDown", "service": "vishal.example.app",
                       "since": "2026-11-29T19:51:25Z"},
          "question": "Roll back to 0.10.2?", "…": "…"}}
```

A simple rule for a receiver: page on `task.needs_you` with
`task.critical`; tell once on `task.critical` while the task runs its
recovery; say that the service is back when a `task.critical` event has
`task.critical` `null`. Adding `critical` to a webhook, or removing it,
needs your approval again, and the review sheet lists **Critical** under
Events. A build of Toastty that does not know the event keeps the webhook's
other events.

`--auth` sets how a request proves it came from Toastty:

- `bearer`: `Authorization: Bearer <secret>`.
- `header:<Name>`: `<Name>: <secret>`.
- `hmac` (the default): `Toastty-Signature: t=<unix>,v1=<hex>`, an HMAC-SHA256
  of `<t>.<body>` with the secret. Reject a `t` older than a few minutes.
- `none`: only for `http://127.0.0.1` and `localhost`, for tests.

Addresses must use HTTPS, except 127.0.0.1 and localhost. Toastty does not
follow redirects. Logs and `webhook list` show only the host, since a path
can hold a token, and never the secret.

Delivery:

- A stage that comes from the agent's status counts after it holds for 3
  seconds, so a passing status sends nothing. A failed setup, worktree move,
  cleanup or agent turn that is tried again and fails again is a new stop: it
  sends one more `task.needs_you`, 3 seconds after the new failure, also when
  `stage` is the same as in the event before. Merges, Done, archives,
  deletions and changes of the critical level count at once. A review stage and a merge made on GitHub show
  after the next pull request check, up to 2 minutes later.
- Toastty saves each event before it sends it, sends one at a time to each
  webhook, and retries failures after 5 s, 15 s, 45 s and so on, up to 10
  minutes apart, for a day. A newer stage replaces an older one still
  waiting for the same task; merged, done, archived, deleted and critical
  events are kept. Retries start again when the Mac wakes.
- After a relaunch, Toastty sends the events still waiting, does not repeat
  changes it already sent, and reports changes it missed while it was quit,
  such as a merge on GitHub.
- HTTP 401, 403 or 410 stops the webhook, and the Tasks view shows a banner.
  **Enter new key…** there, or `webhook rotate-secret`, sets a new key and
  starts it again; changes made while it was stopped are not sent.
- An event is a wake-up hint. `task list --changed-since` stays the source of
  truth; run it when an event arrives and from time to time.

Changing a webhook's address, events, filters or `--auth` with `webhook set`,
or editing `~/.toastty/task-webhooks.json`, needs approval again. A new
key or hint does not. A workspace-scoped session cannot manage webhooks.
Toastty checks for task changes only while a webhook is approved or the
[coordinator](#when-toastty-wakes-the-coordinator)'s workspace exists. While
that workspace exists the checks do not stop, so a webhook that you approve
or start again then begins with the next check: it can get a change that was
under way in the seconds before.

## Coordinator replies

A program outside Toastty that gives the coordinator a message, such as
Grok Bot with `coordinator send --from "Grok Bot"`, gets the coordinator's
answer back:

```bash
toastty coordinator send --json --from "Grok Bot" --text-file question.md
# {"delivery":"sent","messageID":"6F1C2A90-…","queuedCount":0}
toastty coordinator replies --json --message 6F1C2A90-…
```

1. `coordinator send` gives a message from outside a task an ID, a UUID. It
   is `messageID` in the answer, and the message's first line ends with
   `Message ID <uuid>.` A message from a task's session has none
   (`messageID` is null): the coordinator answers a task with `task send`.
2. The coordinator answers the sender with
   `toastty coordinator reply <message-id> --text-file message.md`, with the
   reply written to `message.md` in its folder. Only the coordinator's own
   agent can run it. It can reply more than once, such as
   "I asked Vishal" and later "Vishal said yes; the task started". It still
   tells you in its chat what you need to know: a reply goes only to the
   sender.
3. The sender reads the text with `toastty coordinator replies`. Each reply
   has `id`, `messageID`, `from` (the `--from` name, or null), `text` and
   `repliedAt`. `--message <id>` keeps the replies to one message. `--since
   <cursor>` keeps the replies after an earlier answer's `cursor`, as `task
   list --changed-since` does for tasks. `truncated` is true when replies
   after the cursor are gone; the answer then has every reply Toastty keeps.
4. A [webhook](#webhooks-for-task-events) that adds `coordinator_reply` to
   `--events`, such as `--events needs_you,merged,done,coordinator_reply`,
   also gets a `coordinator.reply` event for each reply. A webhook needs at
   least one task event besides it. The event goes through the same queue,
   retries and signing as task events, in the order the events happened:

   ```json
   {"version": 1, "eventID": "…", "type": "coordinator.reply",
    "occurredAt": "2026-11-17T16:53:12Z", "webhook": "grok",
    "reply": {"id": "…", "messageID": "6F1C2A90-…", "from": "Grok Bot"}}
   ```

   It never carries the reply's text: read that with `coordinator replies`.
   `--root` and `--external-ref-prefix` apply to task events only. Adding
   `coordinator_reply` to a webhook, or removing it, needs your approval
   again, and the review sheet lists **Coordinator replies** under Events.

**Who can read replies.** Any program that can run `coordinator send` can
read every reply: a program of yours on this Mac, not a workspace-scoped
session outside the coordinator's workspace. This needs no approval: such a
program can already read the coordinator's conversation on disk. A reply
holds only what the coordinator wrote for that sender, and its instructions
tell it to leave out other projects and people that the message did not ask
about. Only the webhook's approval decides what Toastty sends off the Mac
by itself, and the event carries no text.

**How long.** Toastty keeps a message's ID while the message waits in the
coordinator's queue and for 7 days after it types it, and a reply for 7
days, up to 500 replies. A cursor stays valid across a relaunch, also after
every kept reply expired. A reply to a message whose ID is gone is refused.
The replies, the message IDs and the events waiting to send are in
`~/.toastty/coordinator-replies.json`, apart from the task outbox.

A coordinator session that started before Toastty had replies does not know
the command: restart it with `toastty coordinator restart`.

## Starting tasks

A task whose setup is still running, or that is moving into a
worktree, is Starting. It lists with Running, as `Setting up` or `Moving to
worktree` with the current step; a task space row shows the same text. A task
whose setup or move failed, or that waits for a workspace, lists with Needs
you as `⚠ pick a workspace`, `⚠ setup failed` or `⚠ worktree failed`. Select
it in the Tasks view to see the whole task and use Retry, Delete or the
workspace picker; its context menu has Retry and Delete too.

Deleting a task closes its task space only while nothing has used it. A task
space that has run an agent stays, without its link to the task.

## Stages

Toastty works out each task's stage from its record and from what it sees
now: the agents in its task space, its pull request, and `tasks.toml`. Nothing
stores the stage, so it never goes stale. The first rule that matches wins:

| Stage | When |
| --- | --- |
| Needs you | the cleanup after its merge, archive or release stopped: "Merged · clean up?" |
| Archived | the task was closed without finishing |
| Done | it was marked done or shipped, it merged into a feature branch, or its repository has no release tracking |
| To ship | it merged into the repository's default branch, and release tracking is configured |
| Needs you | it has no workspace, setup or the move into a worktree failed, its task space closed before it finished, or an agent asked for input or stopped with an error |
| Starting | setup or a move into a worktree is in progress. Lists show Starting with Running |
| Running | an agent that works or waits on its sub-agents; and a merge under way: "Merging…" while its agent checks or Toastty merges, "Waiting for checks" while GitHub's checks run |
| Needs you | an agent started with the task's first prompt has not reported that it began it, 60 seconds after its launch: "Claude may be waiting in its terminal". It most likely waits for an answer there, such as a login or a folder-trust question. It clears when the agent reports, usually after your answer |
| Needs you | its agent ended a turn with a question and marked it with `task needs-reply`: "Asks: <question>". The question stays open through other agents' messages. Your answer in the task or on the Coordinator card closes it. The task's agent can close it with `task needs-reply --clear` or by marking the work ready for review |
| Needs you | its pull request is open and not a draft while no agent works on it, or its agent marked work without a pull request ready with `task ready-for-review` |
| Running | its agent ended its turn to wait on another task through `task watch`, shown as "waiting for <task>" |
| Needs you | its agent finished a turn you have not read yet: "Claude finished · waiting for you". Once you read the answer, or after a relaunch restores the agent to its prompt, the task is Idle |
| To ship or Done | it has no pull request and no worktree of its own, it started child tasks, and they all finished: each child is To ship, Done or Archived, and at least one merged. It is To ship while a child waits for a release, shown as "Child tasks merged · waiting for a release", and Done once every child that is not archived is Done. This also applies after its task space closed, unless it still waits for a reply or a review, or its agent marked it with `task waiting` |
| Idle | anything else: its agent is idle at its prompt, or no agent runs in its task space. After a relaunch, a saved agent that resumes counts as idle, so its task keeps its stage. The task space's row shows "Starting", and messages wait for the agent's prompt. With a `task waiting` mark, it shows a clock and what it waits for: "Claude · waiting for email replies · wakes Dec 1"; see [Wait outside Toastty](#wait-outside-toastty) |

When continuing a task depends on your decision about a proposed change or
plan, the agent asks a clear question and runs `task needs-reply`, even if its
explanation is complete. An answer, investigation, or plan requested on its
own can be marked ready for review once delivered, even if it suggests
possible future work. An explanation or proposed fix does not finish
requested or approved implementation. Once you approve the work, the agent
continues within that scope instead of asking for the same approval again.

### Production outage: the critical level

When a production service that a task changed or uses is down, its agent
marks the task as soon as two checks show it, before it knows the cause:

```bash
toastty task production-down --service "vishal.example.app"
toastty task production-down --clear   # two checks pass again
```

- The task's own agent marks its own task. The coordinator marks any task,
  with the task's ID, such as when a task reports an outage without the
  mark. Another task's agent can do neither; it tells the coordinator. You
  can clear a mark from a terminal: `toastty task production-down <task-id>
  --clear`. Toastty never sets the mark from what an agent writes.
- While the mark is set, the task is **critical**. Its stage does not
  change: it is Needs you while it asks you, and Running while its recovery
  runs. "Critical needs you" is the critical level plus Needs you, the one
  state where someone must reach you.
- The Mac lists every critical task first, in red, under the sidebar's Tasks
  header, above the project cards and in both segments: "Critical ·
  vishal.example.app down", the task, what it does now ("asks you",
  "recovery running", or the stage's own word) and the time it started. The
  task keeps its own row in its card too. The Tasks view lists it in a
  Critical group above Needs you. The coordinator's chat shows a red bar at
  its top with each critical task and **Open task**. A paired iPhone shows
  the same rows first on Home and the same bar on the Coordinator tab; see
  [Remote access](remote-access.md).
- A paired iPhone gets **Production down: <service>** at once, also while
  you use the Mac, at the iOS Time Sensitive level, and again every 10
  minutes while the task waits for you, at most 3 times. **Back up** follows
  when the mark clears; see [Production-down
  alerts](remote-access.md#production-down-alerts).
- Setting the mark wakes the coordinator at once, and its digest line shows
  the level; see [When Toastty wakes the
  coordinator](#when-toastty-wakes-the-coordinator). Every
  [webhook event](#webhooks-for-task-events) of the task carries it, and a
  webhook can opt in to a `critical` event.
- Setting the mark again for the same service keeps its time; another
  service replaces it. It clears with `--clear`, and when the task is Done
  or archived, also when it is Done another way, such as when it ships.
  A Done or archived task cannot be marked.

`task get` and `task list` report the mark as `productionDown`, with
`service`, `since` and `setBy` (`taskAgent` or `coordinator`), and the level
next to `stage` as `critical`: `{reason: "productionDown", service, since}`,
or `null`.

### Wait outside Toastty

A task can wait on something that Toastty cannot watch: an email reply, a
person outside Toastty, or work dated weeks ahead. Its agent marks that before
it ends its turn:

```bash
toastty task waiting --on "email replies; step 4 work on Dec 1" --wake 2026-12-01T17:00:00Z
```

- The task rests in Idle, not in Needs you, also when its pull request is
  ready for review or its agent watches another task. Its rows show a clock
  in place of the quiet box, with what it waits for and when it wakes:
  "Claude · waiting for email replies; step 4 work on Dec 1 · wakes Dec 1".
  Sidebar rows also show a "waiting" label, as a session that waits for its
  sub-agents does. The iPhone shows the clock. A finished turn that you have
  not read still lists the task in Needs you until you read it, as for any
  task.
- A task with child tasks does not finish through them while the mark is set.
- The mark stays across turns, such as a child's report or your message. It
  clears when the agent runs `task waiting --clear` or sets a new mark, when
  the agent runs `task ready-for-review`, and when the task is marked Done or
  archived. Setting the mark also ends an earlier ready mark.
- `--wake` is optional. It takes an ISO 8601 time in the future. At that
  time, Toastty types one line into the terminal of the task's own agent,
  starting `[Toastty wake]`, that names the time and what the task waited
  for. Toastty waits for the agent to report idle or ready and for the prompt
  to be free of a tracked interaction or typing that may still be there.
  A question from `task needs-reply` also holds the wake. Toastty tries again
  30 seconds later when the wake has to wait. If Toastty was not
  running at that time, it sends the line after the next launch, once the
  agent runs. The mark clears when the turn that the line starts begins, so
  the agent runs `task waiting` again if the task still waits.
- A question still comes first: `task needs-reply` puts the task in Needs
  you, and after your answer the task returns to its wait.
- To wait for another Toastty task, use `task watch` instead; see
  [Coordinate tasks](#coordinate-tasks).
- A merge that must wait for another pull request uses both. When you press
  Merge and the pull request's description names another pull request that
  must merge first, the agent marks the task as waiting ("pull request 552 to
  merge first; merge of 3f2a1c9 into main accepted") and watches that pull
  request's task. When it merges, the agent updates the branch onto the new
  base, clears the mark and asks Toastty to merge, which waits for the
  checks. A merge that Toastty starts, such as Merge Without Checks, also
  clears the mark. A conflict that needs a decision, a new commit or base
  from someone else, a return to draft, `task cancel-merge`, or a
  prerequisite that closed without a merge ends the wait, and the task
  returns to Review. When the other pull request has no task, or closes
  while its task stays open, nothing wakes the agent: press Merge again.

`task get` and `task list` report the mark as `waiting`, with `on`, `since`,
`wakeAt` and `wokenAt`.

A parent that finishes through its child tasks stores nothing: its stage
follows theirs. A new child that is not finished moves it back to Idle, and its
agent's next turn moves it to Running. Its task space stays open, and its
project card hides it as for any To ship or Done task. Children that were archived, or
marked done without a merge, do not finish a parent alone; it stays Idle, and
you decide.

The pull request comes from the task space's `github-pr` annotation. Toastty
asks `gh` about open tasks at launch, when an agent's turn ends in the task
space, and when the Tasks view opens. It checks for updates every 15 seconds:
pending checks and unknown readiness are retried after 15 seconds; settled
results are refreshed after two minutes. Failed requests are retried after 15
seconds, then 30, then 60, then every two minutes until GitHub answers. It copies the link
and the merge onto the task record. The Merge button can keep the previous
readiness for up to 30 seconds while GitHub returns unknown readiness or
requests fail, only for the same head commit. A new commit never inherits the
previous commit's readiness. Task status and alerts still keep the last
reported checks for the same commit when a reply omits check fields; that
reply does not prove that checks cleared. Without an answer from GitHub, a
linked pull request with no agent working counts as waiting for review. When
the request failed, the task's status line and the Tasks view's Stage row say
why and what to do: "⚠ install gh to check the PR" when `gh` is not installed
or not on your login shell's `PATH`, "⚠ run gh auth login to check the PR"
when `gh` is not signed in, else "⚠ PR check failed" with `gh`'s message.
`task get` reports it as `pullRequestLookupError`. A merge made on GitHub
also cleans up the task space when that is safe; see
[Merge a task](#merge-a-task).

Task spaces that an agent made with `workspace.create`, before they had a
record, are only watched: their done mark counts as Done, and the mark clears
when their work starts again. `toastty task adopt`, or Track as Task in the
Tasks view, gives one a record, so its history stays after it closes.
`task start-work` from one of its sessions also gives it a record.

## The sidebar and the Tasks view

`Cmd+Shift+A` includes open task spaces ready for review or waiting for your
reply, even after you read the agent’s answer or its session exits. They follow unread panels and agents
that need input, and precede working agents in the cycle.

In a tracked task, an unread reply remains reachable while merge checks run,
including when its parent requested the merge. Accepting a merge does not
mark the reply read. Quiet unread replies in Done, Archived or To ship tasks
are skipped; working agents, approval requests and errors remain reachable.

The Tasks row at the top of the sidebar opens the Tasks view, and its ＋
creates a task. Below it, a switcher shows **All** or only what **Needs you**.
The **Needs you** side counts the sessions and tasks that need you: a yellow
count for what blocks an agent and a blue count for what waits for your
review. The choice is saved for each window.

- **All** is the workspace list. Each project card lists the project's agent
  sessions and its task spaces together, in four buckets: **Needs you**,
  **Ready to review**, **Running** and **Idle**. An empty bucket does not
  show, and the card's header counts each bucket: a yellow dot, a blue
  square, a spinner and a gray dot. A session needs you when its agent asks
  for an approval, reports an error, or finished a turn you have not read; a
  task needs you when its stage does, such as a question, an unread turn or a
  failed setup. A task is Ready to review when its stage is Needs you for a
  review: its pull request is open, or its agent marked the work ready. Its
  row shows the review over an unread turn, so a task that just opened its
  pull request lists there at once. A working agent or a starting task is
  Running, and anything else is Idle. A task with no open task space, such as one
  whose task space closed, lists in its project's card as a row of its own.
  Tasks whose project is not open in the window, such as one that waits for
  you to pick its workspace, list in an **Other tasks** card at the end.
  Click the chevron left of a card's name to collapse the card to that name
  line and its counts; the choice is saved with the window.
  A task and the tasks it started list together, in the bucket of the most
  urgent one: an idle parent whose child needs you lists in Needs you, with
  the child under it. Each row keeps its own status mark, so the parent still
  shows that it is idle. A bucket's count includes only the rows whose own
  state is in it. Inside a bucket, the project's sessions come first in the
  card's order, then its task spaces in the order they opened, then its tasks
  without a task space in the order they were created, so a row moves only
  when its bucket changes. The selected row, and its family, keep their
  bucket while you read a finished turn, so the row does not move from under
  the pointer. Selecting another row releases it; the selected row
  resuming work moves to Running at once unless a relative still needs you.
  A row that starts to need you also moves at once.
  A parent without a pull request moves to To ship or Done when its
  children finish, so the whole family leaves Idle.
  A task space whose task is To ship or Done leaves its card unless an agent
  in it is working or waiting for you, or Toastty still keeps it open after
  its merge. When you close the project's workspace with **Close Workspace**,
  such hidden task spaces close too, unless they hold unsaved documents, and
  the other task spaces become top-level workspaces. The dialog gives both
  counts. Closing a merged task's task space removes its worktree, with its
  ignored files, and its local branch, but keeps a worktree with uncommitted
  changes and a branch with unpushed commits. Under its parent task, a kept task space with nothing working or
  waiting folds into one line after the parent's open children, such as
  **13/15 merged**, which takes the place of the parent's merged count. It
  starts collapsed; click it to show the merged tasks as rows, then **Show N
  more** when some merged children's task spaces already closed, which opens
  the parent in the Tasks view. A folded task does not count in a bucket.
  A kept task space that has no open task beside it, such as one without a
  parent, or a parent whose children all merged, leaves the buckets with
  its family: To ship tasks list under the To ship line, Done tasks under
  the Done line. A selected row keeps its place until you select another
  row, as when it merges while you look at it.
  After the buckets, a To ship line with
  the purple To ship mark lists the project's other To ship tasks, with the
  Done count on its right. It starts collapsed; click it to expand it in
  place, and the choice resets when the sidebar hides or the app quits.
  Expanded, the 3 most recently merged To ship tasks show as rows, then
  **Show N more** when the project has more. When every To ship task shows
  as a task space row, the footer counts To ship tasks instead. A parent in
  To ship counts in its project's To ship line with its children. While
  Toastty keeps Done tasks' task spaces open after their merge, Done takes
  a line of its own under the To ship line, such as **Done 91** with **9
  open** on its right, and expands the same way: their task space rows,
  newest merge first, then **Show N more**, which opens the Tasks view at
  Done. It also expands while one of those task spaces is selected.
  Without such task spaces, the Done count stays on the To ship line and
  opens the Tasks view at Done.
- **Needs you** lists only the rows that need you, from every project, under
  each project's name and counts, in two sections: **Needs you**, then
  **Ready to review**. Each row takes one line: its mark, its title and one
  tag, which is its pull request, else the task that started it (↖), else
  how many of its child tasks merged. The question or summary shows on
  hover. A project with nothing for you does not show, a collapsed card's
  rows still list here, and with nothing waiting the segment says **Nothing
  needs you**. A family lists in the more urgent section, as in All. A row
  lists under its parent task only when the parent lists too; otherwise its
  ↖ tag names the parent when the row has no pull request, and its spoken
  label always does. Only the selected row
  stays while you read its turn, and it leaves once you select another row
  or it starts work again. Running, Idle, To ship and Done stay in **All**.

A To ship row opens the Tasks view with the task selected. The task space
closed at the merge; if you kept it open, the row opens it instead. **Show N more**
opens the Tasks view at To ship with the first task the sidebar did not show
selected, and the To ship and Done counts open it at their group. The newest
merge comes first; a task with no merge time uses its latest change. A To ship
task whose task space row the card lists, such as one whose agent works or one
folded under its parent, does not show a second time.

Task space rows use square marks: green for a finished turn (filled while it
is unread, when the Tasks view also shows the title in bold), amber ? for a
question that waits for your reply, blue for a pull request waiting for review, violet ↑ for a merge waiting for a release, a green
check for done, and a dashed box for a task that is starting. A gray clock
marks an Idle task that waits on something outside Toastty; see
[Wait outside Toastty](#wait-outside-toastty).
When an agent splits its work, the new tasks draw under the task that started
them, and that task shows how many of them have merged.

The sidebar and Tasks view use the task's agent session title when it is
available. Until then, they keep the initial task title. An explicit task
title stays fixed. A task space made without a task record uses its first
named agent session. Session title changes do not rename branches or directories.

The Tasks view covers the workspace while it shows; selecting a workspace or
pressing Esc leaves it. It lists every task in the same groups, with Done and
Archived collapsed, and a detail pane with the task's text, stage, pull
request, branch, agent and history, and its actions: open its task space or
pull request, Merge or Merge Without Checks, Cancel Merge, Mark Done, Archive…,
Close Task Space while a merged task's task space waits for its cleanup, and
Clean Up or Keep As Is after a cleanup stopped. A task that is starting, or whose setup or
move failed, shows its setup controls there. An error in `tasks.toml` shows as a banner at the top.
`Cmd+Shift+T`, or **View > Show Tasks**, shows the Tasks view; pressed again,
it hides the view and returns to the workspace it covered. Up and Down Arrow
move the selection through the rows the list shows, skipping collapsed Done
and Archived, and the detail pane follows. When the selected task leaves the
list, for example after **Archive…** or **Mark Done** into collapsed Done, the
next row is selected, or the previous one when it was the last.

### The workspace page (Linux)

On Linux, clicking a project card's title in the sidebar opens the
project's **workspace page** over the workspace, as the Tasks view does:

- **About** says what the workspace is about, then a short *Recent work*
  list. A task's agent rewrites it with `workspace.synopsis.set` each time
  its task finishes (the `toastty-task-start` skill's *Record what the task
  did*); until one does, Toastty summarizes the tasks.
- **Recently** lists the latest tasks and what each did: the agent's last
  reply, kept after its session ends, or else the request. A finished task's
  row has **Continue**.
- **Tasks** lists every task of the workspace in the Tasks view's groups.
- **Workspace Scratchpads**, on the right, lists the Scratchpads the
  workspace keeps, with a preview of the selected one.

**Continue as New Task** is on a finished task (Done or To ship, not
Archived): the Tasks view's detail pane, which also shows the saved context
in a **Context** card, the task's right-click menu, and **Continue** on the
workspace page. It opens New Task in the task's workspace with a file
`continues-<slug>.md` attached: a link to the earlier task, its request,
branch, pull request and merge commit, its kept Scratchpads, then the
context its agent wrote with `workspace.task-context.set`, or without one
its last reply. You type what the new task should do next; removing the
file starts a plain task.

**Terminal**, Esc, or a second click on the title returns to the workspace's
own tabs. Selecting anything else also leaves the page. **Show Workspace
Page** in the command palette opens it for the selected workspace.

A task's Scratchpad closes with its task space. To keep one, click the pin
in the right panel's header, or choose **Keep Scratchpad in Workspace** in
the command palette. Agents can also keep one with
`workspace.scratchpad.keep`. The workspace then has its own copy. While the
task space stays open, the copy follows every change to the task's
Scratchpad and shows **Live**. Afterwards it stays as it was last, until you
delete it from the page. Agents list kept Scratchpads with
`workspace.scratchpad.list`, read them with `workspace.scratchpad.export`,
and read the whole page with `workspace.overview`. The Mac app does not have
the workspace page yet.

### The command palette

Type `task`, `done` or `merge` in the command palette to act on the current
task: the row selected in the Tasks view while it shows, otherwise the task
whose task space is selected. The palette lists the detail pane's actions that
apply now, as **Task: Merge**, **Task: Merge Without Checks**, **Task: Cancel
Merge**, **Task: Mark Done**, **Task: Archive…**, **Task: Clean Up** and
**Task: Keep As Is**, plus **Task: Open PR** and, from the Tasks view, **Task:
Open Task Space**. Each row names the task and its stage. The actions run as
the detail pane's buttons do, with the same confirmations. **Task: Merge**
shows `Option+Shift+M` when it acts on the selected task space.

**Open Coordinator** and, once its workspace is open, **Restart Coordinator**
are described in [The coordinator](#the-coordinator). The **Agent** menu has
both.

### Context menus

Right-click a task's row to act on it: its task space row in the sidebar, its
row in a project card for a task whose task space closed, a To ship row, or its row in the Tasks
view. The menu
lists what the detail pane offers now, with the same confirmations: **Open
Task Space** and **Open PR #N**, then Merge or Merge Without Checks, Cancel
Merge, Mark Done, **Archive…**, Clean Up or Keep As Is, and **Delete Task** for
a task whose task space closed. An action that does not apply is left out.
**Open Task Space** is left out when the window already shows the task space;
there **Merge** shows `Option+Shift+M`. A task that is starting, or whose setup
or move failed, offers Retry and Delete. A task space row keeps its workspace items, such as
**Move to top level** and **Close workspace**, below a divider. It has no
**Mark as done** item, since a task is done when it merges or you mark it done.

The status mark at the start of a task space row is also a done checkbox, on
the Mac and on iPhone. While the task has an open pull request, or a merge is
under way, the mark only shows the status: the task finishes through Merge or
Archive, as the detail pane offers. iPhone hides its Done swipe too. The Mac
refuses a done mark that any phone sends for such a task; an older iPhone
reports that it could not update the task. A done mark the task already
has can still be cleared. A subspace without a task record keeps the
checkbox.

## Merge a task

**Merge** on a task, from the Tasks view, the task space's top bar, its sidebar
menu or `Option+Shift+M`, is your acceptance of its pull request as it is now.

When running checks are the reason the top bar shows **Open PR**, the task
header says **Checks running** beside the button. You can still request a
merge from the button's arrow menu or with `Option+Shift+M`.

1. Toastty sends the task's agent `Use the <merge_skill> skill.` when a
   `merge_skill` is set, then `merge_prompt` if one is set, then the pull
   request you accepted. With neither set, the skill is `toastty-task-merge`,
   which Toastty ships. Toastty types it only at the agent's open prompt, when
   no permission prompt, question, other message of Toastty's or typed text
   can be there. Until then the task shows **Merge waits:** and the reason,
   such as "the agent is working on a turn" or "you typed in the agent's
   terminal at 12:44 PM, and that text can still be at its prompt"; `toastty
   task get` reports `merge` as `waitingForPrompt` and the reason under
   `mergePromptWait`. Typed text holds the prompt until the agent's next turn
   starts, so a Merge on the Mac asks at once whether the prompt is empty, and
   the agent's terminal shows **Send Anyway** and **Cancel Merge** while the
   merge waits. With no agent in the task space, Toastty starts the task's
   agent in a new tab there. After 30 minutes, when the agent stops, or when
   Toastty quits first, the wait ends: the task records why under
   `mergeFailure` with the cause `notDelivered`, and **Merge** is offered
   again. Once the agent has the prompt, the task shows "Merging…".
2. The skill checks what you cannot see at a glance: unresolved review threads,
   merge prerequisites in the description, tasks that must land first, and CI.
   If something blocks, it says why and ends its turn, and the task is back in
   Needs you. Otherwise it runs `toastty task merge --head <commit>`, which
   waits for Toastty's first answer. If Toastty refuses the merge, for example
   because the worktree has an untracked file, the command fails with the
   reason and the agent reports it.
3. Toastty merges at exactly that commit with GitHub's merge API. If checks
   still run, the task shows "Waiting for checks" and Toastty merges when they
   pass. A check that has stayed queued for more than an hour without starting,
   such as a fork's copy of an upstream workflow for a runner that only the
   upstream has, does not hold the merge. GitHub still holds the merge for a
   check that the target branch requires.
   It never turns on auto-merge, so commits pushed later are not merged.
   The pull request may target a feature branch while that branch's own pull
   request stays open. Explicit merge prerequisites still apply. A child that
   carries unmerged parent work into another branch must wait for that work
   to merge first.
   Toastty saves the target branch with a waiting merge and stops if the pull
   request is retargeted. Older saved waits with no target require you to
   accept the merge again. The wait continues after the agent's turn ends,
   also in a task space that is no longer nested under its project, for
   example after the project's workspace closed. New agent work in the task
   space, such as a test run, does not end the wait: what merges is the
   commit you accepted. A new commit ends it, also one that is only in the
   worktree and not pushed yet, and so do **Cancel Merge** and clearing the
   task space's done mark.

   GitHub can also fail the merge call itself, for example with "Server
   Error", or the network can fail. Toastty then keeps the merge and runs it
   again every 30 seconds at the same commit and target branch. After three
   failed runs in a row it stops.

   If the merge stops without merging, for example because the checkout is
   no longer at the `--head` commit the skill checked, a waiting merge is
   refused, GitHub kept failing, or a cleared done mark or a closed task space
   ended the wait, nothing changes on GitHub. Toastty shows no alert that you must
   dismiss, since an agent or a shell may have started the merge. Instead it
   sends a desktop notification and records the reason on the task: the
   task's row shows **⚠ merge stopped**, the Tasks view gives the reason, and
   **Merge** is offered again. `toastty task get` reports it as
   `mergeFailure` until a new merge starts, with the `cause` (`refused`,
   `error`, `acceptanceEnded` or `notDelivered`), the commit that was to merge (`head`) and
   its target branch (`base`), and a `task watch --until merged` or
   `--until to-ship` then ends as one that can never fire. The coordinator
   asks one time more for a merge that stopped with the cause `error`, while
   the pull request is still at that commit and targets that branch.
4. Toastty records the merge on the task first, and the task moves to Done
   (or To ship). The task space stays open for 24 hours, so you can still read
   the conversation, the Scratchpad and the pull request; the task's status
   line says when it closes, and `toastty task get` reports that time as
   `cleanup.taskSpaceClosesAt`. Then, at a check every 30 seconds while the agent
   is not in a turn and no window shows the task space, Toastty closes the
   task space, removes the worktree and deletes the branch, the same way as the
   Merge button does for any other workspace. **Close Task Space** in the
   task's menu does it at once. On Linux there is no 24-hour wait: the
   cleanup runs at the first check after the agent's turn ends, also while a window shows
   the task space, which closes the task space's window and ends its agent and
   terminals (see `docs/linux.md`). When the cleanup fails for a cause that can
   pass, such as no network, a GitHub error, or no answer from Toastty to the
   cleanup's workspace list, Toastty holds the task space
   again and tries again after 1, 5, 15 and 30 minutes, before it moves the
   task to Needs you with **Cleanup stopped**. A cleanup that stops for a
   cause that needs you, such as uncommitted files in the worktree, moves
   there at once. A prompt to the agent after the merge, or a message that
   Toastty sends it, clears the task space's done mark, which cancels the
   wait: the task space stays until you close it. Turns that the agent starts
   on its own, such as when a background command of the merge skill
   finishes, keep the mark and the wait. When you close the task space of a merged task
   yourself, Toastty removes the worktree and the local branch, with Archive's
   checks: uncommitted files or commits on no remote branch stop it with
   **Merged · clean up?**. The branch on GitHub stays in that case. In a
   project with `release_tags`, the cleanup runs the same way. A merge into the repository's
   default branch waits in To ship until a release tag contains its merge.
   A merge into a feature branch is Done for that branch; see [Release](#release).

Saying "merge it" to the task's agent runs the same skill. From outside the
task, `toastty task request-merge <task-id>` does what Merge does, and always
through the task's agent, also with `merge = "direct"`. `toastty task merge`
itself runs only from an agent in the task's task space or in its parent
task's, so a shell or an outside coordinator cannot skip the agent's checks
by mistake. **Merge Without
Checks**, or `merge = "direct"` for the project, skips the agent and merges at
once. **Merge Without Checks** also overrides failing checks that GitHub does
not require: when GitHub reports the pull request mergeable, for example
UNSTABLE because only an optional check failed, Toastty merges it. It still
waits for checks that run, and refuses conflicts, a branch that must be
updated, and a failing check or a review that GitHub requires. With
`merge = "direct"`, Merge still refuses failing checks. **Cancel Merge** stops a merge while the agent checks or Toastty waits for
checks: a `task merge` from the agent's turn that was checking is then refused.

A parent task needs your approval or a rule in the Merging section of your
policy that covers its child pull request. You can allow a parent to merge all
its child pull requests or limit the rule by project, target branch, or kind or
size of change. The parent reads the diff and checks the child's evidence
against your request and the current commit. It also checks CI, reviews and
dependencies before it asks Toastty to merge that commit.

A pull request merged on GitHub counts as your acceptance too. Toastty cleans up
its task space after the same 24-hour wait, also when the agent was working
when GitHub merged it: the cleanup waits for its turn to end, and a prompt
to the agent or a link to another pull request keeps the task space open. The worktree
must be clean at the merged commit. Otherwise the task shows **Merged · clean up?** in Needs you;
**Clean Up** tries again and **Keep As Is** leaves everything where it is.

A release task's own managed agent can link its preparation pull request
with an explicit task-space workspace ID, then run `toastty task merge --head
<commit>` from that space. The release checkout must be on the preparation
branch at the checked commit. This merge leaves the release active and keeps
its task space, checkout, and branches available for the rest of the release.
Use **Cancel Merge** to end a wait for checks on a preparation merge.
When the task's recorded worktree is on another branch than the pull request,
such as a task made to finish an existing pull request whose local branch
pushes to the pull request's branch, Merge accepts that worktree too: it must
be the checkout of the task space, clean, and at the pull request's head
commit. Toastty can remove that clean checkout after the same wait. It keeps the
pull request's local branch and both branches on GitHub. It removes the
local task branch only if it can verify that its commits are on origin.
If the recorded worktree was already removed, Clean Up uses the task's recorded
repository to close the remaining task space and check its branches. The task
space must have one exact PR link, remain marked done, and have no unsaved
documents. A recreated directory or a remaining
Git worktree registration stops recovery; Toastty does not remove either one.
A terminal in the task space whose folder is in another checkout, such as the
session the task started in the project's main checkout, does not stop a
cleanup that uses the task's recorded worktree. Closing the task space ends
that terminal like the others, and the other checkout and its files stay.

This includes older task spaces tracked with `task adopt`. Without a saved
checkout path, cleanup requires the worktree to be gone; an existing checkout
stays for review. Toastty closes only the idle space with one exact PR URL chip.
In that case, it keeps every branch and leaves spaces with agents, running commands, unsaved
documents, or terminals in another worktree open. The primary checkout is
never removed.
While a merged task's task space stays open, its header no longer offers Merge:
it shows **Done · PR #N**, with **Close Task Space** in its menu during the
24 hours after the merge and **Archive Task…** after that, or **Cleanup
Stopped** while a stopped cleanup waits for you.

## Archive a task

**Archive…** closes a task without merging. Toastty first says what it will
do, then:

- closes the pull request only if you tick **Close PR #N on GitHub**;
- closes the task space, which ends its agents;
- removes the worktree. Uncommitted changes need your OK first;
- deletes the local branch when every commit on it is on the remote, and keeps
  it otherwise unless you choose to delete the unpushed commits. The remote
  branch always stays, so the pull request can be reopened.

A merged task can be archived too, for example while its cleanup waits, but
it then shows as Archived, not Done. `toastty task archive <task-id> --dry-run`
reports what an archive would close, remove and keep, and why it would refuse,
and changes nothing.

A task space with unsaved documents, or a merge under way, is not archived.
Each step is saved as it finishes; if one stops, the task shows in Needs you
with the reason, and **Clean Up** continues from there. `toastty task archive`
does the same from the CLI.

A task without a worktree or a pull request can also be archived when you
close its task space; see
[Finish without a pull request](#finish-without-a-pull-request).

## Finish without a pull request

For work that has no pull request, the agent runs `toastty task
ready-for-review`, and the task waits in Needs you. When its stage is Ready
for review, choose **Complete Task** in the task space header or **Mark Done**
in the task detail. After you confirm, Toastty marks the task Done, closes
its task space and ends any agent sessions there. It keeps the worktree if
the task has one. To mark the task Done without closing its space, use
`toastty task mark-done`.

On Linux, Mark Done is only available once the agent is back at its prompt.
It is unavailable during a turn, while the agent needs an approval, after an
agent error, and when no agent is running. The Linux CLI checks the same
prompt condition. Carry this rule over when implementing the Mac task UI
changes, including the close-task-space dialog.

A task that split its work into child tasks finishes when its children
finish. See [Split work into new tasks](#split-work-into-new-tasks).

Active work or a reply request takes priority over an earlier ready mark.
At stages other than Ready for review, the header offers **Archive Task…**
(in the **Done** menu if the task is already done). It uses the same
confirmation and checks as
[Archive a task](#archive-a-task). Archive also stays available in the task menu.

A task that has no worktree and no pull request often answers in place. When
you close its task space, Toastty asks what happens to the task:

- **Mark Done** closes the task space and marks the task done.
- **Archive** closes the task space and archives the task.
- **Keep** closes the task space. The task stays in Needs you as "task space
  closed".
- **Cancel**, or Esc, closes nothing.

Toastty asks when you close the task space's last pane (Close Pane or Cmd+W),
close its last tab, close the workspace, or close its last session from the
sidebar. When that close also needs a confirmation, for example because an
agent still runs, the question includes the warning, so you see one dialog.
Toastty does not ask when an agent or the terminal's shell exits, when an
agent, the CLI, automation or the iPhone app closes the task space, after a
merge or an archive, when the session moves into a worktree, or when Toastty
quits. Toastty also does not ask for a task
with a worktree or a pull request, or for a task that is already done or
archived.

## Temporary files

`toastty task get` gives each task a folder for its temporary files,
`temporaryDirectory`: `toastty-task-<task ID>` in the system temporary
directory, such as `/tmp` on Linux. The task's agent makes it when it needs
it. When the task ends, Toastty removes the temporary folders it can tell
belong to that task. A task ends when it is Done or Archived and its task
space is closed: when the task space closes after a merge, Complete Task or
Mark Done, when the task is archived, or when it is marked Done with its task
space already closed. Toastty removes them only then, never at launch or on a
schedule:

- the task's `toastty-task-<task ID>` folder;
- Claude Code's folder for each of the task's conversations,
  `claude-<uid>/<project>/<conversation ID>`, in `/tmp` or the system
  temporary directory. These are the conversations the task record names, and
  other conversations whose transcript shows that they ran in the task's
  worktree and whose folder changed during that task's lifetime. A folder
  claimed by another task, or one from a later reuse of the path, stays.

Toastty leaves everything else in the temporary directory alone, because it
cannot tell which task made it. That includes a file an agent wrote to a
fixed path such as `/tmp/report.png` and the temporary files of the tools an
agent ran. It also keeps a folder while a running process has a file in it
open or uses it as its working directory, or when removing it fails. Such a
folder is checked again only when the same task ends again, such as when a
Done task is archived. A folder that a kept Scratchpad document names stays,
because the report links to it. On Linux, so does a folder that the workspace
page's saved context or last reply for the task names, because **Continue as
New Task** hands that text to the next task. A task whose task space stays open keeps its
folders until the task space closes. `toastty task get` reports what was removed
and kept as `temporaryFiles`.

## Release

With `release_tags` set or `release_tracking = "reported"`, a task merged into
the repository's default branch waits in To ship until it ships. A merge into
a feature branch is Done for that branch, which does not mean it shipped.
The task that later merges the feature into the default branch owns the
release wait. The actual PR destination decides, not the branch the task
started from. Older merged records are refreshed from GitHub once to learn
their destination; until it is known, an existing release wait stays in place.

Related Git worktrees inherit `release_tags`, `release_tracking`, `release_skill` and
`release_prompt` from the repository's main checkout. An explicit value for
the worktree takes precedence. Other task settings do not inherit this way.
A release includes eligible merges from related project directories, and only
one release of that repository can be under way at a time.

A project can release from Toastty when
`tasks.toml` gives it a `release_skill` or a `release_prompt`. To start a
release, ask the coordinator, which runs `toastty task release`. That command
makes a release task: Toastty fetches the remote's default
branch, and starts the release agent in a new worktree on no branch at exactly
that commit, never in your project checkout. The fetch must succeed. The
agent's first message starts with `Use the <release_skill> skill.` when a
release skill is set, then `release_prompt` if one is set, then the list of
tasks waiting to ship. A parent that is To ship only through its child tasks
has no merge of its own, so the list names its children, not the parent.
`toastty task release` starts a release for an open project even when its To
ship list is empty. The release agent is the `[defaults]` agent, model and
effort. `toastty task release` can choose others with `--agent`, `--model` and
`--effort`, as `task create` does.

After all approved lanes and their verification finish, the release agent
submits a report with `toastty task release-complete --text-file <report.json>`.
The report lists each tag with the task IDs that tag ships. Toastty checks
the tag on the remote and verifies that it contains every listed task's
merge commit before saving the report and marking those tasks shipped.
The release task finishes once the foreground turn, tracked background work
and outstanding waits end. Cleanup keeps the task space open if it has
unsaved documents or the worktree has local changes or commits it would lose.
A parent whose children shipped becomes Done with them.

For a repository where each matching tag ships all of its included work,
`release_tags` also lets a release made outside Toastty count. Every 15 minutes
and when the Tasks view opens, Toastty checks the remote's matching tags
for pending merge commits. During a managed release, the agent's report
controls shipping. For repositories with independently released components,
use `release_tracking = "reported"` so only the tasks named in reports ship.

### Release one task right after it merges

You can ask for one task to be released right after it merges, also in a
project that releases in batches. Tell the task's agent or your coordinating
agent, or run the command yourself:

```bash
toastty task set-release <task-id> --after-merge
toastty task set-release <task-id> --clear
```

A task's agent can leave out the task ID to set the request on its own task.

Toastty saves the request on the task and shows it. Toastty does not start a
release because of it. The agent that starts your releases reads the request
when the task reaches To ship, and then runs `toastty task release`.

- The request is allowed on an open task and on a To ship task. Toastty
  refuses it on a Done or archived task and on a release task.
- A second request keeps the time of the first one. `--clear` removes the
  request, and is also accepted on a task that has none.
- `task get` and `task list` report it as `releaseAfterMerge`, with
  `requestedAt`. A set or a clear lists the task in
  `task list --changed-since`.
- The request stays after Toastty relaunches.
- While the task is open or To ship, its rows in the sidebar and in the Tasks
  view show a small violet bolt, and the Tasks view's detail pane shows
  **Release: Right after merge**. The app has no control for it.

## Skills for task events

At each point where Toastty hands work to an agent, `tasks.toml` can name the
skill the agent uses. The message then starts with one line, `Use the <name>
skill.`, followed by that event's prompt text, if any, and the facts Toastty
adds, such as the task text or the pull request.

| Event | Triggered by | Setting | Default |
|---|---|---|---|
| Task starts (first message) | Create Task | `start_skill` | `toastty-task-start` (shipped) |
| Move into a worktree | the agent, when you ask it to implement the work | none: part of the shipped `toastty-task-start` | |
| Merge | the Merge button or the palette | `merge_skill` | `toastty-task-merge` (shipped) |
| Release | the coordinator, or `toastty task release` | `release_skill` | none |
| Archive, clean up, done | Toastty itself | none | |

```toml
[defaults]
start_prompt = "Ask me before you open a pull request."  # optional extra text
merge_skill = "toastty-task-merge"

[workspace."~/Projects/emptyos"]
release_skill = "emptyos-release"
```

- The shipped `toastty-task-start` takes a task from your request to your
  review. Its agent clarifies the request, moves implementation into its own
  worktree, verifies the work, publishes the pull request and a Scratchpad
  report, and sets the task's status. When it suggests a UI, design, or UX
  change, it shows a mockup in a Scratchpad, with a few directions when the
  best one is unclear. The repository's own instructions, such as
  `AGENTS.md`, win where they differ. `start_skill = "none"` sends no skill
  line.
- `start_prompt` is text the first message gives after the skill line, for
  rules that apply only to tasks. It adds to the start skill and does not
  replace it. Rules for all agent work, such as code review, belong in your
  global agent instructions (`~/.codex/AGENTS.md`, `~/.claude/CLAUDE.md`),
  which the agent reads already.
- A first message that does not name the shipped start skill includes the
  direct `coordinator send` command, where its answer appears, and a line
  that tells the agent to run `task needs-reply` before it ends a turn with
  a question. The shipped skill already says this.
- `start_skill` also starts a first message that `--prompt` supplied,
  and the first message of a fresh session that continues a moved task in its
  worktree. A forked session already has the conversation, so it gets no
  second skill line.
- With only `merge_prompt` set, Merge sends that prompt as written, with no
  skill line. Each key is looked up on its own, so a `merge_skill` in
  `[defaults]` also comes before a project's own `merge_prompt`.
- Toastty does not check that a skill you name is installed. Name a skill the
  task's agent can load: one in `~/.toastty/skills/`, the repository's
  `.agents/skills/`, or one Toastty ships.
- Some launches do not give the agent the skills that Toastty ships: Toastty
  could not prepare Claude's skills plugin or Codex's profile, the profile
  runs a wrapper script, or pi runs with `--no-skills`. When Toastty knows
  this, the first message and Merge's message also give the path of the
  shipped skill's `SKILL.md` in the app, and the first message keeps the
  `coordinator send` and `task needs-reply` lines. For Claude and Codex, a
  banner over the window also says that the agent launched without
  Toastty's skills.

## `~/.toastty/tasks.toml`

The file is optional. Like `agents.toml`, it is read from your home directory
in every run, including runtime-isolated dev runs. Toastty reads it each time a
task is created, so a change applies to the next task.

```toml
[defaults]
agent = "claude"
model = "claude-opus-5-5"
effort = "high"
```

`[defaults]` fills the agent, model and effort that a request leaves out. The default model and effort apply only with the default agent; a task
whose agent is another one gets that agent's own defaults.

```toml
[coordinator]
agent = "claude"            # the default
model = "claude-opus-5-5"
effort = "high"
```

`[coordinator]` sets the agent profile, model and effort that
[the coordinator](#the-coordinator) starts with. Without it, the coordinator
runs your `claude` profile with that profile's own model and effort.
`[defaults]` does not apply to it. Toastty reads the table each time it starts
the coordinator's agent, and a resumed conversation keeps what it started
with. Before a start, Toastty checks that the agent's command is installed.
If it is not, the start stops with an error that names the agent and this
setting, and makes no Coordinator workspace. When Claude Code or Codex is
installed, the error offers to start with it, with its own model and
effort. That choice applies to that start only: Toastty does not change
`tasks.toml`. With a Codex profile, Toastty also raises `project_doc_max_bytes` for
the coordinator, so that Codex reads all of its instructions (see
[The coordinator's folder](#the-coordinators-folder)).

```toml
[quick_entry]
shortcut = "opt+shift+t"   # the default; "none" turns it off
```

A `shortcut` written here wins over the answer to **Use ⌥⇧T in every app** in
the What's new sheet.

A shortcut joins modifiers and one key with `+`. Modifiers are `cmd`,
`ctrl`, `opt` (or `alt`) and `shift`. The key is a letter, a digit,
punctuation, `space`, `return`, `tab`, or `f1` to `f20`, named as a US
keyboard types it. It needs `cmd`, `ctrl` or `opt`, so it cannot take
ordinary typing away from other apps; a function key may stand alone.

A `[workspace."<root directory>"]` table holds settings for one project,
matched on its root directory:

```toml
[workspace."~/Projects/toastty"]
create_hook = "sv exec -- scripts/dev/bootstrap-worktree.sh"
branch_prefix = "feat"
```

- `create_hook` is a shell command that Toastty runs with `/bin/sh -c` in a
  new worktree, with your login shell's `PATH`. It gets `TOASTTY_TASK_ID`,
  `TOASTTY_TASK_SLUG`, `TOASTTY_TASK_BRANCH`, `TOASTTY_TASK_WORKTREE`,
  `TOASTTY_TASK_BASE_REF` (the base commit) and `TOASTTY_TASK_REPO_ROOT` (the
  project directory). It may take up to 30 minutes. If it exits non-zero, the
  move fails with its last lines of output.
- `branch_prefix` is the default first part of worktree branch names.
- `release_tags` turns on To ship for merges into the repository's default
  branch. In the default `"tags"` mode, a matching remote tag, such as `"v*"`,
  can ship an included merge outside a managed release. See [Release](#release).
- `release_tracking = "reported"` turns on To ship for default-branch merges
  and requires the release agent to report which tasks each tag ships.
  Use it when a tag ships one component of a repository. Feature-branch
  merges go to Done in both modes.
- Use `release_skill` for the normal release workflow. Use `release_prompt`
  for extra project instructions, such as updating an internal release
  calendar. The agent receives it after the skill line. A project shows
  Release when you set either key or both.
- `merge` is `"agent"`, the default, or `"direct"`; see
  [Merge a task](#merge-a-task).
- `merge_prompt` is text Merge sends to the task's agent after the merge skill
  line. Set alone, it replaces the default message.
- `start_prompt` is text a task's first message gives after the start skill
  line; see [Skills for task events](#skills-for-task-events).
- `start_skill`, `merge_skill` and `release_skill` name skills; see
  [Skills for task events](#skills-for-task-events). A skill name is one word
  with no spaces.

`merge`, `merge_prompt`, `start_prompt` and the three skill keys can also go in `[defaults]`;
a workspace's own value wins. A `release_skill` in `[defaults]` lets every
project release.

An error in the file names its line, and `task create` fails with that message
until the file is fixed. Toastty ignores the retired `[triage]` table and
workspace `guidelines` key in existing files.

When you first edit this file through Toastty, it creates a starter with
commented examples of every setting. Uncomment the table heading and the
settings you want to use. Toastty never replaces an existing file.

## Where tasks are stored

- `~/.toastty/task-records.json`: every task record. A Toastty build without
  external references keeps the tasks but drops their `externalRef` when it
  saves the file.
- `~/.toastty/task-attachments/<task-id>/`: Toastty's copies of attached files.
  They are removed when the task is deleted, or a week after Toastty first
  saw the task Done or Archived with its task space closed. Toastty looks at
  launch and every 15 minutes, and not while `tasks.toml` has an error. A task
  that leaves Done, for example because work started again, starts a new week
  at its next finish. The record keeps the file names, and its history says
  the files were removed; such a task can no longer be retried.
- `~/.toastty/recent-workspaces.json`: the last closed top-level workspaces,
  for the workspace picker.
- `~/.toastty/task-last-workspace.json`: the workspace of your last quick
  entry task, which the panel starts on.
- `~/.toastty/task-preset-usage.json`: how often and when you used each agent,
  model and effort preset in quick entry, for its Frequent list.
- `~/.toastty/task-webhooks.json` and `~/.toastty/task-webhook-outbox.json`:
  task webhooks and the events waiting to send. Webhook secrets and approvals
  are in the login Keychain. The outbox file also holds the task changes and
  alerts that wait for the coordinator, and its timer.
- `~/.toastty/coordinator-replies.json`: the coordinator's replies to
  messages from outside a task, the IDs of those messages, and the
  `coordinator.reply` webhook events waiting to send; see
  [Coordinator replies](#coordinator-replies).
- `~/.toastty/coordinator/`: the coordinator's instructions, your policy and
  its ledger, in a git repository; see
  [The coordinator's folder](#the-coordinators-folder).

Deleting a task does not remove its worktree or branch; archiving it does.

Runtime-isolated runs keep both under their runtime home. See
[Privacy and Local Data](privacy-and-local-data.md).
