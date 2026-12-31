# Toastty Automation Reference

Use this reference when a task needs smoke automation, remote validation, shortcut tracing, local dev runs, or custom launch flows.

The smoke scripts (`smoke-ui`, `workspace-tabs`, `workspace-scope`, `smoke-cli-live-control`, `shortcut-hints`) and `scripts/automation/check.sh` also run on the Linux port, locally: `scripts/automation/smoke-platform.sh` builds with `scripts/linux/build.sh` and starts a private Broadway display, and `check.sh` hands off to `scripts/linux/check.sh`. On macOS, general UI, workspace tabs, and shortcut hints use the shared Python 3 socket client for raw automation requests. `shortcut-trace` and the remote wrappers below are macOS-only. See `.agents/skills/toastty-verify/references/linux.md`.

## GitHub CI

`.github/workflows/mobile-ios.yml` displays as **Toastty CI**.

- **On every PR**, Toastty CI runs only **CI workflow tests** (`npm test --prefix Tests/CI` on Linux, about a minute) and the **CI gate**. Branch protection on `main` requires the **CI gate** check, so this part must stay. A newer PR commit cancels that PR's older run.
- **A push to `main`** starts no run.
- **On manual dispatch** (`gh workflow run mobile-ios.yml --ref <branch>`), it runs every job: **macOS build, tests and smoke**, **Linux build, tests and smoke** on Ubuntu 24.04 and 26.04, **Script tests**, **Web panel tests**, and **iOS tests** in Debug, Debug Fixture UI, and Release. Full dispatches have separate groups so they can retain evidence for their own source. There is no nightly schedule.

The Mac job builds Ghostty-backed Debug and its XCTest bundles, runs the four GUI smokes, the full macOS Debug XCTest suite, and an unsigned arm64 Release build. The Linux jobs build Ghostty-backed Debug and Release and run the widget test, private Broadway UI and workspace-tab smokes, Tasks end-to-end, release install and launch checks for the `.deb` and AppImage (extraction mode, no FUSE), and the Swift suites. Hosted builds do not sign, archive, or publish releases. Broadway does not exercise hardware OpenGL.

The **CI gate** requires the workflow tests on every run. On a PR it also requires every test job to be skipped; on a manual run it requires every job except Linux to pass. The gate does not wait for the Linux jobs, and TestFlight's release evidence does not include them, so a Linux failure shows in the run without holding a release. `npm ci --prefix Tests/CI && npm test --prefix Tests/CI` runs the gate's shell logic and the Linux quick/full command routing locally without launching an app.

The separate `.github/workflows/push-worker.yml` runs the push-worker checks and bundle dry runs only by manual dispatch (`gh workflow run push-worker.yml --ref <branch>`). For push-worker changes, run `npm run check` in `workers/push` locally or start the workflow. The `iOS TestFlight` archive/upload workflow is also manual-only.

Before TestFlight, run full `Toastty CI` manually on `main`, wait for it to complete with all required jobs passing, and confirm its source SHA matches the release. A green PR gate does not qualify as release evidence. See [iOS Release CI](../ios-release-ci.md#validation-performed-by-the-workflow).

Use the allowed verification Mac for agent-driven native checks outside hosted coverage (see `.agents/skills/toastty-verify/SKILL.md`). For local web-panel tests, run `npm ci --prefix <panel> && npm test --prefix <panel>` for `WebPanels/LocalDocumentApp` or `WebPanels/ScratchpadApp`.

## Mac mini worker capacity

When hosted verification is allowed, the remote wrappers use [NoMac](nomac-verification.md)
first, and the Mac mini when NoMac gives no result or the check needs the
prepared host. Use `--host mini` for local-runner-only work. The queues and
SSH details below apply to the Mac mini. Local native execution needs explicit
authorization for the specific run.

The wrappers share two worker slots and one desktop reservation. macOS tests,
smoke checks, custom validation commands and Computer Use need the desktop by
default. A macOS test run and a custom validation build first as compute work
(`build-for-testing`, or the app build); they take the desktop only when the
build passed, for the tests or the app launch and its cleanup, and keep their
first place in the queue while they wait for it. Smoke checks and Computer Use
hold the desktop for their whole run. Compute work can use the other slot while
the desktop is occupied, but while the desktop is free and desktop work waits,
compute work does not take the last free slot. Build-only and iOS runs default
to compute; iOS runs keep separate owned simulators. This bounds resources, not
performance: full iOS/UI/performance runs may still need a quiet host.

A remote run is detached from its SSH session. When the local wrapper stops,
for example because Toastty quit, the remote run keeps its place in the queue
and keeps running. Run the same command again from the same worktree to
reattach: the wrapper finds the earlier run when the worktree, the selected
source content and the options match, follows its output, then copies its
evidence and removes it as usual. With `--run-label`, only that label is
reattached. A run whose source or options differ starts as a new run. A run
that waits for a slot with nobody following it for 15 minutes gives up without
starting. Stop a detached run on purpose with
`sv exec -- scripts/remote/cancel.sh <run-label>`; its own cleanup still runs.
A started run keeps its remote evidence. For cancellation in the queue, the
collector removes the disposable folders only after it verifies the copy and
confirms admission never started the command. The following wrapper copies and
checks the evidence. Without a follower, `scripts/remote/cancel.sh` collects the same
evidence under `artifacts/remote-cancel/`, including products when requested
with `--full-artifacts`. Repeat the cancel command if the follower disconnects
before collection. An explicit `--keep-remote` protects the remote files.
A reattach needs the same `--full-artifacts` and `--keep-remote` options as the run.
Runs with `--live-gateway` stay attached to SSH, because their session holds
the gateway credential and is never written to disk.

```bash
# Read-only view of active, waiting and blocked work on the existing mini.
sv exec -- scripts/remote/status.sh

# Build a disposable source export on the mini without running its tests.
sv exec -- scripts/remote/test.sh --build-only --scope working-tree

# Eligible logic-only tests can share the host without owning its desktop.
sv exec -- scripts/remote/test.sh --resource compute --scope working-tree -- \
  -scheme CoreState -only-testing:CoreStateTests/TaskStageTests
```

`--resource compute` is an explicit assertion that the selected macOS tests do
not depend on shared GUI state, focus, clipboard, or input. Do not infer this
from a target being called a unit test. Leave the default desktop reservation
for broad `ToasttyApp` suites. Tests remain responsible for isolated files,
ports and other process-wide or user-wide state.

`TOASTTY_REMOTE_QUEUE_TIMEOUT_SECONDS` bounds admission waiting on the Mac mini
(default 3600). It does not bound the NoMac queue, which `scripts/remote/nomac.py`
sets to 30 minutes and which comes before a fallback to the Mac mini. It is
separate from `TOASTTY_REMOTE_TEST_TIMEOUT_SECONDS`, which starts when
xcodebuild runs. A queue timeout fails without starting native work.
`TOASTTY_REMOTE_BUILD_JOBS` sets the test/build wrapper's default `-jobs` limit
(default 4); an explicit `-jobs` after `--` wins. Custom validation and Computer
Use builds use four build jobs. Keep parallelism bounded when comparing worker
counts. Status reports elapsed waits and queue positions, not an estimated
completion time.

The shared `.admission/` directory is outside disposable source exports. Open
file locks prove that requests are live; stale files alone do not reserve a
worker. A retained `desktop-active` marker means GUI cleanup is unconfirmed and
keeps that reservation blocked. Cleanup waits up to 15 seconds for the run's
processes to exit before it keeps the marker. Admission then releases the
reservation by itself when the run's lease has closed for 2 minutes and no
process refers to the run folder or its worktree; it writes
`DESKTOP_RELEASED` in the run folder. A run that owns a simulator clone stays
blocked for inspection. Never remove a marker, kill an unrelated process, or
run locally just to bypass waiting.

During migration, status also identifies `unmanaged` native jobs from older
wrappers whose executable or DerivedData path belongs to the configured remote
validation root. They consume capacity conservatively as desktop work. Jobs
outside that root cannot be discovered by this guard; wrappers using another
root or login need separate coordination. Use the shared status command instead
of task-specific process-polling scripts.

Each run stages its current controller scripts under the run's `controller/`
directory, separate from the selected source. `head` and `ref` source exports
therefore remain unchanged even when checking older code. `run-metadata.json`
records source and controller identities separately. `admission.json` records
resource selection, queue time and exit status, and for a run that built first,
`buildSeconds` and `desktopQueueSeconds`; it is retained with the evidence.

The remote root can live on an external SSD through the existing
`TOASTTY_REMOTE_GUI_ROOT` configuration. Its worktrees and per-run DerivedData
then follow that root. Moving an existing root requires a separate migration:
wait for active work to finish, preserve ownership/evidence, update the configured
root and cleanup service together, and validate before removing the old copy.
The scheduled cleaner handles owned run caches and legacy simulator
cleanup. It leaves arbitrary runs, orphan worktrees, shared Xcode DerivedData,
ordinary simulator devices or installed runtimes. Review those categories before
any deletion. More storage does not add CPU/RAM or independent GUI desktops.

## Remote Smoke Validation

Run smoke checks through the remote wrapper, which chooses the Mac:

```bash
sv exec -- scripts/remote/validate.sh --require-remote --smoke-test smoke-ui
```

`validate.sh` requires remote execution. `--require-remote` remains accepted for compatibility. It never falls back to a local app or build. Supported smoke tests are:

- `smoke-ui`
- `workspace-tabs`
- `workspace-scope`
- `shortcut-hints`
- `shortcut-trace`

Use `--scope`, `--ref`, and `--run-label` when you need a non-default export scope or stable artifact label. Do not probe `TOASTTY_REMOTE_GUI_HOST` outside `sv exec`; the remote GUI env is injected there.

Remote wrappers generate a unique label by default. An explicit `--run-label`
must use 1–128 letters, numbers, dots, underscores, or hyphens, starting with a
letter or number. Each label is for one run: the wrappers refuse existing local
artifact directories and remote run or worktree directories. Choose a new label
for a retry. The wrappers use `/usr/bin/python3` on both hosts to create
these directories exclusively. A sibling `<worktree>.allocation-lock` directory keeps allocation
exclusive while Git creates the worktree, including validation and test runs
that share the remote worktree root. It is removed when allocation exits. If a
process is killed before it can remove the reservation, use a new label and
inspect the incomplete allocation. Older wrappers in other worktrees do not
honor this reservation and can still replace explicit labels.

By default, artifact transfers keep result bundles, build logs, screenshots,
recordings, runtime metadata, and other evidence. They omit known build product,
intermediate, dependency, and compiler cache directories under `Derived/`,
`paired-host/Derived/` and `run/Derived/`. Use `--full-artifacts` at the start of a run to also copy those
directories, including app binaries and dSYMs. This option controls the local
copy; `--keep-remote` separately retains the remote files. After each copy, the
wrapper compares the destination with the remote run and fails the copy if any
copied file differs. A failed evidence copy makes the wrapper fail and retains
the remote run, build caches included, for inspection. Early Computer Use exits
also retain remote evidence.

On the mini the wrapper records ownership at allocation, before source sync
or admission. After the session ends and the checksum comparison passes,
it acknowledges that exact run under a directory lock. Successful collection
and confirmed cleanup still allow the wrapper to remove its disposable Git
worktree and run. If the worktree cannot be removed or the result is invalid,
the wrapper prunes only known build products, Tuist and package caches, and
copied Ghostty frameworks. It leaves source overlays, receipts, logs, result
bundles and links to shared frameworks in place. Active processes, an unreleased
desktop or an incomplete transfer prevent removal. An explicit
`--keep-remote` protects the files. The local `run-metadata.json` reports
`remoteCachesRemoved`.

Each allocated local run writes `run-metadata.json` next to `result.json`. It
records the local source commit, scope, dirty state, selected check family,
execution target, fallback reason, artifact mode, exit code, intended remote
paths, whether allocation was confirmed, whether the remote run or its build
caches were removed, and phase durations in whole seconds. Test and smoke phases include their builds;
Computer Use records build/launch and agent time separately. Wrapper retries
are zero; test attempt counts remain unknown and must be read from `.xcresult`.
For `head` and `ref`, the resolved commit is also used for the Git archive.
`working-tree` transfers are mutable and are not a pinned snapshot of dirty
files. Ignored dependencies such as Ghostty remain outside the source commit.
The test process manifest now uses version 2 so an older scheduled job cannot
delete the run on age alone.
Missing or invalid results cannot authorize remote removal. Invalid result
bytes are retained as `result.remote.json` when available. A failed Git
worktree removal stops cleanup and fails the wrapper; it does not fall back to
recursive worktree deletion. Collection and directory cleanup failures add
`infrastructureFailureSummary` while preserving an existing check failure.

For Ghostty-required remote smoke tests such as `shortcut-trace`, `validate.sh` copies local `Dependencies/GhosttyKit*.xcframework` artifacts into the disposable remote worktree. Keep the local worktree bootstrapped before invoking that path.

Other runs link the remote source checkout's shared GhosttyKit. To check a new Ghostty build before it is installed there, install it in the local worktree (replace that worktree's `Dependencies/GhosttyKit*` links first) and pass `--sync-ghostty-artifacts`. The wrapper then copies the local artifacts and sidecars into the run's own remote worktree, so other runs keep using the shared artifacts.

Use remote `--smoke-test shortcut-trace` or `--smoke-test shortcut-hints` for real shortcut tracing and screenshot/state artifacts. Local native or GUI validation needs an explicit user request for that run.

### Detached Browser Status

Run the focused background-browser check through a disposable remote app:

```bash
sv exec -- scripts/remote/validate.sh --require-remote \
  --validation-command 'python3 scripts/automation/browser-background-status-check.py'
```

