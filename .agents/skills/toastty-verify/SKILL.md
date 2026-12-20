---
name: toastty-verify
description: Read before the first Toastty validation command after code, project, dependency, build, test, UI/runtime, menu, shortcut, automation, or agent-instruction changes. Choose remote native builds, tests, smoke, and Computer Use checks, with cheap source checks allowed locally; on the Linux port, choose local offscreen (Broadway) and real-window checks.
---

# Toastty Verify

## Overview

Use this as the Toastty verification decision layer. Keep detailed command semantics in `docs/agents/automation.md`; use this skill to choose the right validation path, run it with the project guardrails, and report what was actually verified.

Read this skill before the first validation command. Cheap source checks and
read-only inspection may run locally. The required full iOS CI gate still runs
on hosted CI (see CI Coverage).

## Native Verification Hosts

`scripts/remote/test.sh` and `scripts/remote/validate.sh` choose the Mac. Run
them through `sv exec --`. The host order below applies only when hosted
verification is permitted. When the project requires local runners, use
`--host mini` and do not launch hosted jobs.

1. **NoMac first.** The wrapper starts a fresh [NoMac](../../../docs/agents/nomac-verification.md)
   Mac for the run and stops it afterward.
2. **Mac mini fallback.** The wrapper uses the Mac mini by itself when NoMac gives
   no result: it has no key, credit or free Mac, or the start, a transfer or the
   setup fails.
3. **Local Mac fallback.** If the Mac mini also cannot complete the checks, use
   the local commands only when the user explicitly authorizes the specific local
   run. Otherwise keep the checks pending and report the blocker.

A NoMac run can wait up to 30 minutes in NoMac's queue before its check starts,
and the Mac mini fallback comes after that wait. On NoMac, a run can therefore
take its check's time limit plus about an hour. A fallback adds the Mac mini's
admission wait (`TOASTTY_REMOTE_QUEUE_TIMEOUT_SECONDS`, one hour by default)
and the check's own run there. If your agent stops a foreground command sooner,
run the wrapper in the background and wait for it to end: a stopped wrapper
stops its NoMac Mac, and that run cannot be reattached.

A failed build, test or check is a result. Trace it on the Mac where it ran, and
do not change Macs to get a pass. `--host nomac` or `--host mini` keeps a run on
one Mac, for example to reproduce a failure.

NoMac cannot run these checks yet. Run them on the Mac mini:

- Checks that use a signed-in Claude or Codex, such as the live coordinator
  checks: pass `--host mini`. Never sign in to a provider on a NoMac Mac.
- Live iPhone pairing, and checks that need Tailscale: pass `--host mini`.
  `--live-gateway` selects it.
- The managed Computer Use runner and the release candidate check, which have
  their own scripts.

Preserve the selected source and required coverage across hosts, and keep the
evidence from failed attempts.

## Platform

The workflow, scopes, decision tree and handoff apply to both apps. The verification host rules above and the native commands below are for macOS and iOS. For Linux code (`linux/`, `scripts/linux/`, or the Linux behaviour of shared code), read `references/linux.md`. Linux validation is local: offscreen on a private Broadway display for everything, plus a runtime-isolated real window (`TOASTTY_LINUX_NON_UNIQUE=1`) for OpenGL-sensitive changes (Ghostty GL/DMA-BUF rendering, WebKit GPU rendering, frame timing, scaling), because Broadway always uses the offscreen renderer. Tell the user before a real window opens, and say in the handoff which checks ran where. Never run `gnome-shell --headless` or drive the user's installed Toastty. The remote, `sv`, Peekaboo and Computer Use steps are macOS-only.

## Core Workflow

1. Inspect the diff or changed files first.
2. Identify the validation scope:
   - `working-tree`: current uncommitted changes, usually before commit.
   - `head`: the current commit only, usually after commit or for a baseline.
   - `ref --ref <rev>`: an explicit branch, tag, or commit.
