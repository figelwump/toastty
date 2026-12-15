#!/usr/bin/env bash
# Full local gate for the Linux port; scripts/automation/check.sh runs this
# on Linux. Same shape as the macOS gate: platform-neutral self-tests and web
# panel tests, Ghostty-backed build, smoke runs, the packaged .deb and
# AppImage, then the test suites. GUI steps run on private Broadway displays.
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

step() {
  local label="$1"
  shift
  log "$label"
  "$@" || fail "$label failed"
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
step "Runtime ownership self-test" scripts/automation/runtime-ownership-self-test.sh
step "Artifact cleanup self-test" scripts/automation/cleanup-artifacts-self-test.sh
step "Tailscale Serve auth probe self-test" scripts/automation/tailscale-serve-auth-probe-self-test.sh
step "Agent plugin self-test" scripts/agents/toastty-plugin-self-test.sh
step "Computer Use protocol tests" node --test Tests/RemoteScripts/ComputerUseProtocolTests.mjs
step "Remote web client tests" node --test Tests/RemoteWebClient/RemoteWebClientReconnectTests.mjs
step "Web panel tests" run_web_panel_tests

# The gate is Ghostty-backed, as on macOS.
[[ -d "$ROOT_DIR/linux/.deps/ghostty/lib" ]] \
  || fail "libghostty is missing; run linux/ghostty/build-libghostty.sh first"
step "Ghostty widget test" linux/ghostty/test/run-tests.sh --no-build

step "Debug build" scripts/linux/build.sh --product toastty-linux --product toastty --product toastty-agent-shim --product toastty-crash-backtrace
if "$full"; then
  step "Release build" scripts/linux/build.sh --release --product toastty-linux --product toastty --product toastty-agent-shim --product toastty-crash-backtrace
fi

# Smoke runs use the shared smoke scripts on Broadway.
step "Workspace tabs smoke" scripts/automation/workspace-tabs-smoke.sh
step "UI smoke" scripts/automation/smoke-ui.sh
# Tasks and the coordinator: CLI, Tasks view, sidebar, chat and dock, quick
# entry, What's new (debug build, Broadway).
step "Tasks end-to-end" scripts/linux/e2e-tasks.sh
# An accessibility client against chat messages with links, on headless sway.
step "Accessibility end-to-end" scripts/linux/e2e-accessibility.sh
# The packages a release ships (.deb and AppImage), launched and checked
# without agents (scripts/linux/test-package.sh runs Claude and Codex in the
# release flow). Version 0.0.0-0 keeps them apart from real release builds.
run_package_test() {
  scripts/linux/fetch-appimagetool.sh >/dev/null || return 1
  scripts/linux/package.sh --version 0.0.0 --build-number 0 --no-build || return 1
  scripts/linux/test-package.sh --release-dir "$ROOT_DIR/artifacts/release/linux/0.0.0-0" --agents none \
    --out "$ROOT_DIR/artifacts/package-tests/check-$(date +%Y%m%d-%H%M%S)"
}
if "$full"; then
  # Check the installed layout (bundled CLI, shim, skills, web panels) before packaging.
  step "Release install end-to-end" scripts/linux/e2e-install.sh --release
  step "Package test (.deb and AppImage)" run_package_test
fi

if "$swift_tests"; then
  log "Test suites"
  scripts/linux/test.sh || exit 11
fi
log "Linux gate passed (full=$full, Swift tests=$swift_tests)"