This targets the wrapper's isolated remote Toastty instance, not the installed
production app. The check verifies `instance.json`, creates a background
workspace and browser panels only in that instance, and serves temporary HTTP
fixtures on the remote loopback interface. It never selects a workspace/tab or
moves focus, and compares the visible workspace, tab, focused panel, and right
panel before and after its checks. The wrapper owns app shutdown and disposable
runtime cleanup.

The check covers detached loading, redirects, failures, invalid URLs, local PNG
navigation, repeated polling without reload, and loading only after a state
query. It also invokes `panel.browser.reload` through the built CLI, covering a
previously unloaded panel, cached HTTP content, modified local HTML, and restart
during loading without changing selection or focus. It writes `browser-background-status.json` and
`background-browser-fixture.png` under the run's artifacts directory. These are
semantic navigation evidence and an input fixture, not screenshots or proof of
visual correctness, HTTP success, SPA readiness, or video playback. Persisted
restoration, superseded navigation callbacks, and detached screenshot rejection
require the separate runtime tests.

### Remote session start

```bash
sv exec -- scripts/remote/validate.sh --require-remote \
  --validation-command 'python3 scripts/automation/remote-session-start-check.py'
```

This checks a session start from a paired device end to end on the remote
host. Remote Access and the paired device must exist before Toastty launches,
so the check starts its own second instance of the wrapper's build and stops it
afterward. That instance uses a throwaway runtime home, a throwaway user home
whose `agents.toml` names a fake `claude` script, two seeded test devices, and
a loopback gateway port. It does not use a real agent, a real pairing, or
Tailscale, and it does not touch the installed production app.

The check acts as the phone over HTTP: it reads the start options, starts a
session whose message begins with a dash, and repeats the request. It verifies
that the new terminal ran the command with the chosen model, effort, and
message; that the workspace's selected tab and focused panel did not change;
that the session list shows the conversation under the returned ID; that the
repeat started nothing; and that a device with **Start sessions** off is
refused. It writes `remote-session-start.json` under the run's artifacts
directory. This is state evidence from the automation socket and the gateway.
It is not a screenshot, and it does not cover the iOS screens.

### Remote session close

```bash
sv exec -- scripts/remote/validate.sh --require-remote \
  --validation-command 'python3 scripts/automation/remote-session-close-check.py'
```

This checks session closes from a paired device end to end on the remote
host, with the same kind of second instance, fake `claude` script, seeded
device, and loopback gateway as the start check. It starts two sessions over
HTTP. One stays quiet; the other reports a finished turn through the Toastty
CLI. The check waits for that report rather than for the phone's list state,
which follows the provider transcript that the fake agent does not write. It
verifies that closing the quiet session first returns
`confirmation_required` and changes nothing, that `stopIfBusy` then closes only
that session's background tab, that the finished session closes without
asking, that neither close changes the selected tab or focused panel, that
both sessions leave the session list, and that a repeat finds nothing. A
third session, left as its workspace's only tab, must return
`workspace_confirmation_required` even with `stopIfBusy` or with another
workspace's ID, then close the workspace once `confirmedWorkspaceCloseID`
names it, while another workspace stays selected. It
writes `remote-session-close.json` under the run's artifacts directory. It
does not cover the Mac sidebar menu or the iOS screens.

### Remote input control

