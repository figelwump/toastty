# Native verification on NoMac

[Toastty Verify](../../.agents/skills/toastty-verify/SKILL.md) selects the checks and fallback.
Use the `nomac` skill and the [NoMac Mac API](https://nomac.app/docs/api) to start,
reach, and stop one disposable arm64 Mac. Keep each job and the session bounded.
Check the image's Xcode and Simulator runtimes before transferring source.

## Prepare the source and tools

1. Run the local NoMac API client with `sv exec --key NOMAC_API_KEY -- <client>`.
   Keep that key with the local client. The guest gets only the selected source
   and build inputs. Use `access.drive=none` for a fresh session.
2. For `head` or `ref`, export that commit with `git archive --format=tar <commit>`.
   For `working-tree`, export the selected commit and overlay only reviewed
   changes, including intended additions and deletions. Inspect the transfer
   list before uploading. Exclude Git metadata, local settings, secret values,
   ignored build output, and unrelated changes. Record the commit and archive
   SHA-256, and verify the SHA-256 on the guest before extracting the archive.
3. For a macOS build, copy the arm64 `Dependencies/GhosttyKit.Debug.xcframework`
   and its `Dependencies/GhosttyKit.Debug.metadata.env`. Follow the
   [Ghostty integration guide](../ghostty-integration.md#recommended-ghostty-build)
   to match the selected source's Ghostty revision. Include `src/shell-integration`
   from that same Ghostty revision and place it at
   `$HOME/workspace/toastty-verify/ghostty-resources/shell-integration`.
   Resolve the worktree's framework symlink when packing it. Verify the build
   inputs' SHA-256 on the guest. The iOS graph needs no Ghostty inputs.
4. On the disposable Mac, install `mise` and `jq` if the image lacks them. Use
   the Node and Tuist versions in the selected source. For the macOS suite,
   put a real `codex` CLI with the plugin commands on `PATH` so the two plugin
   tests execute. The qualification used the native executable from
   `@openai/codex@0.167.0`. If you use the npm launcher, put the selected
   executable `node` beside `codex` so it works with the tests' restricted
   `PATH`. Set up the CLI in the guest without a provider sign-in. Record its
   version and all test skips. Include `fish` when the check needs fish coverage.

Extract the source into `$HOME/workspace/toastty-verify/source`, with the Debug
framework and sidecar under its `Dependencies/`. Each bounded NoMac job can
run the following prelude in its shell to select tools and run paths. The jobs
mutate the rented guest and its run-owned test or Simulator state.

```bash
set -e
export PATH="/opt/homebrew/bin:$PATH" ARCH=arm64 MISE_YES=1
root="$HOME/workspace/toastty-verify"
repo="$root/source"
cd "$repo"
node_version=$(cat .node-version)
tuist_version=$(awk '$1 == "tuist" { print $2 }' .tool-versions)
export GHOSTTY_RESOURCES_DIR="$root/ghostty-resources"
tools=(mise exec "node@$node_version" "tuist@$tuist_version" --)
```

## Run the existing guest commands

Use a fresh lowercase label for each run. For a macOS suite, run this after
the prelude. The wrapper generates the Xcode graph and requires Ghostty.

```bash
export TOASTTY_REMOTE_TEST_RUN_LABEL=nomac-mac-suite
export TOASTTY_REMOTE_TEST_REMOTE_WORKTREE_DIR="$repo"
export TOASTTY_REMOTE_TEST_REMOTE_RUN_ROOT="$root/runs/nomac-mac-suite"
export TOASTTY_REMOTE_TEST_TIMEOUT_SECONDS=3000
codex_bin=$(command -v codex)
export CODEX_BIN="$codex_bin" TEST_RUNNER_CODEX_BIN="$codex_bin"
"${tools[@]}" /bin/bash scripts/remote/test.sh --remote-exec
```

For a build only, set `TOASTTY_REMOTE_TEST_BUILD_ONLY=1`. For focused iOS
tests, set `TOASTTY_REMOTE_TEST_PLATFORM=ios`, use a distinct label and run
root, and supply the test target or class. Both modes can omit the Codex setup.
The same wrapper generates the iOS graph, makes a run-owned iPhone Simulator,
and cleans it up afterward. Encode
each `xcodebuild` argument on its own line, for example:

```bash
export TOASTTY_REMOTE_TEST_XCODEBUILD_ARGS_B64="$(
  printf '%s\n' '-only-testing:ToasttyMobileAppTests/ToasttyMobileRouteTests' |
    base64 | tr -d '\n'
)"
```

Run smoke after the native suite's desktop work finishes. Give each check its
own run root and select the required script with `TOASTTY_REMOTE_VALIDATE_SMOKE_TEST`.
The example runs the full Mac smoke on the rented desktop and reuses the Mac
suite's build cache. Omit `DERIVED_PATH` when running smoke by itself.

```bash
export TOASTTY_REMOTE_VALIDATE_RUN_LABEL=nomac-mac-smoke
export TOASTTY_REMOTE_VALIDATE_REMOTE_WORKTREE_DIR="$repo"
export TOASTTY_REMOTE_VALIDATE_REMOTE_RUN_ROOT="$root/runs/nomac-mac-smoke"
export TOASTTY_REMOTE_VALIDATE_SMOKE_TEST=smoke-ui
export TOASTTY_REMOTE_ADMISSION_MARKER="$TOASTTY_REMOTE_VALIDATE_REMOTE_RUN_ROOT/desktop-active"
mkdir -p "$TOASTTY_REMOTE_VALIDATE_REMOTE_RUN_ROOT"
export DERIVED_PATH="$root/runs/nomac-mac-suite/Derived"
"${tools[@]}" /bin/bash scripts/remote/validate.sh --remote-exec
```

## Keep the evidence and stop the guest

Download the result JSON, logs, required captures and `.xcresult` bundles
before stopping the owned guest. Exclude DerivedData and runtime homes from
the download archive. Record the source SHA, Ghostty revision, session and
job IDs, Xcode and Simulator versions, actual test and skip counts, queue and
run times, and final charge. Stop the guest after any result and confirm
cleanup. If a job fails or cannot start, retain its result and follow the host
order in [Toastty Verify](../../.agents/skills/toastty-verify/SKILL.md).
