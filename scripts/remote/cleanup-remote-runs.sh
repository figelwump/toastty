#!/usr/bin/env bash
set -euo pipefail

REMOTE_EXEC=0
if [[ "${1:-}" == "--remote-exec" ]]; then
  REMOTE_EXEC=1
  ROOT_DIR=""
  SCRIPT_PATH=""
else
  ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
  SCRIPT_PATH="$ROOT_DIR/scripts/remote/cleanup-remote-runs.sh"
fi

MODE="dry-run"
MAX_AGE_HOURS=24
MAX_DELETE_COUNT=10
NOW_EPOCH="$(date +%s)"
REMOTE_HOST="${TOASTTY_REMOTE_GUI_HOST:-}"
REMOTE_REPO_ROOT="${TOASTTY_REMOTE_GUI_REPO_ROOT:-}"
REMOTE_GUI_ROOT="${TOASTTY_REMOTE_GUI_ROOT:-}"
LOCK_DIR=""

usage() {
  cat <<'EOF'
Usage: ./scripts/remote/cleanup-remote-runs.sh --dry-run|--apply

Prune only known caches of ended, copy-verified runs. Keep run folders,
source, evidence, explicitly kept runs and anything with uncertain ownership.

Run through `sv exec --` so the manifest-scoped remote host and roots are
available. The default is a dry run.

Options:
  --dry-run             Report eligible remote runs without deleting them.
  --apply               Revalidate and prune eligible caches.
  --max-age-hours <n>   Retention in hours (default: 24).
  --max-delete <n>      Maximum runs pruned per apply (default: 10).
  -h, --help            Show this help.
EOF
}

log() {
  printf '[remote-run-cleanup] %s\n' "$*"
}

warn() {
  printf 'warning: %s\n' "$*" >&2
}

fail() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  if [[ -n "$LOCK_DIR" && -d "$LOCK_DIR" ]]; then
    rm -f -- "$LOCK_DIR/owner.json"
    rmdir "$LOCK_DIR" 2>/dev/null || true
  fi
}
trap cleanup EXIT

require_command() {
  command -v "$1" >/dev/null 2>&1 || fail "Missing required command: $1"
}

encode_base64() {
  printf '%s' "$1" | base64 | tr -d '\n'
}

decode_base64() {
  if base64 --help 2>&1 | grep -q -- '--decode'; then
    printf '%s' "$1" | base64 --decode
  else
    printf '%s' "$1" | base64 -D
  fi
}