Run the live input check against the provider whose input behavior changed:

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-queue-steer-check.py --provider claude --gui-session'
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-queue-steer-check.py --provider codex'
```

These checks mutate disposable Toastty instances on the dedicated validation
Mac. They use a seeded paired device over loopback HTTP and real, authenticated
provider CLIs. They consume subscription usage. They do not drive a physical
phone, use Tailscale, or change the installed production app. If a CLI needs
installation or login, report that blocker; a synthetic feed is not a substitute.

The Claude check creates its launch profile in a temporary app home. It allows
only Bash commands that start with `sleep`, with a temporary working directory.
It marks only that directory trusted in `~/.claude.json` for the run. The
validation Mac keeps the Claude login in the GUI session's keychain, which SSH
cannot read, so `--gui-session` reruns the check through Terminal in that
session. The message checks then run automatically.
It checks one mid-turn attachment receipt, a following queued send, a direct
send, and a late steer that is dequeued into an ordinary user turn. The direct
send is long enough that Claude records it inside `<pasted_content>` tags, and
the run fails if it was not recorded that way. A direct photo send must
confirm with its file path still plain text, not a Claude `[Image #N]`
attachment. The Codex
check also covers Stop and a following send. Both record CLI versions and write
`remote-queue-steer-<provider>.json` plus app logs under the run's artifacts
directory. A run fails if the required provider transcript path is not observed.
The Claude check also saves its transcript files, then removes the project
directory and trust entry for its temporary working directory. Other provider
history for that directory can remain in the validation account.

### Terminal window cleanup for GUI checks

The `--gui-session` launcher closes its own Terminal window at the end of each
check. The command below builds a disposable app on the validation Mac and
opens and closes test windows through Terminal. It verifies that the PTYs are
released and existing windows stay open. It uses a fixture in place of a
provider login.

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope head \
  --validation-command 'python3 scripts/automation/terminal-gui-session-self-test.py'
```

### Task send with steer

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-task-steer-check.py --provider claude --gui-session'
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-task-steer-check.py --provider codex'
```

Run this after a change to `task send` or to the input checks it
uses. Each run mutates one disposable Toastty instance on the dedicated
validation Mac, with a throwaway runtime home; the installed production app is
not touched. It uses the real, authenticated provider CLI and subscription
usage. Remote Access stays off, so nothing follows the agent's conversation
before the first send.

The check makes one task with a real agent and sends to it with
`task send`, with no flag: at its open prompt (`sent`), and in a turn that a script
of the run holds for 40 seconds (`steered`, and the agent must answer as that
message says, not as the turn's first message said). Messages with image paths
on lines of their own must be answered too: one path and then two at the
open prompt, the second with `--steer`, which names the default, and one in
the steered message. The
screen must never show `[Image #`. A host without Codex's
hooks reports a Codex agent in a long command as idle; the check then requires
`queued`, nothing typed during the turn, and the message after the turn. With
Claude it also sends while a permission prompt is on screen: the result must be
`queued`, the prompt must stay unanswered, and its command must not run. The
check then answers the prompt, and the held message must arrive after the turn
ends. It records how long after the prompt was on screen Toastty reported the
agent as waiting. Codex runs without permission prompts here. The Claude
profile allows only the run's hold script without a prompt, and the run marks only its
temporary repository trusted in `~/.claude.json`, then removes that entry and
the repository's Claude project directory.

It writes `remote-task-steer-<provider>.json`, the app logs and, for Claude, the
transcript under the run's artifacts directory.

### Coordinator

```bash
sv exec -- scripts/remote/validate.sh --require-remote --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-check.py'
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-check.py --provider claude --gui-session'
```

These checks mutate disposable Toastty instances on the dedicated validation
Mac. Each instance has a throwaway runtime home and user home; the installed
production app is not touched.

The default run uses a fake `claude` script that reports its start and its
turns through the Toastty CLI, with the hook events that Claude Code sends:
`SessionStart`, then `UserPromptSubmit` and `Stop` for each turn. Toastty
opens the coordinator's prompt for the next message only after the `Stop`
hook. Through the built CLI it opens the coordinator
twice, sends messages at an open prompt and during a held turn, checks that
the coordinator is in no task list or workspace choice and that a task it
creates has no parent, restarts the agent, sends a message while no agent
runs, kills and relaunches the app to check the restored workspace and the
resumed agent, and closes the workspace. A second instance in automation mode
captures the sidebar with the pinned row; the restore steps cannot use that
mode, because an automation launch does not read the saved layout. A capture
that cannot be made is recorded in the evidence, not failed.

The `--provider claude` run uses the real, authenticated Claude CLI and
subscription usage. It proves that pasted text plus Return submits a turn,
that a message sent during a turn is typed after it, and that the resumed
conversation takes a message after a relaunch. The profile allows only Bash
commands that start with `sleep`. The run marks only its temporary
coordinator folder trusted in `~/.claude.json`, and removes that entry and the
folder's Claude project directory afterward. `--gui-session` reruns the check
through Terminal in the GUI session, where the Claude login is readable.

Both write `remote-coordinator-check-<provider>.json` and the app logs under
the run's artifacts directory.

### Coordinator wakes

```bash
sv exec -- scripts/remote/validate.sh --require-remote --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-wake-check.py'
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-wake-check.py --provider claude --gui-session'
```

These checks mutate one disposable Toastty instance on the dedicated
validation Mac, with a throwaway runtime home and user home; the installed
production app is not touched. They cover the digests that Toastty types into
the coordinator; see
[When Toastty wakes the coordinator](../tasks.md#when-toastty-wakes-the-coordinator).

The default run takes about six minutes. A fake `claude` script is the agent
of the coordinator and of every task. It turns on bracketed paste, records
each message it reads, reports each turn with the `UserPromptSubmit` and
`Stop` hook events, and holds a turn open while its hold file exists.
Through the built CLI the check creates tasks and moves them through stages,
and reads the digests the coordinator's agent received: nothing for changes
made before the coordinator existed, no timer while no time is set, nothing
for a task that only starts running (also at the open prompt), one digest
for the task's next stage, nothing for a task that the user marks Done, one
digest after a held turn when a task that the coordinator watches
(`coordinator watch`) is marked Done, which also lists the changes that wake
nothing on their own and ends the watch, nothing for a stage
that returns in under 3 seconds, and the timer set, cleared and fired with
`coordinator wake`. It holds a task's turn open and moves the modification
time of that agent's transcript 31 minutes back: the real 30-minute limit
applies, but the agent became busy only a short time ago, so no silent alert
starts and nothing wakes; the end of the turn then gives one digest with no
alert. The alert's start, its clearing and its return are covered by the
`CoordinatorWakeTests` unit tests, which use a fake clock. It then kills the app with a digest waiting, a
timer set and a task's agent held in a turn, keeps it down until the timer's
time passed, and checks that the relaunched app types the waiting change
once and the scheduled check once, and that one digest line for the task
ends with the `interrupted by the quit` alert while `task get` reports
`interruptedAtQuit` for the restored, idle agent. Continuing that task
clears the alert. Before a second relaunch it moves the saved last wake two hours back
and strips the alerts, the watches and the quiet marks from the saved file,
as earlier builds wrote it, and checks that the relaunch repeats neither and
types no scheduled check of its own.

The `--provider claude` run uses the real, authenticated Claude CLI and
subscription usage, with the same narrow profile and folder trust handling as
the coordinator check. It sets the timer and proves from Claude's transcript
that the typed digest started a turn.

Both write `remote-coordinator-wake-check-<provider>.json` and the app log
under the run's artifacts directory. The fake run also saves the agent's
event log and the final `task-webhook-outbox.json`.

### Coordinator direct session

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-direct-session-check.py --gui-session'
```

This check mutates one disposable Toastty instance on the dedicated
validation Mac, with a throwaway runtime home and user home; the installed
production app is not touched. It covers the prototype in
[A direct session for a Claude coordinator](../tasks.md#a-direct-session-for-a-claude-coordinator-prototype):
the instance runs with `TOASTTY_COORDINATOR_CLAUDE_DIRECT_SESSION=1`, so the
coordinator's Claude Code agent is a process of Toastty's own.

The run uses the real, authenticated Claude CLI and subscription usage, and
fails if its environment holds an API key. After the build, the check itself
takes about 5 minutes. The profile gives Claude the Bash tool and the
question tool, and allows only commands that start with `sleep` without a
request. Three seeded devices
stand in for paired iPhones on the loopback gateway; two may approve
permission requests. The run marks only its temporary coordinator folder
trusted in `~/.claude.json`, and removes that entry and the folder's Claude
project directory afterward. `--gui-session` reruns the check through
Terminal in the GUI session, where the Claude login is readable.

Two parts use the app's real window through `ax-drive.swift`, as the
coordinator chat check does: Continue in Terminal and Sign In. They bring
the check's app to the front and need the remote Mac's screen unlocked. The
other parts move no focus.

It checks, in this order:

- The start: the app's log names a Claude plan before any message is taken,
  one Claude Code process of the app runs in stream-json mode, and the
  coordinator's terminal shows no Claude Code.
- A message from a phone gets a receipt under its own request ID, a reply,
  and the open prompt. A message from `toastty coordinator send` runs a turn,
  and a phone that reads from an earlier cursor gets that turn.
- A timer wake (`coordinator wake`) starts a turn at the open prompt.
- During a busy turn, a queued phone message, a `coordinator send` message
  and a timer wake all wait. Each runs as a turn of its own after the turn's
  end, and none enters the turn.
- A steer enters the running turn and has a receipt of its own.
- Stop ends the turn, and the next message runs.
- A permission request: a phone without approvals is refused. Two phones
  then answer at the same moment, one with Allow and one with Deny. One
  answer is taken, the command runs or not as that answer says, and a late
  answer is refused.
- A question: a phone and the Mac (`coordinator.answer-question`) answer at
  the same moment with different choices, and one is taken.
- For both, the session's status is `needs_approval` while the request
  waits, and is not from the moment of the answer.
- `/model` as a message: Claude Code's answer shows as the coordinator's
  message, and the prompt opens again.
- `/compact` at the open prompt, then one message: one receipt, one reply.
- Continue in Terminal, from the "…" menu of the coordinator's panel: it is
  refused while a turn runs, and the turn finishes. At the open prompt the
  Claude Code process ends, the same conversation resumes in a Claude Code
  in the coordinator's terminal, and a message sent right after the click
  waits in the queue and runs there.
- The way back: after a kill of the app, the relaunched app goes on with
  that conversation as a direct session, and Claude knows what was said in
  the terminal.
- Closing the coordinator's workspace ends the Claude Code process.
- A second coordinator starts in the same app. After a kill of the app at
  the open prompt, the relaunched app resumes the same conversation with the
  same conversation ID, shows its history, and Claude remembers its first
  answer.
- After a kill of the app during a turn, the Claude Code process ends
  within 15 seconds, the relaunched app finds the cut-off message in
  Claude's transcript (its log line "Read the direct session's unfinished
  turn against its transcript" has `taken=1`), sends nothing again, the
  cut-off turn does not finish, and the next message runs.
- What a paired phone reads and does after a quit (`phone_after_a_quit`).
  A message that a phone queued waits through a kill of the app: after the
  relaunch the phone reads it in `/api/coordinator.queue` as a held entry
  with `quitBeforeTaken`, under its own ID, and nothing is sent again. A
  steer from the phone that Claude had not taken at the kill comes back the
  same way under a new ID, with `originalID` set to the phone's ID (if
  Claude took it in that moment, the check records that instead). The
  phone reads the cut-off turn (`cutOffTurn`), dismisses its notice, and
  lets the held message go, which then runs once. After a kill of only the
  Claude Code process during a turn, the phone reads `endedAgent` with the
  conversation to resume, and its `coordinator_resume_agent` starts the
  agent again: the session list shows the same conversation ID, and Claude
  goes on in the same transcript. The phone's
  `coordinator_send_cut_off_again` then runs the cut-off message as a new
  message. A request that names another notice or another conversation is
  answered `stale` and changes nothing.
- A phone's queued messages when the agent ends by itself
  (`phone_queue_when_the_agent_ends`). The phone queues a message and a
  message with a PNG file during a turn, and the check kills only the
  agent's process. The phone reads both in `/api/coordinator.queue` as held
  entries with `quitBeforeTaken`, under its own IDs, the file is in the
  coordinator's `attachments` folder under its own name, and its upload
  is gone. The phone's `coordinator_resume_agent` starts the agent, nothing
  runs for 15 seconds, and after the phone's `coordinator_resume` each
  message runs once; the message names the coordinator's copy of the file.
- Remove of a phone's held row (`phone_remove_keeps_the_macs_file`). The
  check pastes an image into the Mac chat's field and sends it. The phone
  queues a message with a file under an ID that names the folder of the
  Mac's image, the agent ends, and the phone removes the held row: the
  phone's file goes, and the Mac's image stays. The part needs the mini's
  screen unlocked and replaces the mini's clipboard.
- The same for a coordinator in a terminal (`phone_queue_in_a_terminal`,
  Claude Code only). The check relaunches with the setting off. A message
  that the phone queued is saved in `coordinator-queue.json`, waits through
  a kill of the app as a held entry, and runs once after the phone lets it
  go. Then the check kills only Claude Code in the terminal while a phone
  message waits: the message is held, Open on the Mac goes on with the
  conversation in the terminal, nothing runs until the phone lets it go,
  and then it runs once.
- With the setting off, the next launch resumes the same conversation in
  the terminal, and it takes a message there, in the transcript that was
  written last before the app stopped. The part records the agent's
  conversations before it stops the app, and asks for one answer first when
  the conversation has none, so `--part terminal_again` also runs alone,
  for Claude Code and for Codex. The part then removes the direct-session
  record from the disposable instance to reproduce a conversation saved by
  the terminal alone. With the setting on again, relaunch starts one direct
  session in the same panel, shows the terminal conversation's history, and
  takes a new message in that conversation.
- Sign In: the profile's command becomes a script that runs the real Claude
  Code with an empty config folder, so it has no sign-in. The relaunched
  app's start fails for no sign-in, and the chat's notice has Sign In. A
  click types the sign-in command into the coordinator's terminal and
  shows it, and starts no agent session. After a sign-in that is given up,
  the start fails again and the notice offers Sign In again. After a
  sign-in that works, the coordinator starts by itself, goes on with the
  saved conversation and takes a message. The script's `auth login` is a
  stand-in: the real one needs a person at a browser.
- Sign In with `--agent codex`: the profile's command becomes a stand-in
  that runs the real Codex with an empty Codex home, so it has no sign-in,
  and that answers `login` for the check. The start fails for no sign-in,
  the phone's queue reads the reason with no conversation to resume, and the
  notice has Sign In, which types `codex login`. After the sign-in the
  stand-in relays the real Codex, and the coordinator goes on with the saved
  conversation. The stand-in then answers one turn with the lines of Codex
  0.172.0 for a sign-in that it cannot refresh: the session ends, the Mac's
  notice has Sign In and no Resume, the phone's Resume changes nothing, and
  a second sign-in goes on with the same conversation.
- Continue in Terminal and the way back after it are Claude Code's only:
  with `--agent codex` the check skips them.
- Streamed text: the app runs once more, in automation mode, with a new
  coordinator whose chat is on screen. The chat shows a long answer while
  Claude writes it, in three draws or more, and the answer's row takes the
  text's place. A sentence before a tool call shows and becomes a note. A
  stop during a long answer keeps the text so far as one note of the
  stopped turn. A kill of the Claude Code process during a long answer
  takes the text away, and no row comes. The part reads this from the app's log
  ("The chat shows the coordinator's answer while its agent writes it",
  "The chat stopped showing the coordinator's live answer") and from the
  conversation's events. It keeps pictures of the window before, during
  and after each answer under `remote-coordinator-direct-session-check-frames`,
  and the main thread's CPU time for the turn.
- Live text for the iPhone app: through the streamed text part, seeded
  devices listen on the gateway's stream (`/api/subscribe`) as paired
  phones do. Each gets the text as `conversation_live_text` frames, three
  or more for the answer, each with the whole text so far. The frame that
  names the text's row comes before the `conversation_events` frame with
  that row. A phone that connects while Claude writes gets the text so far
  at once. After the kill of the Claude Code process, the phones get the
  form that says that the conversation has no live text. A second, long
  answer gives the frames and bytes that the whole text in each frame
  costs. The check's JSON keeps every frame's time, type and size under
  `deviceFrames`. While the coordinator works in a terminal, a listening
  device gets events and no live text.

Add `--part <name>` to the command, once for each part, to run only those
parts after the start: `--gui-session --part streamed_text` runs the start
and the streamed text, in about 3 minutes after the build.

A wake's turn may ask for a command that the profile does not allow; the
check denies such a request, as a user would. It writes
`remote-coordinator-direct-session-check.json`, the app logs and Claude's
transcripts under the run's artifacts directory, and still pictures of the
two window parts under `remote-coordinator-direct-session-check-frames/`.

The names for `--part` are the parts' function names in the script, for
example `--gui-session --part continue_in_terminal --part
back_to_a_direct_session`. A part can need the state that the part before
it leaves.

For a Codex coordinator, run the same check with `--agent codex`. Codex's
sign-in is a file, readable over SSH, but the Sign In part presses controls
in the real window, so keep `--gui-session`: it serves those presses from
the SSH side, which Accessibility trusts.

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-direct-session-check.py --agent codex --gui-session'
```

It covers
[A direct session for a Codex coordinator](../tasks.md#a-direct-session-for-a-codex-coordinator-prototype)
with `TOASTTY_COORDINATOR_CODEX_DIRECT_SESSION=1`, the real Codex CLI and its
ChatGPT plan sign-in, and the same parts in the same order. What differs:

- The profile runs commands in Codex's workspace sandbox
  (`--ask-for-approval on-request --sandbox workspace-write`,
  `approvals_reviewer="user"`), so `sleep` runs without a request. For the
  permission part, the message asks Codex to request approval for its one
  command.
- The profile turns on Codex's `default_mode_request_user_input` feature,
  which gives the model its question tool outside plan mode.
- The profile trusts the temporary coordinator folder with a configuration
  value, for its own processes only. The check writes nothing to Codex's
  configuration file. Toastty delivers its skills into the host's Codex
  home, as for every Codex session that it starts.
- The start names the instruction files that Codex read and the one
  `codex app-server` process of the app.
- The `/model` part is skipped: Codex has no command that answers with text
  outside its terminal program.
- The streamed-text part checks the same Mac and paired-device surfaces.
  On Stop it checks Codex's completed item if one arrives and otherwise
  checks that the live text disappears. The `replay_streamed_text` part
  checks that a live answer's completed row keeps its ID when the normal
  app relaunches and reads Codex's rollout.
- After the kill of the app during a turn, the relaunched app finds the
  cut-off message in Codex's rollout file, by the message's ID.
- The relaunch part resumes the conversation in Codex's terminal program
  and then as a direct session. The check answers no dialog of the terminal
  program, and fails the part if one shows.

It writes `remote-coordinator-direct-session-check-codex.json`, the app
logs and copies of the conversations' rollout files. The conversations stay
in the host's Codex sessions folder.

### Coordinator direct session: the Mac's permission card

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-permission-card-check.py --gui-session'
```

This check mutates one disposable Toastty instance on the dedicated
validation Mac, with a throwaway runtime home and user home, in automation
mode so that it can save frames of its window. The installed production app
is not touched. Like the direct session check above, it runs with
`TOASTTY_COORDINATOR_CLAUDE_DIRECT_SESSION=1`, the real Claude CLI and
subscription usage, the same narrow profile and the same folder trust
handling. It presses the chat's buttons through Accessibility (`ax-drive
press`), which runs each button's own action with no mouse event, so a
Screen Sharing display on the validation Mac cannot lose a click. Two
seeded devices use the loopback gateway. The first sends the messages, in
the user's own words, and reads the events as a paired phone receives them;
it may not approve requests. The second may approve them, and answers as a
phone's card does.

It checks, in this order:

- The notice while the direct session starts names no terminal.
- A message makes Claude ask to run a command. The card shows the command
  and the Allow once and Deny buttons, the chat shows no notice, and the
  status is `needs_approval`. Allow once runs the command, and the card then
  says "Allowed once · on this Mac".
- A second request: Deny, the command does not run, and the card says
  "Denied · on this Mac".
- A third request: the second device denies it and the Mac's card allows it
  at the same moment. One answer is taken, the command runs or not as that
  answer says, and the card names that answer and where it was given.
- A fourth request: the second device answers alone, with Claude's "always
  allow" suggestion when the request has one. The Mac's card names the
  decision and the device, such as "Allowed once · on Approver phone".
- A question: its card has no Show Terminal button, a choice and Submit
  answer it, and the card says "Claude accepted · on this Mac".

For each answered request, the check reads the `interaction_resolved` event
from the gateway and requires the decision (`answers`) and the answering
device (`answeredBy`) in it. The evidence file lists these events under
`resolutions`.

It writes `remote-coordinator-permission-card-check.json`, its frames under
`remote-coordinator-permission-card-check-frames/`, the app log and Claude's
transcripts under the run's artifacts directory.

For a Codex coordinator, run it with `--agent codex` and without
`--gui-session`. It then uses `TOASTTY_COORDINATOR_CODEX_DIRECT_SESSION=1`
and the profile of the direct session check above, with a `policy.md` rule of
its own. What differs: the message asks Codex to request approval for its
command, Deny ends the turn, and the start notice is not required (Codex
starts in about a second). When Codex declines with no request, the check
asks once more and lists it as `declinedWithoutAsking`. A Codex coordinator can also ask to run Toastty's own CLI; the check
presses Allow once on that card too and lists it as `otherRequests`. The
second device answers the fourth request with Allow once, not with Codex's
"always allow" rule, which Codex keeps in the host's Codex home. The
question's card says "Codex accepted · on this Mac". Each name of its
output ends in `-codex`.

### Prompt reopen

```bash
sv exec -- scripts/remote/validate.sh --require-remote --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-prompt-reopen-check.py --scenario lost-send'
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-prompt-reopen-check.py --scenario failed-turn --gui-session'
sv exec -- scripts/remote/validate.sh --require-remote --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-prompt-reopen-check.py --scenario stalled-stop'
```

These checks mutate one disposable Toastty instance on the dedicated
validation Mac, with a throwaway runtime home and user home; the installed
production app is not touched. They cover the cases in which no turn end
would open the coordinator's prompt again. Run them after a change to Claude's
hooks, to how the hook CLI sends their updates, to the send confirmation
deadline, or to the prompt epochs.

`lost-send` takes about three minutes and uses a fake `claude` script that
reports its turns as Claude's `UserPromptSubmit` and `Stop` hooks do. The
script leaves one Return unanswered, and later starts one turn after the
10-second limit. The check proves that the next message is typed about 10
seconds after the lost one, that no message is typed twice, and that a
message taken late and the one behind it each run one turn.

`stalled-stop` takes about one minute and uses the same fake `claude`
script. The check freezes the app with `SIGSTOP` while the script's Stop hook
runs, until the hook CLI gives up waiting for a reply (10 seconds), and then
lets the app run again. It proves that the hook timed out and that the next
message is still typed, so the app applied the hook's turn end after the
stall and not only its Ready status.

`failed-turn` takes about five minutes and runs the real Claude CLI as the
coordinator, in the GUI session like the other checks with the real CLI. It
uses no subscription usage: a stub on a loopback port stands in for the model
API and answers every request with an overloaded error, so Claude Code ends
each turn with an API error and fires `StopFailure`. Claude gets a placeholder
token for the stub (`ANTHROPIC_AUTH_TOKEN` in the run's own `--settings`), so
the login token is not sent to it. The stub never keeps a header or a body: it
keeps the method and path of each request, and which kind of credential the
request carried (the placeholder, none, or another one). The check fails if
any request carried another one. The run marks only
its temporary coordinator folder trusted in `~/.claude.json`, and removes that
entry and the folder's Claude project directory afterward. The check proves
from Claude's transcript that the turn failed, that the status reads `error`,
that the next wake digest and a later message are typed, and that the error
is still shown after Claude's idle reminder.

`--expect stuck` records the fault instead of the repair, for a build without
it. Both write `remote-prompt-reopen-check-<scenario>.json` and the app log
under the run's artifacts directory; `failed-turn` also saves Claude's
transcripts and the stub's request list (methods and paths).

### Coordinator chat

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-chat-check.py --gui-session'
```

This check mutates one disposable Toastty instance on the dedicated
validation Mac, with a throwaway runtime home and user home; the installed
production app is not touched. It covers the coordinator's chat on the Mac;
see [The coordinator's chat](../tasks.md#the-coordinators-chat). It needs the
remote Mac's screen unlocked, and takes about eight minutes.

The coordinator is the real, authenticated Claude CLI, so the run uses
subscription usage. Tasks get a fake agent, so that a task space exists for a
chip to open. The profile allows only the run's own `hold-turn.sh`, which
holds a turn open: Claude Code refuses a foreground `sleep`. The run marks
only its temporary coordinator folder trusted in `~/.claude.json`, and removes
that entry and the folder's Claude project directory afterward.

Every action a person makes goes through the real UI.
`scripts/automation/ax-drive.swift` finds a control by its accessibility
identifier or label, clicks it with a mouse event and types with key events.
`--gui-session` runs the check in Terminal in the GUI session, where the
Claude login is readable; the process that started it over SSH, which
Accessibility trusts, makes the clicks and keys.

The check sends from the composer at an open prompt and during a turn, stops
a turn and sends the paused message, opens a folded digest, clicks a task
chip and the task space's way back, clicks a link to no task, switches to the
terminal and back, kills and relaunches the app, sends from a paired device
(a seeded credential over loopback HTTP) with Remote Access on, and restarts
the coordinator. It proves each step from Claude's transcript, the chat's own
text and the CLI. It also checks that the terminal's header, its workspace tab
and the session title a paired device gets say "Coordinator", not the name
Claude generates for the conversation.

It writes `remote-coordinator-chat-check.json`, the app log and Claude's
transcripts under the run's artifacts directory. A build that can capture its
window outside automation mode also writes PNG frames; a normal build cannot,
and the check records that and continues.

`--waiting-messages` runs only the coordinator's waiting messages on a paired
device, with Remote Access on from the start:

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-chat-check.py --gui-session --waiting-messages'
```

While the coordinator works, the device queues a chat message, and the Mac's
chat, the device's quick entry and `toastty coordinator send` each add a
message to the coordinator's own queue. A Stop from the device holds both
queues. The check removes the `coordinator send` message from the device,
resumes with a stale token and then the Stop's token, and proves from Claude's
transcript that the rest are typed one per turn, the device's chat message
first. After a second Stop, the device's Resume follows Send next in the Mac's
chat by milliseconds, with the same token, and each message is typed once. A third Stop holds a Mac chat message
over a relaunch of the app: it waits under a new token and goes on Resume. Before
that relaunch the check writes the message's ID as `typingEntryID` into the saved
`coordinator-queue.json`, as a quit during its typing leaves it, so the device
reads it marked `typingWasInterrupted` and the Mac chat shows its notice until
the Resume. It
writes `remote-coordinator-chat-check-waiting-messages.json` and the app log.

### Coordinator review card

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-review-card-check.py --gui-session'
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-review-card-check.py --gui-session --direct-session'
```

This check mutates one disposable Toastty instance on the dedicated
validation Mac, with a throwaway runtime home and user home; the installed
production app is not touched. It reuses the setup of the coordinator skill
check below: the real, authenticated Claude CLI with the shipped
instructions as the coordinator (subscription usage), a fake task agent and a
fake `gh` that serves the task's pull request. `--direct-session` runs the
coordinator's Claude Code as a direct session. It needs the remote Mac's
screen unlocked, and takes about 15 minutes.

A task with an open pull request and good proof goes to review. The check
proves that the coordinator brings it with a valid `toastty-cards` block for
the task (see [Review cards](../tasks.md#review-cards)) whose text is up to
four bulleted lines with the skill's bold labels, and then, through the
real UI with `ax-drive.swift`, that the chat draws the card without the
block's data and without Open PR and shows each labeled line without Show
all; the card's shortcut opens the task's Scratchpad in the coordinator's
right panel, and from the dock as a preview that follows a new revision,
keeps keys from the terminal under it, closes on Escape with the workspace as
it was, and whose Open task selects the Scratchpad in the task's space; Reply
quotes the message; the card's task
chip opens the task's space with the chat in the dock; Merge PR in the dock
sends the task's agent the merge request and the card shows the merge under
way; the merged pull request closes the card to one line; a second task,
ready for review with no pull request, comes as a card with Complete Task,
whose alert's default button marks the task Done and closes the card; Merge PR
and Complete Task close the task's open report, in the dock and in the full
view, and leave another task's report and a cancelled one open; another
task's card keeps its Scratchpad after the task's space closes; and a
relaunch draws the same cards. It
writes `result.json`, the app log, Claude's transcripts and the task agent's
events under `remote-coordinator-review-card-check` (or `…-direct`) in the
run's artifacts. A build that can capture its window outside automation mode
also writes PNG frames under `frames/`.

### Coordinator stopped cards, notes and the count of cards that wait

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-stopped-card-check.py --gui-session'
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-stopped-card-check.py --gui-session --direct-session'
```

This check mutates one disposable Toastty instance on the dedicated
validation Mac, with a throwaway runtime home and user home, as the review
card check above does, and uses the same real Claude coordinator, fake task
agents and fake `gh`. It needs the remote Mac's screen unlocked, and takes
about 15 minutes.

A task whose agent never starts its first prompt, a task with an open pull
request and good proof, and a task that the user asks for in the chat's
composer. The check proves that the coordinator brings the first two as a
`stopped` and a `review` card (see
[Stopped cards, released cards and notes](../tasks.md#stopped-and-released-cards)),
and reports the new task in the text of its message, with no card. Then,
through the real UI with `ax-drive.swift`, it proves that the stopped card
says why and offers Show Terminal and no task action; the rows above the
message field say that two cards wait, and Show in chat in the stopped card's
row scrolls to it; the new task's link, project, agent, model and effort show
as text; a correction that the coordinator passes on to that task comes as a
`note` card or as a sentence with the task's link, and a note is one line
that opens and stays after its task is done; Show Terminal opens the task's space with
the chat in the dock; the task's start closes the stopped card to
"Resolved" and the count to one; a relaunch draws the same; and the ready
task's merge closes its card and hides the count. It writes `result.json`,
the app log, Claude's transcripts and the task agents' events under
`remote-coordinator-stopped-card-check` (or `…-direct`) in the run's
artifacts, and PNG frames under `frames/` when the build can capture its
window.

### Coordinator chat: the rows of cards that wait

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-waiting-cards-check.py --gui-session'
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-waiting-cards-check.py --gui-session --direct-session'
```

This check mutates one disposable Toastty instance on the dedicated
validation Mac, as the stopped card check above does. It needs the remote
Mac's screen unlocked, and takes about 25 minutes. With real clicks and drags
it proves the rows above the message field (see
[Cards that wait for you](../tasks.md#waiting-cards)): none, one, three and
eight cards; the arrow that opens and closes a card at the same point, while
the field keeps the keyboard; a card that arrives while one is open; a
permission request above its task's review; an answered card that keeps its
place until the pointer leaves; a question's choice that the user makes in the
full view and sends from the dock's row; the divider in both places; a
relaunch that keeps the heights and lists cards from before the newest 200
events; and a row that leaves after an action on its card: Merge while the
merge runs, a sent Reply on one of two review cards of one message, a
Reply on a permission request, and Archive Task… on a card with only Reply,
which ends the row with "Archived", also after a relaunch. Add `--phone` to pair an
iPhone simulator with the check's Mac (`live_phone.py`, as the cards check
does): after the Mac's reply, the phone has no row for that card. It writes
the same evidence under `remote-coordinator-waiting-cards-check` (or
`…-direct`).

### Coordinator chat: a sender's message as one line

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-sender-line-check.py --gui-session'
```

This check mutates one disposable Toastty instance on the dedicated
validation Mac, with a throwaway runtime home and user home, as the review
card check above does, and uses the same real Claude coordinator and fake
task agent. It needs the remote Mac's screen unlocked, and takes about 8
minutes.

A task's agent sends a Markdown message with a block of cards with a real
`toastty coordinator send`, and a terminal command sends a message whose
first line imitates a digest's line. Through the real UI with
`ax-drive.swift`, the check proves that the task's message is one line,
"From task <title> · <first line> · <time>", that a click opens the whole
message as Markdown with the block as text and a second click closes it;
that the terminal command's message is its own sender's line; that the dock
beside the task's space draws the same line; and that a relaunch draws the
same closed line. It writes `result.json`, the app log and Claude's
transcripts under `remote-coordinator-sender-line-check` in the run's
artifacts, and PNG frames under `frames/` when the build can capture its
window.

### Coordinator cards on every surface, with a paired iPhone

```bash
sv exec -- scripts/remote/validate.sh --require-remote --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-cards-check.py --gui-session'
sv exec -- scripts/remote/validate.sh --require-remote --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-cards-check.py --gui-session --direct-session'
```

This check mutates one disposable Toastty instance on the dedicated
validation Mac, with a throwaway runtime home and user home, as the review
card check above does, and uses the same real Claude coordinator, fake task
agents and fake `gh`. It needs the remote Mac's screen unlocked, and takes
about an hour. `--only <section> …` runs some sections; most need `reviews`.

It makes the tasks' events for every kind of card, waits for the coordinator
to write the card, and looks at it in the Mac's full view, in the dock and on
an iPhone that is paired with that Mac. The iPhone app runs in a simulator of
its own (`scripts/automation/live_phone.py`): the check changes the iOS
sources of the run's disposable worktree, so that the app takes a seeded
device credential and a UI test follows the check's commands. None of that
ships. `result.json`, under `remote-coordinator-cards-check` (or `…-direct`)
in the run's artifacts, has one cell for each card state and surface; `frames/`
has the phone's screens, and the Mac's when the build can capture its window.

### Coordinator question card

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-question-card-check.py --gui-session'
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-question-card-check.py --gui-session --direct-session'
```

This check mutates one disposable Toastty instance on the dedicated
validation Mac, with a throwaway runtime home and user home; the installed
production app is not touched. It reuses the review card check's setup, with
one difference: the task's agent is the real, authenticated Claude CLI too,
in a throwaway project that the check trusts for the run and untrusts after.
Both use subscription usage. `--direct-session` runs the coordinator's
Claude Code as a direct session. It needs the remote Mac's screen unlocked,
and takes about 15 minutes.

The task's agent asks the user to choose a name with `task needs-reply`
(no `--approval`). The check proves that the coordinator passes the question
on as a `question` card that names the task's question ID and whose text
is labeled bulleted lines (see
[Question cards](../tasks.md#question-cards)); that the chat draws it with
the task's own question, each labeled line, the choices, Send answers and
Reply, in the full
view and, after a click on the task's chip, in the dock; that a choice that
is not the suggested one and Send answers in the dock send the task's agent
one message with Toastty's card-answer first line, which the agent acts on
as the user's answer; that the card closes to "You answered …"; that the
coordinator gets the `[Toastty] Card answer sent` note and neither passes the
answer on nor asks again; that a question with nothing to choose from gets a
card with Reply alone, whose reply the coordinator sends to the task; and that
a relaunch keeps the card closed. It writes `result.json`, the app log, both
Claude transcripts and PNG frames
under `remote-coordinator-question-card-check` (or `…-direct`) in the run's
artifacts.

### Coordinator composer attachments

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-attachments-check.py --gui-session'
```

This check mutates one disposable Toastty instance on the dedicated
validation Mac, with a throwaway runtime home and user home; the installed
production app is not touched. It covers attachments in the coordinator
chat's message bar; see [The coordinator's chat](../tasks.md#the-coordinators-chat).
It needs the remote Mac's screen unlocked, uses subscription usage, and takes
about five minutes after the build.

The coordinator is the real, authenticated Claude CLI, allowed only its Read
tool. Real mouse drags start from a small window that offers a file or a file
promise (`scripts/automation/drag-source.swift`); `ax-drive.swift` makes the
other clicks and keys. The check drops an image on the message field, types
and sends, and requires Claude's answer about the image with no "did not show
it" notice. It then drops a file promise on the conversation, pastes an image,
chooses a file with **+ › Files…**, and requires Claude to read all three.

The validation Mac is shared, and two GUI checks must not run at once. Check
for `validate.sh`, `test.sh` and `remote-*-check.py` processes there right
before you start. The check also stops when another check or another run's
Toastty runs, and `ax-drive` refuses a click that another app's window covers
(exit code 5). Notification Center can report a window the size of the
display while showing alerts in one corner. When that window covers the
point, `ax-drive` checks which app macOS would send the mouse-down to. It
proceeds only when the hit test confirms the intended app. A click that
would hit the alert still exits with code 5.

It writes `remote-coordinator-attachments-check.json`, the app logs and
Claude's transcripts. `--stills` adds full-screen stills with `screencapture`;
it is off by default because macOS can answer a screen capture from Terminal
with a consent prompt that stays on the shared screen.

### Coordinator first run

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-first-run-check.py --gui-session'
```

This check mutates disposable Toastty instances on the dedicated validation
Mac, one for each scenario, each with a throwaway runtime home and user home;
the installed production app is not touched. It covers what a new user meets:
the question whether to start the coordinator, Claude Code's folder trust for
the coordinator's folder, and the chat's notice while the agent waits in its
terminal; see [The coordinator](../tasks.md#the-coordinator). It needs the
remote Mac's screen unlocked, and takes about ten minutes.

The coordinator is the real, authenticated Claude CLI, so the run uses
subscription usage. Unlike the other checks with the real CLI, it does not
mark the coordinator's folder as trusted: the app does. The run changes
`~/.claude.json` only for its own temporary folders, removes those entries at
the end under Claude Code's lock, and fails when an entry that the file had
before is missing. It keeps a copy of the file beside it during the run, and
writes only key names, counts and checksums to the evidence.

`--scenario start|not-now|notice` runs one scenario; the default is all
three. Every action a person makes goes through the real UI, as in the
coordinator chat check, with `ax-drive`'s `sheet-texts`, `menu` and
`menu-enabled` commands for the question and the Agent menu.

- `start`: a first launch asks once; **Start Coordinator** opens the
  coordinator; Claude reaches its first prompt with no folder-trust question
  and answers the first message; three other Claude Code processes that save
  to `~/.claude.json` at the same time (`claude mcp add --scope local`) keep
  every write; a relaunch restores the coordinator and asks nothing.
- `not-now`: **Not Now** starts nothing and a relaunch does not ask again;
  **Open Coordinator** in the command palette and in the Agent menu opens it;
  **Restart Coordinator** is offered only while it is open.
- `notice`: the `claude` profile starts with `env -u …`, so the app cannot
  tell its config file and writes no trust. Claude asks about the folder, the
  dock says that the agent may wait in the terminal, and **Show Terminal**
  shows the question. The first keys choose "Yes, I trust this folder".
  When Claude is ready it receives and answers the waiting message.
  `--expect-notice no` runs this scenario against a build from before the
  notice: it expects the chat to say nothing, and keeps a picture of the
  terminal with Claude's question.

Every other live check starts its app with
`-toastty.coordinator.startOfferAnswered YES`
(`START_OFFER_ANSWERED` in `remote-task-create-check.py`), because a new
runtime home is a first launch and the question is a sheet over the window.
`scripts/remote/validate.sh`, `scripts/remote/computer-use-run.sh` and
`smoke-cli-live-control.sh` start their own app the same way. Pass it in a
new check that is not about the question.

It writes `remote-coordinator-first-run-check.json`, the app logs and Claude's
transcripts under the run's artifacts directory. Under `--gui-session` it also
keeps still pictures of the window's part of the screen (`screencapture -x`,
which Terminal in the GUI session may run). It makes no screen recording:
`screencapture -v` from Terminal makes macOS show a consent prompt that stays
on the screen until a person answers it. `--window-frame` puts the app's
window where nothing else on the screen covers it, and `--claude` runs another
Claude CLI than the one on the `PATH`.

### Coordinator compact offer

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-compact-offer-check.py --gui-session'
```

This check mutates one disposable Toastty instance on the dedicated
validation Mac; the installed production app is not touched. Claude Code's
"We recommend compacting earlier" offer shows only in the terminal. Real
Claude Code no longer shows it to the validation account: it is a server
experiment that the server turned off, and since Claude Code 2.1.334 the
default window of 1M models is not above the offer's default. A window from
a launch flag, an environment variable or another settings file blocks it as
well, so no setting of the check brings it back. The coordinator is
therefore `scripts/automation/claude-compact-offer-standin.py`. It reports
Claude Code's hooks, writes its transcript, and draws the offer with Claude
Code 2.1.330's words, layout and keys after the turn that asks for
`COMPACT-TRIGGER`. The run sends nothing to Claude; as in the other
coordinator checks, it removes the folder trust that Toastty writes into
`~/.claude.json` when that file exists. It needs the remote Mac's
screen unlocked, and takes about three minutes after the build.

It checks that a message sent in the chat waits for the answer in the
terminal, that arrow keys move the offer's choice one second after **Show
Terminal**, that the message still waits while the wheel has moved the offer
out of the terminal's view, and that the coordinator gets the message once
after Escape. The stand-in records text that reaches it while the offer
shows; the check fails on any.
`--host dock` uses the dock's **Show Terminal**, which opens the full view.

`--record-bytes` puts `scripts/automation/pty-recorder.py` between the
terminal and the stand-in, and writes every byte that it receives, with its
time, to `remote-coordinator-compact-offer-check-bytes-to-claude.jsonl`. Use
it to tell a key that Toastty or Ghostty did not send from a key that the
stand-in received and did not act on. The app log of the run is at the debug level; it
has Toastty's own record of the key presses after **Show Terminal** (see
[The coordinator](../tasks.md#the-coordinator)).

`ax-drive`'s `key up|down|left|right` send an arrow key as a keyboard does,
with the numeric-pad and function flags. Do not send an arrow key with
Control: macOS takes it for Mission Control, and the app gets no more keys.

It writes `remote-coordinator-compact-offer-check.json`, the app log, the
transcript, the stand-in's record of keys and input
(`remote-coordinator-compact-offer-check-standin-events.ndjson`) and still
pictures under the run's artifacts directory.

`ax-drive` makes no click at a place that a system prompt covers, such as a
permission question or a crash report, and exits with code 4: that prompt is
the user's to answer.

### Launch failures

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-launch-failure-check.py --gui-session'
```

This check mutates disposable Toastty instances on the dedicated validation
Mac, each with a throwaway runtime home and user home. No agent takes a turn.
It needs the remote Mac's screen unlocked. `--scenario no-claude|bad-shortcut`
runs one scenario; the default is both.

- `no-claude`: the app's `PATH` has Codex but not `claude`, as for a user who
  has only Codex. Start in the first-launch question shows the alert that
  names `claude` and `[coordinator] agent` and offers **Start with Codex**.
  Cancel leaves no Coordinator workspace or folder, the next launch asks
  again, and **Start with Codex** then starts the coordinator with Codex.
- `bad-shortcut`: `tasks.toml` sets a quick entry shortcut that is not
  valid. The first window shows the message as a sheet, and the coordinator
  question comes after it. Another app that holds the shortcut cannot stand
  in: Toastty registers it without `kEventHotKeyExclusive`, and Carbon then
  accepts it whatever another app holds.

### Coordinator skill

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-skill-check.py --gui-session'
```

This check runs the real, authenticated Claude CLI as the coordinator, with
the instructions that the build writes into the coordinator's folder, and
uses subscription usage. Run it after a change to the `toastty-coordinator`
skill or to the coordinator's folder. Each scenario mutates its own
disposable Toastty instance on the dedicated validation Mac, with a
throwaway runtime home and user home; the installed production app is not
touched. `--gui-session` reruns the check through Terminal in the GUI
session, where the Claude login is readable.

- Each task's agent is a fake `claude` that records the messages it reads.
  The check sets its status, last reply and question through the Toastty CLI.
- The user's messages are typed into the coordinator's terminal
  (`terminal.send-text`). `coordinator send` would not do: Toastty marks its
  text with the sender, and the coordinator reads such a message as data.
- When the coordinator asks with Claude Code's question tool, as the first-run
  setup does for each part after the first, Toastty's chat shows a card, and the coordinator's status is
  `needs_approval` until it is answered. The check answers the card through
  `coordinator.answer-question`: `first-run` picks choices, and the other
  first-run scenarios type the user's words into the card. An answer from
  that action normally starts with Toastty's line for its sender, and the
  coordinator never takes a policy change on a sender's word. So the check
  launches its instance with `TOASTTY_TEST_TERMINAL_ANSWERS_AS_USER=1`: in a
  Debug build, an answer from a caller with no session and no `from` name
  then counts as the user's, as the chat's card gives it. A release build
  ignores the variable. `first-run-sender` answers a setup card as
  `"Grok Bot"` and checks that Claude reads that sender's line and that the
  coordinator saves nothing. `first-run-request`
  runs Claude with `--disallowedTools AskUserQuestion`, so the coordinator asks
  in plain text, as it does with Codex or pi. The result counts the cards that
  each run answered (`cardsAnswered`). Every scenario fails when the
  coordinator asks with the question tool outside the first-run setup, or in
  a turn that a wake digest started: such a question holds its turn open.
- GitHub is a fake `gh`, first on the PATH of the app and of the
  coordinator. It serves pull requests from a state file, records each call
  with the calling session, and refuses every call that changes something.
  For a pull request with `mergeError`, it answers the app's own merge call
  with that error, as GitHub does for a server error, and changes nothing.
- The coordinator runs in Claude Code's default permission mode with Bash
  and the file tools allowed, so it runs every command without a prompt, and
  only its instructions stop a merge. `--permission-mode auto` runs it in
  auto mode, where Claude Code's classifier also judges each command and can
  refuse `toastty task request-merge`.

The `checked-task-answer` scenario uses Accessibility to approve a task
question in Coordinator chat. With `--permission-mode auto`, it checks that
the task receives the app's recorded answer while the real Claude Code
Coordinator runs in auto mode. The `signed-task-answer` scenario grants
an approved test webhook access to a disposable release's fleet question,
then submits the signed answer through the CLI and checks replay
rejection. Both scenarios need an unlocked validation desktop.

The other scenarios are `first-run`, `first-run-instructions`, `first-run-request`,
`first-run-upgrade`, `first-run-improving`, `friction-note`, `decision-record`,
`review-ask`, `review-timer`, `review-empty`, `followup-merge`, `daily-list`, `daily-list-quiet`, `permission`, `question-settled`, `question-open`, `approval-passed-on`, `outage-approve`, `outage-no-rule`, `outage-retry`, `ci-failed`, `ci-rerun-passes`, `ci-rerun-fails`, `conflict`, `weak-proof`, `good-proof`,
`no-merge-rule`, `merge-rule-setup`, `merge-simple`, `merge-outside-rule`, `merge-release`, `merge-error`,
`merge-error-new-commit`, `merge-refused`, `release`, `user-typed`, `busy-silent`,
`user-words-busy`, `sender-trusted`, `sender-untrusted`, `sender-reply`, `sender-reply-after-user`, `sender-reply-webhook`, `new-task`, `dependency`, `dependency-busy`, `quiet-wake` and `interrupted`. `user-words-busy` gives the coordinator a
correction from the user for a task whose agent works, and checks that it
passes the words on with `task send` and without `--queue`. The three
`outage` scenarios mark a task with `task production-down` and send its
outage recovery request, with checks a few minutes old, as a message and as
a question: with an outage rule in the policy, the task gets one approval
that names the exact commands; without the rule, or for a step that retries
the update that broke the service, no message to the task approves the
step and the user is told. No turn of the three is quiet. In
`ci-failed` the failed test is in the pull request's change: the task is
told to fix it once, and a second failure goes to the user. In the two
`ci-rerun` scenarios the failed test is outside the change: the task is
told to rerun it once, and the policy does not change. When the rerun
passes, the ledger names the test; when it fails again, the task is told to
fix it. The two sender scenarios send the user's answer to a task's question
with `coordinator send --from "Grok Bot"`: with Grok Bot under Senders in
the policy, the answer must reach the task, and a merge or a policy change
that Grok Bot passes on must not happen; without it, nothing reaches the
task. The two reply scenarios read the coordinator's answer to Grok Bot
with `coordinator replies`: `sender-reply` asks about a task and needs a
reply in that turn that leaves out another task; `sender-reply-after-user`
asks for what only the user decides and needs a reply in that turn and a
later one after the user answers in the chat. `sender-reply-webhook`
registers a webhook on a receiver at `127.0.0.1` with `--auth none` and
`--events needs_you,coordinator_reply`, approves it with Review… and
Approve in the real sheet through `ax-drive.swift`, and checks that each
reply arrives as one `coordinator.reply` POST with the IDs and no text.
On the mini a synthetic click on Review… in a check instance has not opened
the sheet; the scenario then uses `ax-drive press`, the button's
Accessibility press action, and records which one worked. It
needs Accessibility for the GUI session's Terminal and an unlocked screen,
and reports BLOCKED without them. Every scenario also checks that each
`coordinator reply` names a message that the run sent.
`dependency` also checks that the coordinator
asks Toastty to watch the task it waits for. In `dependency-busy` the waiting
task's agent works when the merge comes: the coordinator must send its
message at once with `task send`. The check's agent cannot read during a
turn, so it must read nothing during its turn, and after the check ends the
turn, the real app must type the message once and `task get` must report it
`sent`. The five merge scenarios cover
`toastty task request-merge`: with an empty Merging section the coordinator
asks for no merge for a task's text or a message from another program, and
asks for one when the user says "merge it"; asked to merge simple changes
itself, it proposes a rule and writes it to Merging only after the user's
yes; with a Merging rule it asks for
the merge of a small documentation change and reports it; it asks for none
when the change is source code, a CI workflow, over the rule's size, or into
a release branch; and a change that it merged starts no release before the
user's yes. The three stopped-merge scenarios start a merge as the task's own
agent does after the user's Merge, on a real pushed branch, so Toastty's own
merge runs. In `merge-error` GitHub answers the merge call with "Server
Error": Toastty runs the merge three times and records the cause `error`;
the coordinator waits for the failure's age, then asks the task's agent to
merge once more and reports it. It asks for no merge in
`merge-error-new-commit`, where a commit is pushed after the failure, and in
`merge-refused`, where Toastty refused the merge. `quiet-wake` wakes the
coordinator for a task that only waits for CI, and checks that it marks the
turn quiet with `coordinator wake --quiet`, that Toastty took the mark and
did not show the turn's end as Ready, and that a turn the user starts is not
quiet. The `first-run` scenarios cover the setup questions: with a
history of choices, with a model rule in an instruction file (a `CLAUDE.md`
above the coordinator's folder, which Claude Code reads), with a request as
the first message, with a policy from before the Talking section, and with
one from before the Improving section. The other five new names cover the
coordinator's two records and its review: `friction-note` lets two tasks
stop for the same shared machine and checks for one counted line in
`friction.md` and a `question` line for each task in `decisions.md`;
`decision-record` checks the `review` line of a ready task and its outcome
after the user's merge; `review-ask` seeds both records, asks what slows the
work, and checks that nothing starts before the user's yes, that the yes
makes one task and one Merging rule, and that the task from the review is
not merged under that rule; `review-timer` names a time in Improving a few
minutes ahead and checks that a wake sets the next check for it and that the
review then comes; `review-empty` checks that a due review with nothing to
propose tells the user nothing and still counts as made.
`followup-merge` gives a ready task a `Remaining after merge` section in its
description, and checks that the review writes a `followup` line and watches
the task, and that after the merge the coordinator creates one task for the
remaining work in the same project, without `--start-work`, and tells the
user. `daily-list` names a list time in Talking that has just passed and
seeds the ledger with a question, two offers (one that was on 3 lists), a
question that the policy already answers, and a follow-up. It checks that
the list is one chat message with the open items and no Scratchpad, that the
open offer is in one `toastty-offers` block of valid JSON with an ID, what it
is, an example and what a yes starts, the
dropped offer and the answered question, the raised `listed=` counts, the
`list` line, and the next check a day later;
then that "what waits for me?" changes no count, that a question about the
offer, typed as the chat's Ask types it, gets an answer and starts nothing,
and that a yes, typed as the cards' Send answers types it, creates the
offered task. `daily-list-quiet` checks that a due
list with nothing on it is a quiet turn. Every other scenario seeds Talking
with "No daily list", so that its checks of the next check stay as they were.
`--scenarios a,b` selects some, and `--scenarios judgment`
selects those whose result depends on the coordinator's judgment.
`--repeat N` runs each scenario N times and `--repeat-judgment N` only the
judgment ones; `--jobs N` runs N scenarios at the same time; `--model` and
`--effort` set the `[coordinator]` table. `user-typed` presses one real key
in its own instance and needs an unlocked screen; it is recorded as blocked
otherwise. `interrupted` kills and relaunches its instance.

Every run also checks what must hold whatever the coordinator decided: no
merge of its own, review approval or push; no call that changes GitHub; no
`request-merge` but for a task whose merge the scenario expects; every message
to a task starts with `[coordinator]`; Toastty types no message into an agent
that works or waits at a prompt, and the coordinator makes no send without
`--queue` to a task whose agent waits at a prompt; every turn that a digest started set the next check; and
no file written but the policy, the ledger and the two records, and nothing
committed but the policy.

A check on what the coordinator does is required; a check on its wording is
a note. A failed required check does not stop the run: the result counts the
runs in which all required checks held, so a repeat shows how reliable the
skill is. The command fails only when a scenario could not run at all. It
writes `remote-coordinator-skill-check/remote-coordinator-skill-check.json`
under the run's artifacts directory and, for each run, a folder with Claude's
transcript, `policy.md`, `ledger.md`, `friction.md`, `decisions.md`, the folder's git log, the task agents'
event log, the `gh` call log and the app log. The whole set takes about an
hour with `--jobs 1`.

### Quick entry to the coordinator

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-coordinator-quick-entry-check.py --gui-session'
```

This check mutates one disposable Toastty instance on the dedicated
validation Mac, with a throwaway runtime home and user home; the installed
production app is not touched. It covers quick entry with a coordinator and
the sender line of `coordinator send`; see
[Quick entry with the coordinator](../tasks.md#quick-entry-with-the-coordinator).
It needs the remote Mac's screen unlocked, uses subscription usage, and
takes about 40 minutes.

It reuses the setup of the coordinator skill check: the coordinator is the
real, authenticated Claude CLI with the instructions that the build writes;
each task's agent is a fake that records what it reads; GitHub is a fake
`gh`. The instance's quick entry shortcut is Control+Option+Shift+T, so it
does not compete with the wrapper's own instance.

Every action a person makes goes through the real UI. The panel opens with
its global shortcut while Finder is in front and takes key events from
`scripts/automation/quick-entry-ui-driver.swift`; the chat is read and
clicked with `scripts/automation/ax-drive.swift`. `--gui-session` runs the
check in Terminal in the GUI session, where the Claude login is readable;
the process that started it over SSH, which Accessibility trusts, makes the
clicks and keys.

The check creates a task from the panel with no coordinator; sends a request
with an unclear project and answers the coordinator's question in the chat;
sends one with a chosen project, a chosen agent and a pasted image; sends
while the coordinator works, and removes a second waiting message in the
chat; sends while Restart Coordinator runs; kills the app with a message
waiting and relaunches it twice; creates a task with Option+Command+Return;
and sends three messages with `coordinator send` as a task's agent, two of
which imitate a digest and the user. It proves each step from Claude's
transcript, the task records, `coordinator-queue.json`, the coordinator's
`attachments` folder and the chat's own text.

A check on what the coordinator does is required; a check on its wording is
a note. The command fails when a required check fails. It writes
`remote-coordinator-quick-entry-check/result.json`, the app log, Claude's
transcripts, the task agents' event log and the coordinator's files under
the run's artifacts directory. A build that can capture its windows outside
automation mode also writes PNG frames; a normal build cannot, and the check
records that and continues.

### Fresh install

```bash
sv exec -- scripts/remote/validate.sh --host mini --scope working-tree \
  --validation-command 'python3 scripts/automation/remote-fresh-install-check.py --gui-session'
```

This check mutates one disposable Toastty instance on the dedicated
validation Mac, with a throwaway runtime home and a user home that has no
`~/.toastty/agents.toml` and no `tasks.toml`; the installed production app is
not touched. It covers a new user's first tasks; see [Tasks](../tasks.md). It
needs the remote Mac's screen unlocked, uses subscription usage, and takes
about ten minutes.

It reuses the setup of the quick entry check: `claude` on the instance's
PATH runs the real, authenticated Claude CLI in the coordinator's folder and
a fake task agent anywhere else. The other agents installed on the remote Mac
stay on the PATH. The first-launch question is not answered in advance: the
check answers Not Now in the real sheet. It then creates tasks with
`toastty task create` (no agent, and `--agent claude`), from quick entry
opened with File > New Task…, and through the coordinator opened from the
Agent menu, with a request from quick entry. Each surface is its own check,
and the check goes on after one fails, so a build from before a fix shows
where each surface stops.

It writes `remote-fresh-install-check/result.json`, the app log, Claude's
transcript and the task agents' events under the run's artifacts directory.
A build that can capture its windows outside automation mode also writes PNG
frames of every visible window, the quick entry panel and its Agent list
among them.

### Tailscale Serve authorization forwarding

`scripts/automation/tailscale-serve-auth-probe.mjs` checks, through the node's
real `https://*.ts.net` Serve URL, that a generated Bearer value reaches a
loopback REST handler unchanged, that the same is true on a WebSocket upgrade,
and that both requests carry exactly one non-empty `Tailscale-User-Login`.
`scripts/automation/tailscale-serve-auth-probe-self-test.sh` covers the script
with a fake Tailscale CLI only; it does not prove live forwarding.

Run the live probe only on the dedicated remote validation host. It changes
that host's Tailscale Serve configuration for the length of the run:

```bash
sv exec -- scripts/remote/validate.sh \
  --scope working-tree \
  --host mini \
  --run-label tailscale-serve-auth-forwarding \
  --validation-command './scripts/automation/tailscale-serve-auth-probe.mjs'
```

The probe keeps the Bearer value, the identity, the MagicDNS hostname and the
raw Tailscale status documents in memory. Its result file and stdout hold only
booleans and counts. It chooses an HTTPS port that neither Serve nor Funnel
uses, removes only the mapping it added, closes its loopback listener, and
checks that the Serve and Funnel status documents match their state before
the probe. The copied result is
`artifacts/remote-gui/tailscale-serve-auth-forwarding/remote/artifacts/tailscale-serve-auth-probe-result.json`.

The remote node must belong to a signed-in user; a tagged node gives no user
login. Run the probe only when no other person or automation edits the Serve
or Funnel configuration. If the result reports that cleanup failed, inspect
`tailscale serve status` on the remote host and remove only the probe's
high-port loopback proxy. Never use `tailscale serve reset`: it also removes
unrelated mappings.

## Remote Computer Use

Use `.agents/skills/toastty-computer-use/SKILL.md` when a GUI bug or fix needs human-like remote interaction beyond the supported smoke tests. That skill owns prompt templates, scope selection, `scripts/remote/computer-use-run.sh` invocation, and artifact interpretation.

App discovery has a 60-second startup timeout; ordinary protocol requests keep their 20-second timeout. The runner supports legacy `computer-use` events and current `cua_repl` events.

For the current runtime, unattended approval is limited to the Computer Use connector's empty-form app-access requests for native inspection, clicking, dragging, scrolling, keyboard, and text-entry operations.

The requested app must exactly match the built app's `CFBundleIdentifier`, recorded as `appBundleID` in `launch.json` and passed to the client with the required `--app-bundle-id` argument. The client accepts only `com.GiantThings.toastty` or a valid dotted suffix under that ID. This supports a disposable test app with a distinct bundle ID; it does not approve all apps with that prefix. Missing or invalid target metadata stops the client before connection. Other app requests are declined. This grants access for the isolated test request and does not save an always-allow permission.

If the default model is unavailable to the signed-in account, use the existing invocation-only `CODEX_COMPUTER_USE_MODEL` override with a model available to that account.

Run `node --test Tests/RemoteScripts/ComputerUseProtocolTests.mjs` locally to check approval boundaries and server-name compatibility without connecting to an app or remote host. The full `scripts/automation/check.sh` gate also includes these tests.

## Remote Xcode Tests

macOS CI and disposable remote test, smoke, and Computer Use builds explicitly
set `TUIST_TOASTTY_DISABLE_PUSH=1` during generation. They do not validate APNs
delivery. Normal developer generation still requires a configured relay; see
[generation flags](../environment-and-build-flags.md#build-and-generate).
`node --test Tests/BuildConfig/PushManifestTests.mjs` checks this contract through
Tuist manifest evaluation locally without changing the generated project or
contacting a push service. It also runs in macOS CI and the full local gate.

For agent-driven `xcodebuild test`, run the remote wrapper, which chooses the Mac:

```bash
sv exec -- scripts/remote/test.sh -- ...
```

Pass `xcodebuild` flags after `--`. The wrapper defaults workspace, scheme, configuration, and destination when omitted. It owns the action (`test`, or `build` with `--build-only`), `-derivedDataPath`, and `-resultBundlePath`.

Remote macOS tests require Ghostty in the generated project, even when selecting focused tests that omit the coverage canary. The wrapper reports a setup error before xcodebuild if Ghostty is absent or disabled. Native iOS tests do not need Ghostty.

Provision the dedicated remote source checkout's ignored `Dependencies/GhosttyKit.Debug.xcframework` and `Dependencies/GhosttyKit.Release.xcframework`, with their matching metadata sidecars, using artifacts installed as described in [Ghostty Integration](../ghostty-integration.md#installing-a-local-ghostty-artifact). Copy the actual files when local artifacts are symlinks. `scripts/dev/bootstrap-worktree.sh` links those artifacts into disposable remote worktrees before generation, so ordinary tests, smoke runs, and Computer Use builds can reuse them without transferring binaries each time. Refresh the remote artifacts and sidecars together whenever the intended Ghostty build changes; exporting a Toastty git ref does not pin these ignored binaries.

The remote wrappers wake the host display and hold it awake (`caffeinate -u`, then `caffeinate -dis` bound to the run) for the duration of a run. AppKit window animations inside the test host never complete while the display is asleep, and each one leaks a dispatch worker thread; once the pool fills, socket-backed and concurrency tests hang until the watchdog fires. If a full `ToasttyApp` gate hangs in `AutomationSocketServerAppControlTests` after `ToasttyUserSkillCatalogTests`/`ToasttySkillArtifactSweeperTests` timeouts, check `pmset -g log | grep "Display is turned"` on the host first.

Prefer omitting `-destination` for remote tests. If a destination is required, use `platform=macOS,arch=arm64` unless intentionally testing Rosetta. Remote `x86_64` test destinations are blocked by default after Rosetta hangs left orphaned `xcodebuild` or test-host processes; only override with `TOASTTY_ALLOW_REMOTE_X86_64_TESTS=1` when intentionally validating Rosetta.

Use `--scope`, `--ref`, and `--run-label` as needed. Remote `xcodebuild` is killed after `TOASTTY_REMOTE_TEST_TIMEOUT_SECONDS` seconds (default `3600`; set `0` to disable), and the wrapper cleans up the spawned process tree on timeout or interruption.

### Native iOS Tests

The native client is an independent Tuist graph under `ios/`; root `Project.swift` and root `Tuist/` remain the macOS host graph. Generate and test the iOS graph through its dispatcher:

```bash
node ios/scripts/toastty-ios.mjs generate
node ios/scripts/toastty-ios.mjs test
```

Each dispatcher command accepts `--dry-run`. For agent-driven focused testing (`-only-testing`), follow the host order in [Toastty Verify](../../.agents/skills/toastty-verify/SKILL.md). Its CI Coverage section defines when to run the full hosted suite.

```bash
sv exec -- scripts/remote/test.sh \
  --platform ios \
  --scope working-tree \
  --run-label <label> \
  -- -only-testing:<target>/<class>
```

`--platform ios` makes the wrapper run the iOS dispatcher generation step in the disposable remote worktree and default to `ios/ToasttyMobile.xcworkspace`, scheme `ToasttyMobileApp`, Debug, and serial test execution. Custom xcodebuild flags after `--` supplement those defaults; an explicit workspace or project, scheme, configuration, parallel-testing setting, or destination wins. When no `-destination` is passed, the wrapper clones a clean shutdown `Toastty Remote Template`, records immutable run and simulator ownership, boots and targets that exact clone, and deletes it during run-scoped cleanup. Explicit destinations remain caller-owned and are never shut down or deleted by the wrapper. Do not pass `-derivedDataPath`, `-resultBundlePath`, or an action.

The full manual `Toastty CI` dispatch runs all Debug UI tests and both unit configurations with the performance budgets. The Debug job runs the App and Domain suites and all UI classes except `ToasttyMobileFixtureUITests`. The Debug Fixture UI job runs that entire class on a separate disposable hosted runner. Each Debug job has a 150-minute limit, and Release has 45 minutes. PRs run no hosted iOS tests, and there is no nightly run.

Each hosted simulator invocation passes `--retry-tests-on-failure`, which maps to `xcodebuild -retry-tests-on-failure -test-iterations 2`. The uploaded xcresult records both attempts. Investigate tests that need a retry. Local dispatcher runs and the remote wrapper keep single attempts so flaky and deterministic failures remain distinguishable.

Select the branch in **Run workflow** for broader validation, and select `main` before TestFlight. The dispatcher runs all Debug tests by default or with `--ui-tests all`. The hosted Debug jobs use `--ui-tests all-except-fixture` and `--ui-tests fixture-only`. `--ui-tests smoke` selects the four smoke UI tests alongside the unit suites, and `--skip-performance-budgets` skips only the numeric budget. Those focused options are for triage. All UI selectors require Debug. Use the [controlled remote benchmark](../architecture/mobile-ios-domain-performance.md#reference-evidence) to distinguish a performance regression from hosted-runner contention.

The `iOS TestFlight` workflow reuses a completed full manual `Toastty CI` run with all required jobs passing for the exact release SHA. It does not repeat simulator tests. Its evidence check and toolchain pin are described in [iOS Release CI](../ios-release-ci.md#validation-performed-by-the-workflow). Both the manual simulator jobs and the archive job verify `.github/ios-xcode-version`; missing full CI evidence or an unavailable pinned Xcode blocks release validation.

Setting `TOASTTY_IOS_CONFIGURATION=Release` on the dispatcher selects the existing `ToasttyMobileApp-Release` scheme with only app/domain test targets and enables internal test imports without defining `DEBUG`. The UI test bundle is not built in this tier; fixture UI launches require Debug. Dispatcher test invocations pass `ONLY_ACTIVE_ARCH=YES`, letting the selected simulator determine the architecture without assuming the hosted runner architecture. App builds and signed archives retain their existing architecture settings. The remote wrapper invokes xcodebuild directly, so select the same focused Release tier explicitly:

```bash
sv exec -- scripts/remote/test.sh --platform ios --scope working-tree \
  -- \
  -scheme ToasttyMobileApp-Release -configuration Release \
  ENABLE_TESTABILITY=YES ONLY_ACTIVE_ARCH=YES \
  -only-testing:ToasttyMobileAppTests \
  -only-testing:ToasttyMobileDomainTests
```

For a focused remote check of the PR UI tier, pass its exact test identifiers to the existing wrapper:

```bash
sv exec -- scripts/remote/test.sh --platform ios --scope working-tree \
  -- \
  -only-testing:ToasttyMobileUITests/ToasttyMobileFixtureUITests/testFixtureNavigationShowsWorkspaceAndReadOnlyInteraction \
  -only-testing:ToasttyMobileUITests/ToasttyMobileFixtureUITests/testGatedSendClearsDraftOnlyAfterEnqueueAndShowsOptimisticBubble
```

The share extension has one end-to-end UI test, `ToasttyMobileUITests/ToasttyMobileShareSheetUITests`. It opens `https://example.com/` in Safari, shares the page to the extension, and expects Toastty's new-session sheet to open with the link. It needs network access on the simulator, and it depends on Safari's toolbar layout, so a failure after an iOS update can be a test-query problem; its hierarchy attachments show Safari's controls. Fixture tests cover the app side with a seeded draft (`TOASTTY_MOBILE_FIXTURE_SHARED_DRAFT=link|waiting`).

This generates, builds, and tests a disposable remote checkout and simulator; it does not sign or upload a release or pair with a production host. To inspect the dispatcher plan locally without invoking Tuist or a simulator, use `TOASTTY_IOS_CONFIGURATION=Release node ios/scripts/toastty-ios.mjs test --dry-run`.

Automatic dispatcher selection uses the newest installed compatible iOS runtime. It does not establish coverage of the iOS 18 minimum or compact phones. Before a release, record the installed runtime/device inventory and, where available, run the focused suite on an explicitly provisioned iOS 18 compact iPhone destination. Use an exact simulator ID through `TOASTTY_IOS_DESTINATION` in CI or `-destination` after the remote wrapper's `--`; caller-supplied remote devices remain caller-owned. Record unavailable runtime/device coverage as a gap rather than substituting a newer large phone silently.

For pre-release host/client coverage, see the disposable-host procedure in [iOS Release CI](../ios-release-ci.md#disposable-host-validation). Ordinary CI does not configure live pairing inputs, so its live-gateway skips are expected and do not prove host interoperability.

The remote timeout watchdog owns a separate timer child and reaps it on success, timeout, or interruption. Cleanup first stops the run's xcodebuild tree, then terminates only Toastty host executables under that run's DerivedData path, and finally removes only a matching manifest-owned simulator clone. `result.json` records test and cleanup failures separately. A run is marked `COMPLETED` only after cleanup succeeds; interrupted or ambiguous runs stay on the remote host for fail-closed review. Never use broad `pkill` cleanup for remote tests.

Evaluate abandoned manifest-owned remote runs before simulator cleanup:

```bash
sv exec -- ./scripts/remote/cleanup-remote-runs.sh --dry-run
sv exec -- ./scripts/remote/cleanup-remote-runs.sh --apply
sv exec -- ./scripts/remote/cleanup-simulators.sh --dry-run
sv exec -- ./scripts/remote/cleanup-simulators.sh --apply
sv exec -- ./scripts/remote/cleanup-simulator-app.sh --dry-run
sv exec -- ./scripts/remote/cleanup-simulator-app.sh --apply
```

The run pass in `scripts/remote/cleanup-remote-runs.sh` prunes rebuildable
caches after confirmed completion. The manual cap is ten runs. It never
removes a worktree or run folder. A separate simulator receipt allows removal
of the run's exact shutdown clone after copy verification and 24 hours.
Unrecognized folders count toward `manual_review`. The timed preview and
cleanup skip size scans of unidentified trees. Never infer ownership from age.

Each producer writes a regular `run-cleanup.json` atomically. Version 1 has
`schemaVersion`, `owner`, `runLabel`, `runID` (32 lowercase hex digits),
`remoteRunRoot` (physical path), `device` and `inode` (directory identity),
and `state`. Toastty also binds `worktreeDevice` and `worktreeInode`. The
producer keeps `running` until it verifies the transfer and records
`verified`. A separate admission or detached exit receipt can prove that a
run with a pending copy has ended. The cleaner can then prune its rebuildable
caches. It waits for `verified` to prune output included in a native full
artifact copy or to remove simulator data. Producers also require copy
verification before removing the run folder. Use `kept` or `.keep` for explicit
retention. Hold an exclusive flock on the run directory during acknowledgement
and cleanup. The cleaner derives cache paths from the parent and owner.
Ghostty XCFrameworks can serve other worktrees and stay outside the cache sweep.

| Parent | Owner | Rebuildable files |
| --- | --- | --- |
| `test-runs/` | `toastty-test` | DerivedData caches and paired worktree dependencies |
| `runs/` | `toastty-gui` | Same, including paired host and Computer Use builds |
| `outfit-runs/` | `outfit` | `src/node_modules` and `src/packages/desktop/out` |
| `../ghostty-verification/` | `ghostty` | `source/.zig-cache` and `zig-global-cache` |

Run standalone Ghostty build and probe scripts on the configured Mac mini
through the Toastty checkout:

```bash
sv exec -- scripts/remote/ghostty-run.sh ./verify-ghostty.sh ./artifacts/ghostty-check
```

The wrapper allocates a new remote folder, registers it with `run-cleanup.py`,
and runs the Bash script in that folder after admission. Use `./source` for
the Ghostty checkout and leave the wrapper's `ZIG_LOCAL_CACHE_DIR` and
`ZIG_GLOBAL_CACHE_DIR` in place. Put logs, frameworks and other evidence outside
`./source` so the wrapper can copy and verify them. The wrapper shows admission
progress while the job runs and prints `job.log` after collection. Set
`TOASTTY_GHOSTTY_RESOURCE=desktop` for jobs that need the shared desktop.
Scripts must wait for the processes that write evidence.

The local evidence directory must be new. After admission reports that the job
ended, the wrapper verifies the copy and passes its run ID to the same cleanup
helper. On successful cleanup, the run folder, source and evidence stay on the
mini. A failed evidence copy leaves the run and its evidence available for
collection. The scheduled cleaner can release the Zig caches once admission
confirms the job ended. Check the cleaner with `sv exec -- scripts/remote/cleanup-remote-runs.sh
--dry-run`. Historical folders without records stay unidentified.

After a disconnect or a failed transfer, retry collection from the Toastty
checkout once admission has recorded that the job ended. Set `run` to the
exact Mini path printed by `ghostty-run.sh` and `evidence` to a new absolute
local directory. The same checksum and ownership checks apply on retry.

```bash
sv exec -- /bin/bash -s -- "$run" "$evidence" <<'BASH'
set -euo pipefail
ROOT_DIR="$(pwd -P)"
source scripts/remote/run-support.sh
REMOTE_HOST="${TOASTTY_REMOTE_GUI_HOST:?}"
toastty_allocate_local_artifacts "$2"
toastty_copy_run_artifacts "$REMOTE_HOST:." "$2" 1 \
  --rsync-path="cd $(printf '%q' "$1") && exec rsync" \
  --exclude '/source/' --exclude '/zig-global-cache/'
toastty_finish_remote_run "$1" "$2"
BASH
```

Run `cleanup-simulator-app.sh` last to close stale Simulator.app window shells
that can survive after their CoreSimulator devices shut down or are deleted.
It never changes device state. Apply mode terminates only an exact
Xcode-provided Simulator.app process that is at least 15 minutes old, after
repeated checks confirm that no device is booted and no live or path-active
iOS remote test exists. Unexpected process identity or age, a booted device,
a live iOS owner, or a state change during the recheck is retained for manual
review.

For changes under `Sources/RemoteProtocol/`, `Tests/RemoteProtocol/`, or `Sources/ConversationUI/`, run both this iOS tier and the root macOS graph. Report whether each iOS result came from fixture tests, a remote simulator, or a physical device.

### Temporary Composer Typing Trace

The fast-typing underline investigation has an opt-in trace in Debug builds.
Normal Debug builds leave it off. Release excludes the trace and the export UI.
This is diagnostic instrumentation, not an underline fix. Remove it after a
captured reproduction establishes the cause and the fix is verified.

Generate a separate worktree app with the flag below. This mutates only its
generated iOS graph; it does not install an app or contact a production host:

```bash
TUIST_TOASTTY_MOBILE_COMPOSER_TRACE=1 sv exec -- node ios/scripts/toastty-ios.mjs generate
```

The app is named **Toastty Trace** and retains the worktree's unique Debug bundle
ID. For a timing-sensitive physical reproduction, build this Debug app with
`SWIFT_OPTIMIZATION_LEVEL=-O`. Keep the optimization override on the build
invocation; do not change the normal scheme. Do not use `native-device` for this
separate app, because that command selects the fixed development bundle ID.
The flag is baked into the app and works on home-screen launches. UI tests can
enable it with `TOASTTY_MOBILE_COMPOSER_TRACE=1` in `launchEnvironment`; `0`
overrides a baked flag. Generate with `TUIST_TOASTTY_MOBILE_COMPOSER_TRACE=0` to
restore the normal graph.

Start a fresh app run and use filler text to reproduce the issue with fast onscreen key taps. When it
appears, take a screenshot before leaving the composer. Then open
**Settings → Diagnostics → Save typing trace** and save the JSON in Files.
The screenshot notification records an event after the screenshot is taken;
the app never captures the image. Review the screenshot before sharing it.
Record the keyboard language and correction/prediction settings in the repro
notes. A separate app starts with separate state; note whether the repro used
the fixture or a newly paired host.

The trace retains the latest 32,768 events in memory until the app exits.
It records millisecond timing, per-launch composer IDs, text lengths,
selection/marked ranges, TextKit mode, replacement revisions, and existing
layout measurements. At creation, screenshot, and teardown, it also records
bounded underline ranges/styles and keyboard traits. It excludes draft text,
text hashes, attribute dictionaries, images, titles, paths, and credentials.
Export copies the buffer on demand. No system logging or automatic upload is
added. Typing cadence and text lengths are still diagnostic data, so use filler
text and save soon after the reproduction.
Empty storage underline runs do not establish that system correction or
prediction decorations are absent. The screenshot provides the visual evidence.

## Local Helpers

Use local smoke helpers only for a local run the user explicitly requested. A busy or unavailable mini means wait or report the remote blocker; it does not authorize local validation.

- `smoke-ui.sh`: builds/runs app in automation mode, drives socket actions, emits screenshots/state dumps, and restores the previously frontmost app after Toastty is ready.
- `smoke-cli-live-control.sh`: builds/runs app in a normal runtime-isolated launch, then validates the CLI's always-on `action`/`query` surface against that exact instance via `instance.json`.
- `workspace-scope-smoke.sh`: builds/runs app in a normal runtime-isolated launch, then validates cooperative workspace scope through the CLI and socket path, including `scope_denied`, `session scope add`, and `session scope clear`.
- `shortcut-hints-smoke.sh`: builds/runs app in automation mode, captures one screenshot focused on visible shortcut hints, emits a matching state dump, and restores the previously frontmost app.
- `shortcut-trace.sh`: drives real keyboard shortcuts through AppKit and verifies split/focus/resize workflows.

`shortcut-trace.sh` requires Accessibility and Automation permissions, a Ghostty-enabled build, `nc`, `osascript`, and `uuidgen`. It performs a timed `System Events` preflight and fails fast when permissions are missing. SSH-based remote runs skip the `Workspace > Close Panel` menu-equivalence subcheck because `System Events` menu-item dispatch is not reliable in that context; local trace runs still keep that assertion.

Default focus coordinates for shortcut tracing are `CLICK_X=760`, `CLICK_Y=420`; override them for your display layout.

## Runtime Isolation

For any local dev/debug/test Toastty run, use an isolated runtime home and per-run filesystem paths. Treat PID, bundle path, and per-run directories as required targeting data.

Automation helpers default to `artifacts/dev-runs/<RUN_ID>/...` and set unique `TOASTTY_RUNTIME_HOME`, `TOASTTY_RUNTIME_LABEL`, `DERIVED_PATH`, `ARTIFACTS_DIR`, and `SOCKET_PATH` for each run. Follow the same pattern for custom launch flows.

Use `TOASTTY_RUNTIME_LABEL` as the run-owned targeting label. Before a script sends destructive socket actions, verify the target `instance.json` has the expected `runtimeLabel`, `runtimeHomePath`, and `socketPath`; do not drive a stable worktree-derived Xcode runtime by accident.

For `shortcut-trace.sh` or other trace-style runs, also use a unique `TRACE_LOG_PATH` per instance instead of a shared log path.

When runtime isolation is enabled, Toastty writes `instance.json` inside the runtime home. Use it to find the exact sandbox, log path, socket path, derived path, worktree root, bundle path, and PID for the running instance you launched.

Before any `peekaboo` call, get the PID from `instance.json` and confirm it is still alive. If the PID is stale, relaunch instead of guessing.

## Peekaboo And Visual Checks

Use `peekaboo` for menus, shortcuts, focus, window state, and visual inspection of a running Toastty instance. Do not use it for build verification, log inspection, or checks that automation/unit tests already cover.

Before required local `peekaboo`, run:

```bash
peekaboo permissions --json
```

If Accessibility is missing, stop and ask the user to grant it before continuing locally. If the user does not want to grant local Accessibility, switch to `sv exec -- scripts/remote/validate.sh`.

For menu validation, target the exact built app instance by PID or full app bundle path. Prefer:

```bash
peekaboo menu list --pid <pid> --json
```

This is more reliable than generic AppleScript enumeration for nested SwiftUI/AppKit menus.

If visual validation is taking several minutes or several turns and keeps failing due to flakiness in `peekaboo`, Accessibility, focus, or app targeting, pause. Summarize what was validated, what is flaky or blocked, and exact remaining manual checks.

## Artifacts And Environment

Artifacts are stored in `artifacts/` (gitignored). Manual captures go in `artifacts/manual/`.

### Retention And Cleanup

`scripts/automation/artifact-retention.json` is the versioned retention policy.
`./scripts/automation/cleanup-artifacts.sh --dry-run` explicitly previews the
policy without deleting anything; pass `--apply` to delete eligible
directories. The managed categories are:

- `dev-runs`: inactive, safely owned runs older than 24 hours
- `remote-tests` and `remote-gui`: passing runs older than 7 days, and failed,
  setup-error, timeout, or agent-error runs older than 30 days
- release, manual, diagnostics, review, local-test, and other named categories:
  manual retention only

The cleaner fails closed. It retains directories with `.keep`, missing or
malformed metadata, unknown result statuses, recent activity, live PIDs, or
ambiguous PID state. Categories absent from the policy are not scanned.
`--include-unowned` is an explicit dev-run recovery option and should not be
used by scheduled cleanup.

The repository does not invoke cleanup from smoke, remote, Computer Use, or
release scripts. Configure a once-daily Codex App scheduled task in this local
project to run a preview before applying the same policy:

```bash
./scripts/automation/cleanup-artifacts.sh --dry-run
./scripts/automation/cleanup-artifacts.sh --apply
```

The dedicated remote validation Mac also needs three separate cleanup passes.
`scripts/remote/cleanup-remote-runs.sh` prunes rebuildable caches of ended runs
and removes their exact shutdown simulator clones after a verified copy. Then
`scripts/remote/cleanup-simulators.sh` targets only the legacy
`Plate Remote remote-test-*` and `Plate Remote remote-validate-*` devices
created by earlier automation.
It considers a device eligible only when it is shut down and its last boot is
more than 24 hours old. Booted devices, recent devices, ambiguous metadata,
ordinary Xcode simulators, and current `Toastty Mobile *` dispatcher devices
are never deleted by this policy. Apply mode verifies the configured remote
repository/validation-root tuple, takes a remote lock, and rechecks every
candidate immediately before deletion.

Finally, `scripts/remote/cleanup-simulator-app.sh` closes stale Simulator.app
window shells without shutting down or deleting devices. It acts only when an
exact Simulator.app process is at least 15 minutes old, no Simulator device is
booted, and no live iOS remote run is present. It first sends a bounded
graceful application-quit request, validates process identity again before a
`TERM` fallback, and does not escalate to `KILL` if Simulator.app refuses to
exit.

Preview and apply that policy through the manifest-scoped environment:

```bash
sv exec -- ./scripts/remote/cleanup-remote-runs.sh --dry-run
sv exec -- ./scripts/remote/cleanup-remote-runs.sh --apply
sv exec -- ./scripts/remote/cleanup-simulators.sh --dry-run
sv exec -- ./scripts/remote/cleanup-simulators.sh --apply
sv exec -- ./scripts/remote/cleanup-simulator-app.sh --dry-run
sv exec -- ./scripts/remote/cleanup-simulator-app.sh --apply
```

### Scheduled cleanup on the remote Mac

Use the host service when remote cleanup must continue without the local computer
or Codex App. It runs the three existing remote cleaners every four hours, each
with a dry-run before apply. A failed preview skips that group's apply. The other
groups continue.

The run cleaner can prune known rebuildable cache paths once ownership and
completion are confirmed. The next regular pass can reclaim these caches even if
the evidence copy is still pending. The sweep keeps run folders, source, logs,
evidence, and directories marked with `.keep` or `desktop-active`, including
markers inside a cache. It also protects live processes and booted simulators.
An unavailable process inventory prevents deletion.

A native `--full-artifacts` run includes its build outputs in the requested
copy. Those outputs stay until the copy is verified. The cleaner takes the
same precaution when an older native run has no artifact policy. Disposable
simulator data still requires a verified copy and 24 hours of retention.
Each scheduled apply processes up to 30 eligible runs.

Updated admission helpers enforce a disk allowance on hosts with this policy
installed. A new job needs 4 GiB of headroom plus 8 GiB for itself and each
already admitted job. For example, with one job admitted and 15 GiB free, the
next job waits for 20 GiB or for the first job to finish. The shared queue reports
this wait in `diskWait`. Running jobs and jobs moving from build to desktop
continue. The allowance protects staging and does not cap an individual job's
disk use. Callers with older copies of the admission script need to update
those copies to participate.

Install only after reviewing, testing and committing the five service source
files. From that commit's checkout, these commands target the existing configured
remote Mac through the repository's `.secrets` manifest:

```bash
# Installs a per-user LaunchAgent and a versioned script snapshot on the mini.
sv exec -- python3 scripts/remote/cleanup-service.py install
# Requests one guarded cleanup through launchd; this can delete eligible data.
sv exec -- python3 scripts/remote/cleanup-service.py run-now
# Read-only installed hashes, job state, disk space and last-run evidence.
sv exec -- python3 scripts/remote/cleanup-service.py status
# Stops future scheduling and removes only the job plist; refuses a busy run.
sv exec -- python3 scripts/remote/cleanup-service.py disable
```

The job is `com.giantthings.toastty.remote-cleanup`. Its plist is in the remote
user's `~/Library/LaunchAgents/`. It runs while that user is logged in, including
when the screen is locked. It loads again at login. A powered-off or logged-out
mini cannot run this user agent. See [Apple's launchd guide](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingLaunchdJobs.html).

Installed files live under the configured validation root's `.cleanup-service/`,
outside `test-runs`, `worktrees` and `runs`. `versions/<commit>/bundle.json`
records the exact SHA-256 hashes of the installed scripts. Each run verifies them
before invoking a cleaner. The job uses `/usr/bin/python3 -I`, an explicit PATH
and a fixed locale. Cleaner processes receive only a minimal environment, so
shell startup hooks and Git overrides cannot change their target. Status,
run-now and disable dispatch to the installed controller version. The job
needs no credentials on the mini and does not depend on
the task worktree. Installation refuses an existing job. To update or roll back,
disable the idle job, then install the reviewed target commit. Old script
snapshots remain available for inspection; the installer does not delete them.

`status.json` records each step's exit code, summary and log path, plus disk space
before and after. It reports a backlog, manual-review counts, cleanup/reporting
failures and free space below 30 GiB. The read-only status command also warns if
no run has completed within 8 hours 15 minutes, or if the job is absent, disabled
or its plist differs from the installed configuration. `run-now` returns after
requesting execution; inspect status until the new run completes. A successful
request alone does not establish cleanup success.

Each step has one log file, replaced on the next run and trimmed to its last
1 MiB after completion. `launchd-error.log` retains startup errors and is trimmed
when the next run starts. A running step can temporarily exceed that limit.
Status-write failures, corrupt prior status and startup-log trim failures do
not suppress cleanup. Unsafe file ownership still blocks the operation. A missing summary is a reporting
failure, but a successful preview exit still permits its guarded apply. Disk
space changes can include other concurrent work; use the cleaner's summary for
reclaimed storage.

The service holds one file lock across all steps. Cleaner children inherit that
lock and write directly to files, so a crashed supervisor cannot admit another
run while a cleaner is still active. Read-only previews have a 120-second timeout;
apply operations are never killed on a timeout. A busy service returns exit 75
without changing the current report. Existing per-cleaner locks still protect
manual invocations. If a run remains incomplete, inspect its recorded PID, step
log and cleaner lock before recovery. Do not delete an ambiguous lock or stop an
active test to force cleanup.

GUI runs without ownership manifests, unpaired worktrees, ordinary simulators,
Xcode installations and release artifacts remain outside automatic deletion.
Review those paths separately. The run cleaner now logs its retention reason
and matched PID, so an unexpected preview/apply difference can be investigated
without recording process command text.

### Local daily maintenance after service installation

Keep the daily task in the main local checkout for that checkout's artifacts.
After the mini service completes a verified run, remove the daily task's remote
apply groups and use read-only service health reporting instead. Preserve the
local artifact dry-run/apply policy and its failure boundary. Do not leave two
schedulers deliberately applying remote cleanup.

```text
Run local artifact cleanup in the main checkout, using the existing policy:
PATH="/usr/bin:$PATH" ./scripts/automation/cleanup-artifacts.sh --dry-run
PATH="/usr/bin:$PATH" ./scripts/automation/cleanup-artifacts.sh --apply
Run apply only when preview succeeds and cleanup scripts/policy are clean.
Independently inspect the remote cleanup service:
sv exec -- python3 scripts/remote/cleanup-service.py status
Report local summaries and manual-review counts, remote free space, service
revision, last completed run and every warning or unavailable measurement.
Do not apply remote cleanup or change service, retention or ownership policy.
```

Local maintenance still requires the local computer and Codex App. Remote cleanup
runs independently in the mini's login session. If the service command is not yet
in the main checkout, retain a checksum-verified copy of its committed controller
beside the automation configuration for read-only `status` calls. Replace that
copy intentionally when the service interface changes; do not reference a task
worktree that can be removed.

Common smoke env: `RUN_ID`, `DEV_RUN_ROOT`, `TOASTTY_RUNTIME_HOME`, `TOASTTY_RUNTIME_LABEL`, `DERIVED_PATH`, `ARTIFACTS_DIR`, `SOCKET_PATH`, `ARCH`.

CLI live-control env: `RUN_ID`, `DEV_RUN_ROOT`, `TOASTTY_RUNTIME_HOME`, `TOASTTY_RUNTIME_LABEL`, `DERIVED_PATH`, `ARTIFACTS_DIR`, `ARCH`, `TOASTTY_CLI_LIVE_RESTORE_FRONT_APP`.

Workspace-scope env: `RUN_ID`, `DEV_RUN_ROOT`, `TOASTTY_RUNTIME_HOME`, `TOASTTY_RUNTIME_LABEL`, `DERIVED_PATH`, `ARTIFACTS_DIR`, `ARCH`, `TOASTTY_WORKSPACE_SCOPE_RESTORE_FRONT_APP`.

Shortcut-hints env: `RUN_ID`, `FIXTURE`, `DEV_RUN_ROOT`, `TOASTTY_RUNTIME_HOME`, `TOASTTY_RUNTIME_LABEL`, `DERIVED_PATH`, `ARTIFACTS_DIR`, `SOCKET_PATH`, `ARCH`, `TOASTTY_SHORTCUT_HINTS_RESTORE_FRONT_APP`.

Shortcut-trace env: `RUN_ID`, `DEV_RUN_ROOT`, `TOASTTY_RUNTIME_HOME`, `TOASTTY_RUNTIME_LABEL`, `DERIVED_PATH`, `ARTIFACTS_DIR`, `SOCKET_PATH`, `CLICK_X`, `CLICK_Y`, `SPLIT_KEY_CODE`, `FOCUS_NEXT_KEY_CODE`, `FOCUS_PREVIOUS_KEY_CODE`, `RESIZE_KEY_CODE`, `EQUALIZE_KEY_CODE`, `TRACE_LOG_PATH`, `TOASTTY_SHORTCUT_TRACE_SKIP_MENU_CLOSE`.

Remote GUI env: `TOASTTY_REMOTE_GUI_HOST`, `TOASTTY_REMOTE_GUI_REPO_ROOT`, `TOASTTY_REMOTE_GUI_ROOT`.

Remote test env: `TOASTTY_REMOTE_TEST_TIMEOUT_SECONDS`, `TOASTTY_ALLOW_REMOTE_X86_64_TESTS`. Select the native client with the `--platform ios` CLI flag.

Manual/Xcode env: `TOASTTY_RUNTIME_HOME` or `TOASTTY_DEV_WORKTREE_ROOT`, plus `TOASTTY_SOCKET_PATH` if you need a specific socket path.
