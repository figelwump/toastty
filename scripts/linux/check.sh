#!/usr/bin/env bash
# Full local gate for the Linux port; scripts/automation/check.sh runs this
# on Linux. Same shape as the macOS gate: platform-neutral self-tests and web
# panel tests, Ghostty-backed build, smoke runs, the packaged .deb and
# AppImage, and the test suites. Independent parts run at the same time, and
# GUI steps run on private Broadway displays.
#
# Usage: scripts/linux/check.sh [--quick [--swift-tests]]
# --quick keeps the Debug build and smoke checks, with optional Swift tests.
#
# Exit codes match the macOS gate: 10 for a failed check, 11 for failing
# test suites.
set -euo pipefail

full=true
swift_tests=true
case "$#:${1-}:${2-}" in
  0::) ;;
  1:--quick:) full=false; swift_tests=false ;;
  2:--quick:--swift-tests) full=false ;;
  *) echo 'Usage: scripts/linux/check.sh [--quick [--swift-tests]]' >&2; exit 64 ;;
esac

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT_DIR"

log() { printf '[check] %s\n' "$*"; }
fail() { printf 'error: %s\n' "$*" >&2; exit 10; }

for command_name in jq node npm python3 nc uuidgen gtk4-broadwayd; do
  command -v "$command_name" >/dev/null 2>&1 || fail "required command not found: $command_name"
done

# Runs one step. Lanes run at the same time, so a step's output goes to a file
# and is printed only when the step fails.
step() {
  local label="$1" output started=$SECONDS
  shift
  log "$label ..."
  output="$(mktemp "$work/step.XXXXXX")"
  if "$@" > "$output" 2>&1; then
    log "$label passed ($((SECONDS - started))s)"
  else
    { cat "$output"; printf 'error: %s failed (%ss)\n' "$label" "$((SECONDS - started))"; } >&2
    return 1
  fi
}

run_web_panel_tests() {
  local package_dir
  for package_dir in "$ROOT_DIR/WebPanels/LocalDocumentApp" "$ROOT_DIR/WebPanels/ScratchpadApp"; do
    log "Installing and testing $(basename "$package_dir")"
    (cd "$package_dir" && npm ci --no-audit --no-fund && npm test) || return 1
  done
}

# Platform-neutral checks shared with the macOS gate. The remote-* self-tests
# cover the macOS remote validation wrappers and stay in that gate.
script_lane() {
  step "Runtime ownership self-test" scripts/automation/runtime-ownership-self-test.sh
  step "Artifact cleanup self-test" scripts/automation/cleanup-artifacts-self-test.sh
  step "Tailscale Serve auth probe self-test" scripts/automation/tailscale-serve-auth-probe-self-test.sh
  step "Agent plugin self-test" scripts/agents/toastty-plugin-self-test.sh
  step "Computer Use protocol tests" node --test Tests/RemoteScripts/ComputerUseProtocolTests.mjs
  step "Remote web client tests" node --test Tests/RemoteWebClient/RemoteWebClientReconnectTests.mjs
  step "Web panel tests" run_web_panel_tests
}

products=(--product toastty-linux --product toastty --product toastty-agent-shim --product toastty-crash-backtrace)

# Smoke runs use the shared smoke scripts on Broadway.
smoke_lane() {
  step "Workspace tabs smoke" scripts/automation/workspace-tabs-smoke.sh
  step "UI smoke" scripts/automation/smoke-ui.sh
}

# Tasks and the coordinator: CLI, Tasks view, sidebar, chat and dock, quick
# entry, What's new (debug build, Broadway).
tasks_lane() {
  step "Tasks end-to-end" scripts/linux/e2e-tasks.sh
  # Exercise linked chat messages with an accessibility client on headless sway.
  step "Accessibility end-to-end" scripts/linux/e2e-accessibility.sh
}

# The packages a release ships (.deb and AppImage), launched and checked
# without agents (scripts/linux/test-package.sh runs Claude and Codex in the
# release flow). Version 0.0.0-0 keeps them apart from real release builds.
run_package_test() {
  scripts/linux/fetch-appimagetool.sh >/dev/null || return 1
  scripts/linux/package.sh --version 0.0.0 --build-number 0 --no-build || return 1
  scripts/linux/test-package.sh --release-dir "$ROOT_DIR/artifacts/release/linux/0.0.0-0" --agents none \
    --out "$ROOT_DIR/artifacts/package-tests/check-$(date +%Y%m%d-%H%M%S)"
}

# The release build is mostly one long compiler process, so it runs beside the
# debug build and its checks. Two builds cannot share a directory: this one has
# its own, which install.sh then installs from.
release_lane() {
  local scratch="$ROOT_DIR/linux/.build/check-release"
  export TOASTTY_LINUX_BUILD_DIR="$scratch/release"
  step "Release build" scripts/linux/build.sh --release "${products[@]}" -- --scratch-path "$scratch"
  # Check the installed layout (bundled CLI, shim, skills, web panels) before packaging.
  step "Release install end-to-end" scripts/linux/e2e-install.sh --release
  step "Package test (.deb and AppImage)" run_package_test
}

work="$(mktemp -d "${TMPDIR:-/tmp}/toastty-check.XXXXXX")"
declare -A lane_of=()
cleanup() {
  # A lane is the leader of its own process group.
  local pid
  for pid in "${!lane_of[@]}"; do kill -TERM -- "-$pid" 2>/dev/null || true; done
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# Starts a lane with its own runtime directory, where Broadway displays and
# the app keep their sockets. A lane ends at its first failed step.
start_lane() {
  local name="$1"
  set -m
  (
    set -euo pipefail
    trap - EXIT INT TERM
    XDG_RUNTIME_DIR="$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/tc.XXXX")"
    export XDG_RUNTIME_DIR
    trap 'rm -rf "$XDG_RUNTIME_DIR"' EXIT
    "$name"
  ) < /dev/null &
  lane_of[$!]="$name"
  set +m
}

failed=()
wait_for_lanes() {
  local pid="" result
  while (( ${#lane_of[@]} > 0 )); do
    result=0
    wait -n -p pid "${!lane_of[@]}" || result=$?
    [[ "$result" == 0 ]] || failed+=("${lane_of[$pid]}")
    unset "lane_of[$pid]"
  done
}

# The gate is Ghostty-backed, as on macOS.
[[ -d "$ROOT_DIR/linux/.deps/ghostty/lib" ]] \
  || fail "libghostty is missing; run linux/ghostty/build-libghostty.sh first"

start_lane script_lane
step "Ghostty widget test" linux/ghostty/test/run-tests.sh --no-build || exit 10
python3 scripts/linux/sync-shared-sources.py
if "$full"; then start_lane release_lane; fi
step "Debug build" scripts/linux/build.sh "${products[@]}" || exit 10
start_lane smoke_lane
start_lane tasks_lane
tests=0
if "$swift_tests"; then
  log "Test suites"
  scripts/linux/test.sh || tests=$?
fi
wait_for_lanes
if (( ${#failed[@]} > 0 )); then fail "failed: ${failed[*]}"; fi
[[ "$tests" == 0 ]] || { echo "error: test suites failed" >&2; exit 11; }
log "Linux gate passed in ${SECONDS}s (full=$full, Swift tests=$swift_tests)"