validate_remote_identity() {
  local repo_root
  local git_root
  local gui_root

  [[ "$REMOTE_REPO_ROOT" == /* && "$REMOTE_GUI_ROOT" == /* ]] \
    || fail "remote repository and validation roots must be absolute"
  [[ -f "$REMOTE_REPO_ROOT/Project.swift" && -f "$REMOTE_REPO_ROOT/scripts/remote/test.sh" ]] \
    || fail "remote repository markers are missing"
  [[ -d "$REMOTE_GUI_ROOT/test-runs" && -d "$REMOTE_GUI_ROOT/worktrees" ]] \
    || fail "remote validation root is missing test-runs/worktrees"
  [[ ! -L "$REMOTE_GUI_ROOT/test-runs" && ! -L "$REMOTE_GUI_ROOT/worktrees" ]] \
    || fail "remote test-runs/worktrees containers must not be symlinks"
  [[ -O "$REMOTE_GUI_ROOT/test-runs" && -O "$REMOTE_GUI_ROOT/worktrees" ]] \
    || fail "remote test-runs/worktrees containers must be owned by the cleanup user"

  repo_root="$(cd "$REMOTE_REPO_ROOT" && pwd -P)"
  git_root="$(git -C "$REMOTE_REPO_ROOT" rev-parse --show-toplevel 2>/dev/null)" \
    || fail "remote repository root is not a git worktree"
  git_root="$(cd "$git_root" && pwd -P)"
  [[ "$repo_root" == "$git_root" ]] || fail "remote repository root is not the git top level"
  gui_root="$(cd "$REMOTE_GUI_ROOT" && pwd -P)"
  case "$gui_root" in
    "$repo_root"|"$repo_root"/*) fail "remote validation root must not be inside the repository" ;;
  esac
  case "$gui_root" in
    /|/Users|/Users/*/GiantThings) fail "remote validation root is too broad: $gui_root" ;;
  esac

  REMOTE_REPO_ROOT="$repo_root"
  REMOTE_GUI_ROOT="$gui_root"
}

process_matches_live_owner() {
  local pid="$1"
  local expected_started_at="$2"
  local actual_started_at
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  actual_started_at="$(LC_ALL=C TZ=UTC ps -o lstart= -p "$pid" 2>/dev/null | awk '{$1=$1; print}' || true)"
  if [[ -n "$actual_started_at" ]]; then
    [[ "$actual_started_at" == "$expected_started_at" ]]
    return
  fi
  kill -0 "$pid" >/dev/null 2>&1
}

cleanup_lock_is_stale() {
  local lock_dir="$1"
  local owner_path="$lock_dir/owner.json"
  local created_epoch
  local owner_pid
  local owner_started_at

  [[ -f "$owner_path" && ! -L "$owner_path" ]] || return 1
  created_epoch="$(jq -er '.createdAtEpoch | select(type == "number" and floor == .)' "$owner_path" 2>/dev/null)" \
    || return 1
  owner_pid="$(jq -er '.pid | select(type == "number" and floor == . and . > 0)' "$owner_path" 2>/dev/null)" \
    || return 1
  owner_started_at="$(jq -er '.startedAt | select(type == "string" and length > 0)' "$owner_path" 2>/dev/null)" \
    || return 1
  (( NOW_EPOCH - created_epoch >= 7200 )) || return 1
  ! process_matches_live_owner "$owner_pid" "$owner_started_at"
}

run_remote_mode() {
  [[ $# -eq 7 || $# -eq 9 ]] || fail "invalid remote cleanup invocation"
  MODE="$1"
  NOW_EPOCH="$2"
  MAX_AGE_HOURS="$3"
  MAX_DELETE_COUNT="$4"
  REMOTE_REPO_ROOT="$(decode_base64 "$5")"
  REMOTE_GUI_ROOT="$(decode_base64 "$6")"
  local expected_script_name="$7"
  local reserve_bytes="${8:-0}"
  local service_lock_fd="${9:-}"
  [[ "$expected_script_name" == "cleanup-remote-runs.sh" ]] || fail "invalid script identity"

  [[ "$MODE" == "dry-run" || "$MODE" == "apply" ]] || fail "invalid mode: $MODE"
  [[ "$NOW_EPOCH" =~ ^[0-9]+$ ]] || fail "cleanup clock must be a Unix timestamp"
  [[ "$MAX_AGE_HOURS" =~ ^[0-9]+$ && "$MAX_AGE_HOURS" != "0" ]] || fail "retention must be positive"
  [[ "$MAX_DELETE_COUNT" =~ ^[0-9]+$ && "$MAX_DELETE_COUNT" != "0" ]] || fail "deletion cap must be positive"
  [[ "$reserve_bytes" =~ ^[0-9]+$ ]] || fail "disk reserve must be a byte count"
  if [[ $# -eq 9 ]]; then
    [[ "$reserve_bytes" != "0" && "$service_lock_fd" =~ ^[0-9]+$ ]] || fail "invalid pressure cleanup invocation"
  fi

  require_command base64
  require_command git
  require_command jq
  require_command ps
  validate_remote_identity
  if [[ "$MODE" == "apply" && "$reserve_bytes" == "0" ]]; then
    LOCK_DIR="$REMOTE_GUI_ROOT/.remote-run-cleanup.lock"
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
      if cleanup_lock_is_stale "$LOCK_DIR"; then
        local stale_lock_dir="${LOCK_DIR}.stale-$$-${RANDOM}"
        if mv "$LOCK_DIR" "$stale_lock_dir" 2>/dev/null; then
          rm -rf -- "$stale_lock_dir"
          mkdir "$LOCK_DIR" || fail "failed to reacquire stale cleanup lock"
        else
          LOCK_DIR=""
          fail "remote run cleanup lock changed during stale-lock recovery"
        fi
      else
        LOCK_DIR=""
        fail "remote run cleanup is already running or has an ambiguous lock"
      fi
    fi
    if ! jq -n \
      --argjson pid "$$" \
      --arg startedAt "$(LC_ALL=C TZ=UTC ps -o lstart= -p "$$" | awk '{$1=$1; print}')" \
      --argjson createdAtEpoch "$NOW_EPOCH" \
      '{pid:$pid,startedAt:$startedAt,createdAtEpoch:$createdAtEpoch}' \
      >"$LOCK_DIR/owner.json"; then
      fail "failed to write cleanup lock ownership"
    fi
  fi

  # The pressure pass holds the installed service lock, which is validated by
  # the helper. It can recover space without creating another lock directory.
  # SSH receives the caller's helper. launchd uses the hash-checked bundle.
  if [[ -n "${RUN_CLEANUP_SOURCE:-}" ]]; then
    /usr/bin/python3 -I - sweep "$REMOTE_GUI_ROOT" "$MODE" "$((NOW_EPOCH - MAX_AGE_HOURS * 3600))" "$MAX_DELETE_COUNT" "$reserve_bytes" "$service_lock_fd" <<<"$RUN_CLEANUP_SOURCE"
  else
    /usr/bin/python3 -I "$(dirname "${BASH_SOURCE[0]}")/run-cleanup.py" sweep \
      "$REMOTE_GUI_ROOT" "$MODE" "$((NOW_EPOCH - MAX_AGE_HOURS * 3600))" "$MAX_DELETE_COUNT" "$reserve_bytes" "$service_lock_fd"
  fi
}

run_local_mode() {
  [[ -n "$REMOTE_HOST" ]] || fail "TOASTTY_REMOTE_GUI_HOST is required; run through sv exec --"
  [[ -n "$REMOTE_REPO_ROOT" && -n "$REMOTE_GUI_ROOT" ]] || fail "remote roots are required"
  require_command base64
  require_command ssh
  log "target=$REMOTE_HOST mode=$MODE retention_hours=$MAX_AGE_HOURS max_delete=$MAX_DELETE_COUNT"
  local helper
  helper="$(cat "$ROOT_DIR/scripts/remote/run-cleanup.py")"
  { printf 'RUN_CLEANUP_SOURCE=%q\n' "$helper"; cat "$SCRIPT_PATH"; } | \
  ssh -T -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=30 -o ServerAliveCountMax=3 "$REMOTE_HOST" /bin/bash -s -- \
    --remote-exec \
    "$MODE" \
    "$NOW_EPOCH" \
    "$MAX_AGE_HOURS" \
    "$MAX_DELETE_COUNT" \
    "$(encode_base64 "$REMOTE_REPO_ROOT")" \
    "$(encode_base64 "$REMOTE_GUI_ROOT")" \
    "cleanup-remote-runs.sh"
}

main() {
  if [[ "$REMOTE_EXEC" == "1" ]]; then
    shift
    run_remote_mode "$@"
    return
  fi
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run)
        [[ "$MODE" != "apply" ]] || fail "--dry-run and --apply cannot be combined"
        MODE="dry-run"
        ;;
      --apply)
        [[ "$MODE" != "dry-run" || "${DRY_RUN_EXPLICIT:-0}" != "1" ]] \
          || fail "--dry-run and --apply cannot be combined"
        MODE="apply"
        ;;
      --max-age-hours)
        [[ $# -ge 2 ]] || fail "--max-age-hours requires a value"
        MAX_AGE_HOURS="$2"
        shift
        ;;
      --max-delete)
        [[ $# -ge 2 ]] || fail "--max-delete requires a value"
        MAX_DELETE_COUNT="$2"
        shift
        ;;
      -h|--help)
        usage
        return
        ;;
      *) fail "unknown argument: $1" ;;
    esac
    [[ "$1" == "--dry-run" ]] && DRY_RUN_EXPLICIT=1
    shift
  done
  run_local_mode
}

main "$@"
