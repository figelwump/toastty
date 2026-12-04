#!/usr/bin/env bash
# Runs on a disposable NoMac Mac, where nomac.py puts it with the check's
# inputs. The check itself is the same remote side of test.sh or validate.sh
# that runs on the Mac mini.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd -P)"
CONTROLLER="$ROOT/run/controller"
source "$CONTROLLER/scripts/remote/run-support.sh"
source "$ROOT/environment.sh"

export PATH="/opt/homebrew/bin:$PATH"
export ARCH=arm64 HOMEBREW_NO_AUTO_UPDATE=1 MISE_YES=1
export TOASTTY_REMOTE_TEST_REMOTE_RUN_ROOT="$ROOT/run" TOASTTY_REMOTE_TEST_REMOTE_WORKTREE_DIR="$ROOT/src"
export TOASTTY_REMOTE_VALIDATE_REMOTE_RUN_ROOT="$ROOT/run" TOASTTY_REMOTE_VALIDATE_REMOTE_WORKTREE_DIR="$ROOT/src"
export TOASTTY_REMOTE_ADMISSION_MARKER="$ROOT/run/desktop-active"
[[ ! -d "$ROOT/share/ghostty" ]] || export GHOSTTY_RESOURCES_DIR="$ROOT/share/ghostty"

cd "$ROOT/src"
tools=("node@$(tr -d '[:space:]' <.node-version)" "tuist@$(awk '$1 == "tuist" { print $2 }' .tool-versions)")

case "${1:-}" in
  setup)
    command -v mise >/dev/null || brew install --quiet mise
    mise install "${tools[@]}"
    # The Mac mini has these too: some tests and checks use them.
    if [[ "$TOASTTY_NOMAC_SCRIPT" == scripts/remote/validate.sh ]]; then
      command -v peekaboo >/dev/null || brew install --quiet steipete/tap/peekaboo
      # A failed generation here is a setup failure, not a failed check.
      TUIST_TOASTTY_DISABLE_PUSH=1 mise exec "${tools[@]}" -- ./scripts/dev/bootstrap-worktree.sh
    elif [[ "${TOASTTY_REMOTE_TEST_PLATFORM:-}" == macos ]]; then
      npm install --global --silent @openai/codex
    fi
    ;;
  start)
    # Detached, because a NoMac job runs for one hour at most.
    (
      status=0
      mise exec "${tools[@]}" -- /bin/bash "$CONTROLLER/$TOASTTY_NOMAC_SCRIPT" --remote-exec || status=$?
      printf '%s\n' "$status" >"$ROOT/check-exit"
    ) >"$ROOT/run/session.log" 2>&1 </dev/null &
    ;;
  wait)
    for _ in $(seq 1 40); do
      if [[ -f "$ROOT/check-exit" ]]; then
        cat "$ROOT/run/result.json" 2>/dev/null || true
        exit 0
      fi
      sleep 1
    done
    tail -n 1 "$ROOT/run/session.log"
    exit 1
    ;;
  evidence)
    excludes=()
    if [[ "${TOASTTY_NOMAC_FULL_ARTIFACTS:-0}" != 1 ]]; then
      while IFS= read -r path; do
        excludes+=(--exclude "./$path")
      done < <(toastty_run_cache_paths)
    fi
    COPYFILE_DISABLE=1 tar -czf "$ROOT/evidence.tar.gz" ${excludes[@]+"${excludes[@]}"} -C "$ROOT/run" .
    shasum -a 256 "$ROOT/evidence.tar.gz"
    ;;
  *)
    exit 64
    ;;
esac