3. List the scenarios a user could hit for the changed behavior, not only the main path: state combinations, relaunch and restore, interruption and cancellation, failure and retry paths, concurrent or repeated actions, boundary inputs, and interaction with adjacent features such as other panels, sessions, or the iOS client. Add any "Scenarios to verify" from a second-opinion review.
4. Choose checks from the decision tree below that together cover each scenario with a real impact. Prefer deterministic tests and smoke scripts; use live GUI checks or Computer Use for scenarios only the real surface shows. When a scenario fails, fix the root cause instead of adding guards.
5. Use manifest-scoped `sv exec --` for the remote wrappers. Do not probe `TOASTTY_REMOTE_GUI_HOST` outside `sv exec`.
6. Report the result, and the scenarios that the checks covered and did not cover, in the short form that the user's instructions and `toastty-task-start` give. Put the exact command family, scope, execution target, any explicit local authorization, and artifact paths in the report's collapsed details.
7. Publish the verification report in the task’s Toastty Scratchpad, reusing the same report for later runs.

## CI Coverage

PR CI runs no tests for the change. On every PR, `Toastty CI` runs only the
CI workflow tests and the **CI gate** that branch protection requires. A push
to `main` starts no run, and every test job runs only on manual dispatch. Your
own checks are the verification: native checks run in the host order above.
Run the local script and web-panel commands in `docs/agents/automation.md`
when a change touches those files. For push-worker changes, run `npm run check`
in `workers/push`. The full macOS suite must use Ghostty, as the hosted Mac job
does. Linux checks run locally (`references/linux.md`) or in a manual run,
whose Linux jobs neither hold nor fail the CI gate.

The selected Mac's Xcode can differ from the pinned hosted Xcode in
`.github/ios-xcode-version`. For changes to shared Swift or iOS code, report the
Xcode version that built it.

Run the full hosted workflow only in these cases:

- **TestFlight.** The release task checks for a completed full manual dispatch
  on the exact `main` release commit with every job in
  `.github/ios-release-ci-jobs.json` passing in its current attempt. A failed
  Linux job can make the overall run red while the evidence qualifies. Check the
  required jobs before starting or rerunning CI. Follow `docs/ios-release-ci.md`.
- **The user asks for it.** Do not start a full run on your own judgment; it
  takes up to two hours. If a change has high iOS risk, such as an SDK or
  Xcode upgrade, say so in the report and let the user decide.

For a full run requested to validate a change before merge, push the commit
under review and use:

```bash
gh workflow run mobile-ios.yml --ref <branch>
gh run view <run-id> --json headSha,status,conclusion,url
gh run watch <run-id> --exit-status
```

Use the URL returned by the dispatch. Verify `headSha` before using the
result, and link it in the PR and report. `gh pr checks` shows the PR run,
not the separate manual validation. A required full run must pass before
merge. A subsequent base merge uses the rules below. Cancel a superseded run
owned by this task if it can
no longer establish that result. Full Debug can take over two hours.

Hosted XCTest already retries a failed case once. Read the log and compare
the failure against the PR and its base before dispatching another full job.
For a runner fault or a known failure outside the PR, rerun the affected job
once when it is needed for the gate. Use focused verification to diagnose a
repeated test failure, and report the remaining failed check.

## Decision Tree

Use the least disruptive path that covers the risk.

### Documentation Or Instruction Changes

For docs-only or agent-instruction-only changes, do not run the full app gate by default. Validate the changed artifact directly:

- Skills: run the active runtime's `skill-creator` `quick_validate.py <skill-dir>` when available. If the script is unavailable or its Python environment is missing dependencies, at minimum parse `SKILL.md` frontmatter, then state the validator blocker in the handoff.
- Shell snippets or scripts in docs: run `bash -n` only for real shell files, not Markdown examples.
- Agent workflow changes: follow the global Review Gate.

If the docs change alters build, release, automation, or validation behavior, also run a representative command or dry validation path.

### Shared Code Across macOS And Linux

`Sources/` and `Tests/` compile into both apps; the Linux build mirrors them through `linux/shared-sources.json`. A change there needs validation on both platforms:

- On the platform you are on, run its checks. Each platform can only build itself, so name the other platform as untested in the handoff and leave its run to that platform (macOS: the remote wrappers or PR validation; Linux: `references/linux.md` on a Linux host).
- Linux-only code in a shared file goes in an `#if os(Linux)` block and is listed in `docs/linux.md` under "Shared files with Linux guards". A macOS-only API in shared code breaks the Linux build.
- New `Sources/App` files compile on Linux automatically unless they are on that target's exclude list. New `Tests/App` files run on Linux only after they are added to its include list.

### Build, Project, Or Dependency Changes

After any code, project, dependency, or merge-related change, ensure the generated Xcode project is current and the app builds cleanly on the selected verification Mac before handoff. The target-side wrapper bootstraps its disposable checkout.

Use the full Ghostty-backed macOS suite when the change is broad or touches generation or build settings:

```bash
sv exec -- scripts/remote/test.sh --scope working-tree
```

Use narrower remote build/test checks only when the change scope is clearly narrow and the selected checks cover the risk. Set `ARCH=arm64` explicitly for agent/remote runs unless intentionally validating Rosetta; do not derive `ARCH` from `uname -m` inside `sv exec`. The full local gate, `./scripts/automation/check.sh`, is only for an explicit user request for that local run.

For a build without tests, use `sv exec -- scripts/remote/test.sh --build-only --scope working-tree`. Inspect `sv exec -- scripts/remote/status.sh` for active Mac mini work and waits.

### After A Base Merge

When a task merges its base branch into its branch, rebuild on the selected verification Mac
and rerun the focused tests for the PR's changed areas. If a full run was required, repeat it when the
merge conflicts in or changes files the PR also changes, or changes build,
project, or dependency settings. A base that moved ahead without a conflict
is not by itself a reason to merge it or to rerun checks.

The task that integrates shared branches owns the macOS suite and evaluates
whether the combination is high risk for iOS. TestFlight requires a full manual run
on the exact `main` commit even when an earlier branch run passed.

### Unit Or Integration Test Changes

Run agent-driven `xcodebuild test` through the remote wrapper:

```bash
sv exec -- scripts/remote/test.sh --scope working-tree -- ...
```

Pass `xcodebuild` flags after `--`. macOS suites own the shared desktop by default. Use `--resource compute` only for selected tests verified to avoid shared GUI, focus, clipboard and input state. Batch the required suites for one source revision into one invocation when practical. Prefer omitting `-destination`; if needed, use `platform=macOS,arch=arm64` unless intentionally validating Rosetta. Remote `x86_64` test destinations are blocked by default.

Use local `xcodebuild test` only when the user explicitly requests that local run. A local-only check or unavailable remote wrapper is a blocker, not permission to run locally.

### Native iOS Surface

Treat `ios/` as a separate Tuist graph from the root macOS project. Choose the tier that matches the change:

- Baseline/dispatcher: cheap dispatcher source checks may run locally if they do not build a native app or start a simulator.
- Agent-driven simulator: for focused tests, use `sv exec -- scripts/remote/test.sh --platform ios --scope working-tree -- -only-testing:<target>/<class>`. The target-side wrapper generates the iOS graph and selects a compatible Simulator. Run the required full iOS suite on hosted CI (see CI Coverage).
- User surface: use remote simulator screenshots or a live paired phone check. State explicitly whether evidence came from fixtures, an iOS Simulator, or a physical device.

Changes to `Sources/RemoteProtocol/` or its fixtures must validate both graphs: root macOS generation/build/tests and the native iOS test tier. Do not treat a green iOS run as proof that the macOS host still compiles the shared contract.

Both graphs also compile `Sources/ConversationUI/`, the SwiftUI conversation transcript views. A change there must build on both platforms and pass the native iOS test tier, which covers the views on the iPhone. On macOS, `ToasttyAppTests/ConversationUIRenderTests` hosts the views and keeps a PNG on the test result.

Do not boot or interact with a local iOS Simulator unless the user explicitly requests that local run. Pass `--platform ios`; merely supplying an iOS workspace without that mode is intentionally insufficient because the wrapper must select the correct bootstrap path.

### UI, Runtime, Menu, Or Shortcut Changes

For remote-access input changes (send, queue, steer, stop, or send confirmation),
run the live check against each changed provider's real CLI. Synthetic feeds
do not verify provider transcript formats. See **Remote input control** in
`docs/agents/automation.md` for commands and prerequisites.

Start with the required smoke check:

```bash
sv exec -- scripts/remote/validate.sh --require-remote --scope working-tree --smoke-test smoke-ui
```

Supported smoke tests:

- `smoke-ui`: general UI/socket smoke.
- `workspace-tabs`: workspace tab behavior.
- `workspace-scope`: cooperative workspace-scoped automation through the live app, CLI, and socket path.
- `shortcut-hints`: visible shortcut hints or screenshot/state artifacts.
- `shortcut-trace`: real AppKit keyboard shortcut tracing.

Follow the host order above if a remote attempt cannot complete.

Use remote `shortcut-trace` or `shortcut-hints` when the change is about keyboard shortcuts, menu-advertised hints, screenshots, or state artifacts.

Read `docs/agents/menu-performance.md` before validating or changing menu rebuilds, hidden system menu items, workspace shortcuts, or `Cmd+W` handling.

### Live GUI Or Human-Like Checks

Use `.agents/skills/toastty-dev-run/SKILL.md` when a task needs a live app instance, exact PID, runtime home, socket, logs, local Peekaboo, or foreground-capable remote validation.

Use `.agents/skills/toastty-computer-use/SKILL.md` when a GUI bug or fix needs human-like remote interaction beyond supported smoke tests, such as modal navigation, onboarding, visual/focus checks, menu flows, or ambiguous reproduction steps.

Only after an explicit user request for local validation, and before required local Peekaboo interaction, run:

```bash
peekaboo permissions --json
```

If Accessibility is missing, stop and ask the user to grant it before continuing locally. If the user does not want to grant local Accessibility, switch to the remote GUI path.

### Deeper User-Perspective Checks

Run a deeper user-perspective check yourself when a meaningful user-facing change needs validation that deterministic checks do not cover well. Use the change as a user would, through the live GUI and Computer Use paths above. Good triggers:

- Broad UI, navigation, onboarding, menu, shortcut, or multi-window behavior changes.
- Changes with design/mockup references or visual acceptance criteria.
- Workflows with several adjacent regressions where exploratory testing is useful.
- A fix that passed narrow automation but still has UX, accessibility, focus, or state-transition risk.

Do not use this check as a substitute for relevant deterministic tests.

## Local Helpers

Use local smoke helpers only when the user explicitly requests that local run. A local-only check or remote failure is a blocker, not permission to run locally. See `docs/agents/automation.md` for details.

Common helpers:

- `scripts/automation/smoke-ui.sh`
- `scripts/automation/workspace-tabs-smoke.sh`
- `scripts/automation/workspace-scope-smoke.sh`
- `scripts/automation/shortcut-hints-smoke.sh`
- `scripts/automation/shortcut-trace.sh`
- `scripts/automation/smoke-cli-live-control.sh`

For any local dev/debug/test app run, use runtime isolation and target the exact `instance.json`. Never drive a generic Toastty app name when a PID or bundle path is available.

## Handoff Checklist

State:

- What scope was validated: `working-tree`, `head`, or `ref`.
- Which commands or skills ran, with execution targets and any explicit local authorization.
- Whether generated project/build currency was validated when applicable.
- For NoMac, the session, image, Xcode version, charge, and cleanup result, from `nomac/session.json` in the run's artifacts. When a run fell back, the reason and the evidence.
- Whether a deeper user-perspective check was run, skipped as unnecessary, or blocked, with the reason.
- What user-visible behaviors were covered.
- What remains untested or blocked, with the reason.
- Artifact paths under `artifacts/` when produced.
- The report itself is open in a Scratchpad (Core Workflow step 7).
