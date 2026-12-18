#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
source "$ROOT_DIR/scripts/remote/run-support.sh"
source "$ROOT_DIR/scripts/automation/runtime-ownership.sh"
source "$ROOT_DIR/scripts/remote/ios-simulator-run.sh"
SCRIPT_PATH="scripts/remote/validate.sh"

REMOTE_EXEC=0
EXPLICIT_RUN_LABEL="${RUN_LABEL:-}"
RUN_LABEL="${RUN_LABEL:-$(toastty_default_run_label validate)}"
VALIDATION_SCOPE="working-tree"
REF_SPEC=""
SMOKE_TEST=""
VALIDATION_COMMAND=""
KEEP_REMOTE=0
FULL_ARTIFACTS=0
RUN_HOST=auto
SYNC_GHOSTTY_ARTIFACTS=0
REQUIRE_REMOTE=1
SETUP_ERROR_EXIT_CODE=78
NOMAC_TIME_LIMIT_SECONDS=3600

DEFAULT_REMOTE_REPO_ROOT="$ROOT_DIR"
REMOTE_HOST="${TOASTTY_REMOTE_GUI_HOST:-}"
REMOTE_REPO_ROOT="${TOASTTY_REMOTE_GUI_REPO_ROOT:-$DEFAULT_REMOTE_REPO_ROOT}"
DEFAULT_REMOTE_GUI_ROOT="$(dirname "$REMOTE_REPO_ROOT")/toastty-remote-gui"
REMOTE_GUI_ROOT="${TOASTTY_REMOTE_GUI_ROOT:-$DEFAULT_REMOTE_GUI_ROOT}"

LOCAL_ARTIFACTS_DIR=""
REMOTE_PREFLIGHT_ERROR=""
REMOTE_CUSTOM_CLEANUP_SOCKET_PATH=""
REMOTE_CUSTOM_CLEANUP_APP_PID=""
REMOTE_CUSTOM_CLEANUP_CAFFEINATE_PID=""
REMOTE_CUSTOM_CLEANUP_TERM_ATTEMPTS=20

usage() {
  cat <<'EOF'
Usage:
  ./scripts/remote/validate.sh [options]

Runs Toastty validation on a disposable NoMac cloud Mac, or on the Mac mini when
NoMac gives no result. A failed check is a result: it does not move to the Mac
mini. On the Mac mini, the wrapper creates a disposable worktree over SSH, syncs
the requested change scope into it, runs the selected validation flow, and
copies the artifacts back locally.

Options:
  --host auto|nomac|mini                Where to run: a disposable NoMac Mac first and the Mac mini when
                                        NoMac gives no result (auto, the default), or only one of them.
                                        A check that needs a signed-in Claude or Codex, Tailscale or a paired
                                        phone needs the Mac mini.
  --smoke-test smoke-ui|workspace-tabs|workspace-scope|shortcut-hints|shortcut-trace
                                      Remote smoke test to run
  --scope working-tree|head|ref         Local change scope to validate (default: working-tree)
  --ref <git-ref>                       Git ref to export when --scope ref is used
  --run-label <label>                   Stable run label used for local and remote artifacts
  --require-remote                      Compatibility flag; remote execution is always required
  --full-artifacts                      Copy build products and caches as well as evidence
  --keep-remote                         Keep the remote worktree and run directory after completion (Mac mini only)
  --sync-ghostty-artifacts              Copy this checkout's Dependencies/GhosttyKit.* into the remote worktree,
                                        instead of linking the remote primary checkout's artifacts
  --remote-exec                         Internal mode used on the remote host
  -h, --help                            Show this help

Local environment, which sv exec gives:
  NOMAC_API_KEY                         NoMac account key; without it, runs go to the Mac mini
  TOASTTY_REMOTE_GUI_HOST               SSH host of the Mac mini

Optional local environment:
  TOASTTY_REMOTE_GUI_REPO_ROOT          Absolute Toastty repo path on the remote host
  TOASTTY_REMOTE_GUI_ROOT               Remote directory that will hold disposable worktrees and runs

Notes:
  - Remote preflight or execution failures fail the check. There is no local fallback.
  - Native builds and GUI checks never run on the calling Mac through this wrapper.
  - --validation-command is the supported path for foreground-capable remote
    checks (Peekaboo screenshots, menu clicks, focus) after Toastty launches on
    the remote host. It exports TOASTTY_PID, TOASTTY_SOCKET_PATH, TOASTTY_APP_BUNDLE,
    TOASTTY_INSTANCE_JSON, TOASTTY_RUNTIME_HOME, TOASTTY_DERIVED_PATH, and
    TOASTTY_ARTIFACTS_DIR to the command.
EOF
}

log() {
  printf '[validate] %s\n' "$*"
}

warn() {
  printf 'warning: %s\n' "$*" >&2
}

fail() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

remote_custom_pid_is_safe() {
  local pid="$1"
  local decimal_pid

  [[ "$pid" =~ ^[0-9]{1,10}$ ]] || return 1
  decimal_pid="$pid"
  while [[ "$decimal_pid" == 0* && "${#decimal_pid}" -gt 1 ]]; do
    decimal_pid="${decimal_pid#0}"
  done
  ((decimal_pid > 1))
}

remote_custom_process_tree() {
  local root_pid="$1"
  local child_pid

  remote_custom_pid_is_safe "$root_pid" || return 0
  if command -v pgrep >/dev/null 2>&1; then
    while IFS= read -r child_pid; do
      remote_custom_pid_is_safe "$child_pid" || continue
      remote_custom_process_tree "$child_pid"
    done < <(pgrep -P "$root_pid" 2>/dev/null || true)
  fi
  printf '%s\n' "$root_pid"
}

cleanup_remote_custom_mode() {
  local cleanup_exit_code=$?
  local cleanup_pid="$REMOTE_CUSTOM_CLEANUP_APP_PID"
  local process_pid
  local attempt
  local process_is_live
  local -a process_tree=()

  if [[ -n "$REMOTE_CUSTOM_CLEANUP_SOCKET_PATH" ]]; then
    rm -f "$REMOTE_CUSTOM_CLEANUP_SOCKET_PATH" || true
  fi
  if [[ -n "${REMOTE_CUSTOM_CLEANUP_CAFFEINATE_PID:-}" ]]; then
    kill "$REMOTE_CUSTOM_CLEANUP_CAFFEINATE_PID" >/dev/null 2>&1 || true
    REMOTE_CUSTOM_CLEANUP_CAFFEINATE_PID=""
  fi
  if remote_custom_pid_is_safe "$cleanup_pid"; then
    while IFS= read -r process_pid; do
      [[ -n "$process_pid" ]] && process_tree+=("$process_pid")
    done < <(remote_custom_process_tree "$cleanup_pid")

    # Stop the trusted root first so it cannot keep spawning work while its
    # already-discovered descendants are being terminated.
    for ((attempt = ${#process_tree[@]} - 1; attempt >= 0; attempt -= 1)); do
      kill -TERM "${process_tree[$attempt]}" >/dev/null 2>&1 || true
    done

    for ((attempt = 0; attempt < REMOTE_CUSTOM_CLEANUP_TERM_ATTEMPTS; attempt += 1)); do
      process_is_live=0
      for process_pid in "${process_tree[@]}"; do
        if kill -0 "$process_pid" >/dev/null 2>&1; then
          process_is_live=1
          break
        fi
      done
      [[ "$process_is_live" == "0" ]] && break
      sleep 0.1
    done

    # Refresh descendants before escalation in case the app resisted TERM and
    # spawned more work during the grace period. Also retain the initial list so
    # children orphaned by an exiting root cannot escape cleanup.
    while IFS= read -r process_pid; do
      remote_custom_pid_is_safe "$process_pid" || continue
      kill -KILL "$process_pid" >/dev/null 2>&1 || true
    done < <(remote_custom_process_tree "$cleanup_pid")
    for process_pid in "${process_tree[@]}"; do
      kill -KILL "$process_pid" >/dev/null 2>&1 || true
    done
    wait "$cleanup_pid" >/dev/null 2>&1 || true
  fi

  return "$cleanup_exit_code"
}

require_command() {
  local command_name="$1"
  command -v "$command_name" >/dev/null 2>&1 || fail "Missing required command: $command_name"
}

escape_sh() {
  printf "%q" "$1"
}

encode_base64() {
  printf '%s' "$1" | base64 | tr -d '\n'
}

decode_base64() {
  local value="$1"
  if base64 --help 2>&1 | grep -q -- '--decode'; then
    printf '%s' "$value" | base64 --decode
    return
  fi
  printf '%s' "$value" | base64 -D
}

timestamp_utc() {
  date -u +"%Y-%m-%dT%H:%M:%SZ"
}

json_escape() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  value="${value//$'\n'/\\n}"
  value="${value//$'\r'/\\r}"
  printf '%s' "$value"
}

smoke_script_path() {
  case "$1" in
    smoke-ui)
      printf 'scripts/automation/smoke-ui.sh\n'
      ;;
    workspace-tabs)
      printf 'scripts/automation/workspace-tabs-smoke.sh\n'
      ;;
    workspace-scope)
      printf 'scripts/automation/workspace-scope-smoke.sh\n'
      ;;
    shortcut-hints)
      printf 'scripts/automation/shortcut-hints-smoke.sh\n'
      ;;
    shortcut-trace)
      printf 'scripts/automation/shortcut-trace.sh\n'
      ;;
    *)
      return 1
      ;;
  esac
}

smoke_run_id() {
  local smoke_test="$1"
  local run_label="$2"
  case "$smoke_test" in
    smoke-ui)
      printf 'smoke-%s\n' "$run_label"
      ;;
    workspace-tabs)
      printf 'workspace-tabs-smoke-%s\n' "$run_label"
      ;;
    workspace-scope)
      printf 'workspace-scope-smoke-%s\n' "$run_label"
      ;;
    shortcut-hints)
      printf 'shortcut-hints-smoke-%s\n' "$run_label"
      ;;
    shortcut-trace)
      printf 'shortcut-trace-%s\n' "$run_label"
      ;;
    *)
      return 1
      ;;
  esac
}

smoke_env_names() {
  case "$1" in
    smoke-ui)
      cat <<'EOF'
FIXTURE
TOASTTY_SMOKE_RESTORE_FRONT_APP
TUIST_DISABLE_GHOSTTY
TOASTTY_DISABLE_GHOSTTY
EOF
      ;;
    workspace-tabs)
      cat <<'EOF'
FIXTURE
UNREAD_FIXTURE
TOASTTY_WORKSPACE_TABS_RESTORE_FRONT_APP
TUIST_DISABLE_GHOSTTY
TOASTTY_DISABLE_GHOSTTY
EOF
      ;;
    workspace-scope)
      cat <<'EOF'
TOASTTY_WORKSPACE_SCOPE_RESTORE_FRONT_APP
TUIST_DISABLE_GHOSTTY
TOASTTY_DISABLE_GHOSTTY
EOF
      ;;
    shortcut-hints)
      cat <<'EOF'
FIXTURE
TOASTTY_SHORTCUT_HINTS_RESTORE_FRONT_APP
TUIST_DISABLE_GHOSTTY
TOASTTY_DISABLE_GHOSTTY
EOF
      ;;
    shortcut-trace)
      cat <<'EOF'
FIXTURE
CLICK_X
CLICK_Y
SPLIT_KEY_CODE
FOCUS_NEXT_KEY_CODE
FOCUS_PREVIOUS_KEY_CODE
RESIZE_KEY_CODE
EQUALIZE_KEY_CODE
TUIST_DISABLE_GHOSTTY
TOASTTY_DISABLE_GHOSTTY
EOF
      ;;
    *)
      return 1
      ;;
  esac
}

build_smoke_env_script() {
  local smoke_test="$1"
  local env_name

  while IFS= read -r env_name; do
    [[ -n "$env_name" ]] || continue
    if [[ "${!env_name+x}" == "x" ]]; then
      printf 'export %s=%q\n' "$env_name" "${!env_name}"
    fi
  done < <(smoke_env_names "$smoke_test")
}

write_request_env() {
  local path="$1"
  cat >"$path" <<EOF
run_label=$RUN_LABEL
scope=$VALIDATION_SCOPE
smoke_test=$SMOKE_TEST
requested_target=remote
require_remote=$REQUIRE_REMOTE
remote_host=$REMOTE_HOST
remote_repo_root=$REMOTE_REPO_ROOT
remote_gui_root=$REMOTE_GUI_ROOT
EOF
}

write_result_json() {
  local path="$1"
  local requested_target="$2"
  local execution_target="$3"
  local status="$4"
  local smoke_test="$5"
  local started_at="$6"
  local ended_at="$7"
  local remote_run_root="$8"
  local fallback_reason="$9"
  local failure_summary="${10}"

  mkdir -p "$(dirname "$path")"

  local smoke_value='null'
  local remote_run_root_value='null'
  local fallback_reason_value='null'
  local failure_summary_value='null'

  if [[ -n "$smoke_test" ]]; then
    smoke_value="\"$(json_escape "$smoke_test")\""
  fi
  if [[ -n "$remote_run_root" ]]; then
    remote_run_root_value="\"$(json_escape "$remote_run_root")\""
  fi
  if [[ -n "$fallback_reason" ]]; then
    fallback_reason_value="\"$(json_escape "$fallback_reason")\""
  fi
  if [[ -n "$failure_summary" ]]; then
    failure_summary_value="\"$(json_escape "$failure_summary")\""
  fi

  cat >"$path" <<EOF
{
  "schemaVersion": 1,
  "requestedTarget": "$(json_escape "$requested_target")",
  "executionTarget": "$(json_escape "$execution_target")",
  "status": "$(json_escape "$status")",
  "smokeTest": $smoke_value,
  "startedAt": "$(json_escape "$started_at")",
  "endedAt": "$(json_escape "$ended_at")",
  "remoteRunRoot": $remote_run_root_value,
  "fallbackReason": $fallback_reason_value,
  "failureSummary": $failure_summary_value
}
EOF
}

export_ref_tree() {
  local ref_name="$1"
  local export_root
  export_root="$(mktemp -d)"
  git -C "$ROOT_DIR" archive "$ref_name" | tar -x -C "$export_root"
  printf '%s\n' "$export_root"
}

sync_worktree_to_remote() {
  local source_root="$1"
  local remote_worktree_dir="$2"

  rsync -a --delete \
    -e 'ssh -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=30 -o ServerAliveCountMax=3' \
    --exclude '.git' \
    --exclude '.DS_Store' \
    --exclude 'artifacts' \
    --exclude 'Derived' \
    --exclude 'Derived*' \
    --exclude 'toastty.xcodeproj' \
    --exclude 'toastty.xcworkspace' \
    --exclude 'Tuist/.build' \
    --exclude 'Dependencies/GhosttyKit.Debug.xcframework' \
    --exclude 'Dependencies/GhosttyKit.Release.xcframework' \
    --exclude 'Dependencies/GhosttyKit.Debug.metadata.env' \
    --exclude 'Dependencies/GhosttyKit.Release.metadata.env' \
    "$source_root/" \
    "$REMOTE_HOST:$remote_worktree_dir/"
}

smoke_test_requires_ghostty() {
  case "$1" in
    shortcut-trace)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

sync_local_ghostty_artifacts_to_remote() {
  local remote_worktree_dir="$1"
  local dependencies_dir="$ROOT_DIR/Dependencies"
  local candidate=""

  # The remote build links the Debug variant. Without it here, the remote
  # bootstrap links the remote checkout's shared artifacts instead.
  [[ -e "$dependencies_dir/GhosttyKit.Debug.xcframework" ]] \
    || fail "No local Dependencies/GhosttyKit.Debug.xcframework to sync to the remote worktree"

  for candidate in \
    GhosttyKit.Debug.xcframework \
    GhosttyKit.Release.xcframework \
    GhosttyKit.Debug.metadata.env \
    GhosttyKit.Release.metadata.env; do
    if [[ -e "$dependencies_dir/$candidate" ]]; then
      rsync -aL \
        -e 'ssh -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=30 -o ServerAliveCountMax=3' \
        "$dependencies_dir/$candidate" \
        "$REMOTE_HOST:$remote_worktree_dir/Dependencies/" || return 1
    fi
  done

  if [[ -f "$dependencies_dir/GhosttyKit.Debug.metadata.env" ]]; then
    log "Synced local Ghostty artifacts: $(grep '^GHOSTTY_COMMIT=' "$dependencies_dir/GhosttyKit.Debug.metadata.env" || true)"
  fi
}

remote_shell() {
  local script="$1"
  ssh -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=30 -o ServerAliveCountMax=3 "$REMOTE_HOST" /bin/bash -l -s -- <<EOF
set -euo pipefail
$script
EOF
}

run_remote_preflight() {
  local output
  if ! output="$(
    ssh -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=30 -o ServerAliveCountMax=3 "$REMOTE_HOST" /bin/bash -l -s -- \
      "$REMOTE_REPO_ROOT" \
      "$REMOTE_GUI_ROOT" <<'EOF' 2>&1
set -euo pipefail
remote_repo_root="$1"
remote_gui_root="$2"
git -C "$remote_repo_root" rev-parse --is-inside-work-tree >/dev/null
mkdir -p "$remote_gui_root/worktrees" "$remote_gui_root/runs"
test -w "$remote_gui_root/worktrees"
test -w "$remote_gui_root/runs"
EOF
  )"; then
    REMOTE_PREFLIGHT_ERROR="$output"
    return 1
  fi

  REMOTE_PREFLIGHT_ERROR=""
  return 0
}

prepare_local_artifacts() {
  LOCAL_ARTIFACTS_DIR="$ROOT_DIR/artifacts/remote-gui/$RUN_LABEL"
  toastty_validate_run_label "$RUN_LABEL" || return 1
  toastty_allocate_local_artifacts "$LOCAL_ARTIFACTS_DIR" || return 1
  write_request_env "$LOCAL_ARTIFACTS_DIR/request.env"
}

wait_for_remote_completion() {
  local remote_worktree_dir="$1"
  local remote_run_root="$2"
  local smoke_test="$3"
  local validation_command_b64="$4"
  local smoke_env_b64="$5"
  local smoke_test_arg="${smoke_test:-__TOASTTY_EMPTY__}"
  local validation_command_arg="${validation_command_b64:-__TOASTTY_EMPTY__}"
  local smoke_env_arg="${smoke_env_b64:-__TOASTTY_EMPTY__}"

  local remote_stdout="$LOCAL_ARTIFACTS_DIR/remote-stdout.log"
  local remote_stderr="$LOCAL_ARTIFACTS_DIR/remote-stderr.log"
  local ssh_exit_code=0

  emit_remote_validate_session() {
    cat <<'EOF'
set -euo pipefail
run_label="$1"
remote_run_root="$2"
remote_worktree_dir="$3"
script_path="$4"
smoke_test="$5"
validation_command_b64="$6"
smoke_env_b64="$7"
queue_timeout="$8"
if [[ "$smoke_test" == "__TOASTTY_EMPTY__" ]]; then
  smoke_test=""
fi
if [[ "$validation_command_b64" == "__TOASTTY_EMPTY__" ]]; then
  validation_command_b64=""
fi
if [[ "$smoke_env_b64" == "__TOASTTY_EMPTY__" ]]; then
  smoke_env_b64=""
fi
export TOASTTY_REMOTE_VALIDATE_RUN_LABEL="$run_label"
export TOASTTY_REMOTE_VALIDATE_REMOTE_RUN_ROOT="$remote_run_root"
export TOASTTY_REMOTE_VALIDATE_REMOTE_WORKTREE_DIR="$remote_worktree_dir"
export TOASTTY_REMOTE_VALIDATE_SMOKE_TEST="$smoke_test"
export TOASTTY_REMOTE_VALIDATE_VALIDATION_COMMAND_B64="$validation_command_b64"
export TOASTTY_REMOTE_VALIDATE_SMOKE_ENV_B64="$smoke_env_b64"
export TOASTTY_REMOTE_ADMISSION_MARKER="$remote_run_root/desktop-active"
admission_resource=desktop
if [[ -z "$smoke_test" ]]; then
  # A custom validation builds the app as compute work, then takes the
  # desktop to launch it. Smoke scripts build inside their GUI step.
  admission_resource=compute
  export TOASTTY_REMOTE_DESKTOP_AFTER_BUILD=1
fi
cd "$remote_worktree_dir"
remote_exit_code=0
# On cancel, wait for admission and its cleanup, then still write the
# completion markers below. A no-op trap is reset for child processes.
trap ':' HUP INT TERM
/usr/bin/python3 "$remote_run_root/controller/scripts/remote/admission.py" run \
  --root "$(dirname "$(dirname "$remote_run_root")")" --resource "$admission_resource" \
  --label "$run_label" --timeout "$queue_timeout" --report "$remote_run_root/admission.json" \
  --release-marker "$remote_run_root/desktop-active" \
  -- /bin/bash "$script_path" --remote-exec || remote_exit_code=$?
: >"$remote_run_root/EXECUTION_FINISHED"
if [[ ! -e "$remote_run_root/desktop-active" ]] \
  && jq -e '.state == "finished"' "$remote_run_root/admission.json" >/dev/null 2>&1; then
  : >"$remote_run_root/CLEANUP_CONFIRMED"
else
  : >"$remote_run_root/CLEANUP_FAILED"
fi
exit "$remote_exit_code"
EOF
  }

  if ssh -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=30 -o ServerAliveCountMax=3 "$REMOTE_HOST" /bin/bash -l -s -- \
      "$RUN_LABEL" \
      "$remote_run_root" \
      "$remote_worktree_dir" \
      "$remote_run_root/controller/$SCRIPT_PATH" \
      "$smoke_test_arg" \
      "$validation_command_arg" \
      "$smoke_env_arg" \
      "${TOASTTY_REMOTE_QUEUE_TIMEOUT_SECONDS:-3600}" \
      > >(tee "$remote_stdout") \
      2> >(tee "$remote_stderr" >&2) \
      < <(toastty_emit_detached_launcher emit_remote_validate_session); then
    :
  else
    ssh_exit_code=$?
  fi

  return "$ssh_exit_code"
}

copy_remote_result_to_root() {
  if [[ -f "$LOCAL_ARTIFACTS_DIR/remote/result.json" ]]; then
    cp "$LOCAL_ARTIFACTS_DIR/remote/result.json" "$LOCAL_ARTIFACTS_DIR/result.json"
    return 0
  fi

  return 1
}

run_local_mode() {
  require_command git

  [[ -n "$SMOKE_TEST" || -n "$VALIDATION_COMMAND" ]] || fail "--smoke-test or --validation-command is required"
  [[ -n "$SMOKE_TEST" && -n "$VALIDATION_COMMAND" ]] && fail "Use either --smoke-test or --validation-command, not both"

  if [[ -n "$SMOKE_TEST" ]]; then
    smoke_script_path "$SMOKE_TEST" >/dev/null || fail "Unsupported smoke test: $SMOKE_TEST"
  fi

  if [[ "$KEEP_REMOTE" == 1 ]]; then
    [[ "$RUN_HOST" != nomac ]] || fail "--keep-remote needs the Mac mini"
    RUN_HOST=mini
  fi

  local request_key="" reattach_label="" source_identity smoke_env_identity=""
  if [[ -n "$REMOTE_HOST" && "$RUN_HOST" != nomac ]] && source_identity="$(toastty_source_identity)"; then
    [[ -z "$SMOKE_TEST" ]] || smoke_env_identity="$(build_smoke_env_script "$SMOKE_TEST")"
    request_key="$(toastty_request_key validate "$ROOT_DIR" "$VALIDATION_SCOPE" "$source_identity" \
      "$(toastty_controller_identity)" "$REMOTE_REPO_ROOT" "$REMOTE_GUI_ROOT" "${TOASTTY_REMOTE_QUEUE_TIMEOUT_SECONDS:-3600}" \
      "$SMOKE_TEST" "$VALIDATION_COMMAND" "$SYNC_GHOSTTY_ARTIFACTS" "$smoke_env_identity" "$FULL_ARTIFACTS" "$KEEP_REMOTE")"
    if reattach_label="$(toastty_find_reattachable_run "$ROOT_DIR/artifacts/remote-gui" "$request_key" "$EXPLICIT_RUN_LABEL")" \
      && toastty_remote_run_reattachable "$REMOTE_GUI_ROOT/runs/$reattach_label"; then
      RUN_LABEL="$reattach_label"
      log "Reattaching to remote run $RUN_LABEL, which kept running after its earlier wrapper stopped"
    else
      reattach_label=""
    fi
  elif [[ -n "$REMOTE_HOST" && "$RUN_HOST" != nomac ]]; then
    warn "Could not identify the selected source; a rerun cannot reattach to this run"
  fi

  if [[ -n "$reattach_label" ]]; then
    LOCAL_ARTIFACTS_DIR="$ROOT_DIR/artifacts/remote-gui/$RUN_LABEL"
  else
    prepare_local_artifacts
  fi
  require_command jq
  toastty_begin_run_metadata validation macos "${SMOKE_TEST:-custom-command}"

  local started_at
  started_at="$(timestamp_utc)"

  if [[ -n "$VALIDATION_COMMAND" ]]; then
    REQUIRE_REMOTE=1
  fi

  local validation_command_b64="" smoke_env_b64=""
  if [[ -n "$VALIDATION_COMMAND" ]]; then
    validation_command_b64="$(encode_base64 "$VALIDATION_COMMAND")"
  else
    smoke_env_b64="$(encode_base64 "$(build_smoke_env_script "$SMOKE_TEST")")"
  fi

  if [[ -z "$reattach_label" && "$RUN_HOST" != mini ]]; then
    toastty_run_phase nomac
    local nomac_status=0
    toastty_run_on_nomac "$SCRIPT_PATH" "$LOCAL_ARTIFACTS_DIR/remote" Debug "$NOMAC_TIME_LIMIT_SECONDS" \
      TOASTTY_REMOTE_VALIDATE_RUN_LABEL "$RUN_LABEL" \
      TOASTTY_REMOTE_VALIDATE_SMOKE_TEST "$SMOKE_TEST" \
      TOASTTY_REMOTE_VALIDATE_VALIDATION_COMMAND_B64 "$validation_command_b64" \
      TOASTTY_REMOTE_VALIDATE_SMOKE_ENV_B64 "$smoke_env_b64" || nomac_status=$?
    if [[ "$nomac_status" != 75 ]]; then
      copy_remote_result_to_root
      if [[ "$nomac_status" != 0 && -n "$VALIDATION_COMMAND" ]]; then
        warn "If this check needs a signed-in Claude or Codex, Tailscale or a paired phone, run it with --host mini"
      fi
      return "$nomac_status"
    fi
    warn "NoMac gave no result: $TOASTTY_FALLBACK_REASON"
    if [[ "$RUN_HOST" == nomac ]]; then
      write_result_json "$LOCAL_ARTIFACTS_DIR/result.json" nomac nomac setup_error "$SMOKE_TEST" "$started_at" "$(timestamp_utc)" "" "" \
        "NoMac gave no result: $TOASTTY_FALLBACK_REASON"
      return 1
    fi
    log "Using the Mac mini"
    toastty_run_phase setup
  fi

  local fallback_reason=""
  if [[ -z "$REMOTE_HOST" ]]; then
    fallback_reason="TOASTTY_REMOTE_GUI_HOST is not set"
  elif ! command -v ssh >/dev/null 2>&1; then
    fallback_reason="ssh is not installed locally"
  elif ! command -v rsync >/dev/null 2>&1; then
    fallback_reason="rsync is not installed locally"
  elif ! run_remote_preflight; then
    fallback_reason="$REMOTE_PREFLIGHT_ERROR"
  fi

  if [[ -n "$fallback_reason" ]]; then
    warn "Remote preflight failed: $fallback_reason"
    if [[ "$REQUIRE_REMOTE" == "1" || -n "$VALIDATION_COMMAND" ]]; then
      local ended_at
      ended_at="$(timestamp_utc)"
      write_result_json \
        "$LOCAL_ARTIFACTS_DIR/result.json" \
        "remote" \
        "remote" \
        "setup_error" \
        "$SMOKE_TEST" \
        "$started_at" \
        "$ended_at" \
        "" \
        "$fallback_reason" \
        "Remote validation preflight failed"
      return 1
    fi

    toastty_run_phase buildAndSmoke
  fi

  require_command ssh
  require_command rsync

  local remote_worktree_dir="$REMOTE_GUI_ROOT/worktrees/$RUN_LABEL"
  local remote_run_root="$REMOTE_GUI_ROOT/runs/$RUN_LABEL"

  TOASTTY_METADATA_REMOTE_RUN_ROOT="$remote_run_root"
  TOASTTY_METADATA_REMOTE_WORKTREE="$remote_worktree_dir"
  local remote_validation_exit_code=0
  if [[ -n "$reattach_label" ]]; then
    TOASTTY_METADATA_REMOTE_ALLOCATED=true
    toastty_write_attach_record "$LOCAL_ARTIFACTS_DIR" "$request_key"
    toastty_run_phase buildAndValidation
    toastty_detached_run_notice "$RUN_LABEL"
    if toastty_remote_detached follow "$remote_run_root" \
        > >(tee "$LOCAL_ARTIFACTS_DIR/remote-stdout.log") \
        2> >(tee "$LOCAL_ARTIFACTS_DIR/remote-stderr.log" >&2); then
      :
    else
      remote_validation_exit_code=$?
      warn "Remote validation failed"
    fi
  else
  log "Preparing remote worktree on $REMOTE_HOST"
  remote_shell "
REMOTE_REPO_ROOT=$(escape_sh "$REMOTE_REPO_ROOT")
REMOTE_WORKTREE_DIR=$(escape_sh "$remote_worktree_dir")
REMOTE_RUN_ROOT=$(escape_sh "$remote_run_root")
$(declare -f toastty_mkdir_exclusive toastty_allocate_remote_run)
toastty_allocate_remote_run \"\$REMOTE_REPO_ROOT\" \"\$REMOTE_WORKTREE_DIR\" \"\$REMOTE_RUN_ROOT\"
$(toastty_emit_cache_policy)
"
  TOASTTY_METADATA_REMOTE_ALLOCATED=true

  local sync_source_root="$ROOT_DIR"
  local export_root=""
  case "$VALIDATION_SCOPE" in
    working-tree)
      ;;
    head)
      export_root="$(export_ref_tree "$TOASTTY_SOURCE_COMMIT")"
      sync_source_root="$export_root"
      ;;
    ref)
      [[ -n "$REF_SPEC" ]] || fail "--ref is required when --scope ref is used"
      export_root="$(export_ref_tree "$TOASTTY_SOURCE_COMMIT")"
      sync_source_root="$export_root"
      ;;
    *)
      fail "Unsupported validation scope: $VALIDATION_SCOPE"
      ;;
  esac

  log "Syncing local files to remote worktree"
  if ! sync_worktree_to_remote "$sync_source_root" "$remote_worktree_dir"; then
    if [[ -n "$export_root" && -d "$export_root" ]]; then
      rm -rf "$export_root"
    fi
    fail "Failed syncing local files to remote worktree"
  fi
  if [[ -n "$export_root" && -d "$export_root" ]]; then
    rm -rf "$export_root"
  fi

  toastty_stage_remote_controller "$remote_run_root"

  if [[ "$SYNC_GHOSTTY_ARTIFACTS" == "1" ]] || { [[ -n "$SMOKE_TEST" ]] && smoke_test_requires_ghostty "$SMOKE_TEST"; }; then
    log "Syncing local Ghostty artifacts to remote worktree"
    sync_local_ghostty_artifacts_to_remote "$remote_worktree_dir"
  fi

  toastty_run_phase buildAndValidation
  log "Running remote validation"
  if [[ -n "$request_key" ]]; then
    toastty_write_attach_record "$LOCAL_ARTIFACTS_DIR" "$request_key"
    toastty_detached_run_notice "$RUN_LABEL"
  fi
  if wait_for_remote_completion "$remote_worktree_dir" "$remote_run_root" "$SMOKE_TEST" "$validation_command_b64" "$smoke_env_b64"; then
    :
  else
    remote_validation_exit_code=$?
    warn "Remote validation failed"
  fi
  fi
  if [[ "$remote_validation_exit_code" != 0 && -n "$request_key" ]] && toastty_remote_run_continues "$remote_run_root"; then
    warn "Lost the connection to remote run $RUN_LABEL; it keeps running. Run the same command again to reattach."
    return "$remote_validation_exit_code"
  fi
  if [[ "$remote_validation_exit_code" != 0 && -n "$request_key" ]] && toastty_remote_run_removed "$remote_run_root"; then
    write_result_json "$LOCAL_ARTIFACTS_DIR/result.json" remote remote fail "$SMOKE_TEST" "$started_at" "$(timestamp_utc)" "$remote_run_root" "" \
      "The remote run was cancelled before it started; its remote folders were removed"
    return "$remote_validation_exit_code"
  fi

  toastty_run_phase artifactCopy
  local copy_succeeded=1
  log "Copying remote artifacts back"
  mkdir -p "$LOCAL_ARTIFACTS_DIR/remote"
  if ! toastty_copy_run_artifacts "$REMOTE_HOST:$remote_run_root" "$LOCAL_ARTIFACTS_DIR/remote" "$FULL_ARTIFACTS"; then
    remote_validation_exit_code=1
    copy_succeeded=0
    warn "Failed copying remote artifacts back"
  elif toastty_collect_queued_cancel "$remote_run_root" "$LOCAL_ARTIFACTS_DIR/remote"; then
    write_result_json "$LOCAL_ARTIFACTS_DIR/result.json" remote remote fail "$SMOKE_TEST" "$started_at" "$(timestamp_utc)" "$remote_run_root" "" \
      "$TOASTTY_CANCEL_SUMMARY"
    return 1
  fi

  local result_confirmed=0
  if copy_remote_result_to_root \
    && jq -es 'length == 1 and (.[0] | .schemaVersion == 1 and (.status == "pass" or .status == "fail" or .status == "setup_error"))' "$LOCAL_ARTIFACTS_DIR/result.json" >/dev/null 2>&1; then
    result_confirmed=1
  else
    if [[ -f "$LOCAL_ARTIFACTS_DIR/result.json" ]]; then
      mv "$LOCAL_ARTIFACTS_DIR/result.json" "$LOCAL_ARTIFACTS_DIR/result.remote.json"
    fi
    write_result_json "$LOCAL_ARTIFACTS_DIR/result.json" remote remote fail "$SMOKE_TEST" "$started_at" "$(timestamp_utc)" "$remote_run_root" "" "Remote result.json was missing or invalid; any original retained as result.remote.json"
    remote_validation_exit_code=1
  fi

  if [[ "$copy_succeeded" != 1 || ! -f "$LOCAL_ARTIFACTS_DIR/remote/EXECUTION_FINISHED" ]]; then
    remote_validation_exit_code=1
    toastty_record_infrastructure_failure "$LOCAL_ARTIFACTS_DIR/result.json" "Remote evidence copy or execution completion was not confirmed; remote run retained"
  fi
  local cleanup_confirmed=0
  if [[ -f "$LOCAL_ARTIFACTS_DIR/remote/CLEANUP_CONFIRMED" \
    && ! -e "$LOCAL_ARTIFACTS_DIR/remote/CLEANUP_FAILED" \
    && ! -e "$LOCAL_ARTIFACTS_DIR/remote/desktop-active" ]] \
    && jq -e '.state == "finished"' "$LOCAL_ARTIFACTS_DIR/remote/admission.json" >/dev/null 2>&1; then
    cleanup_confirmed=1
  else
    remote_validation_exit_code=1
    toastty_record_infrastructure_failure "$LOCAL_ARTIFACTS_DIR/result.json" "Remote GUI cleanup or admission release was not confirmed; remote run retained"
  fi
  if ! jq -e '.status == "pass"' "$LOCAL_ARTIFACTS_DIR/result.json" >/dev/null; then
    remote_validation_exit_code=1
  fi

  toastty_run_phase cleanup
  if [[ "$KEEP_REMOTE" != "1" && "$copy_succeeded" == "1" && "$result_confirmed" == 1 && "$cleanup_confirmed" == 1 && -f "$LOCAL_ARTIFACTS_DIR/remote/EXECUTION_FINISHED" ]]; then
    log "Cleaning up remote worktree"
    if toastty_finish_remote_run "$remote_run_root" "$LOCAL_ARTIFACTS_DIR/remote" "$REMOTE_REPO_ROOT"; then
      TOASTTY_METADATA_REMOTE_REMOVED=true
    else
      local removal_status=$?
      warn "Remote directory cleanup failed; inspect retained paths: $remote_run_root"
      # 255 is an SSH failure: the run may be gone and its label reused.
      [[ "$removal_status" == 255 ]] || toastty_remove_remote_run_caches "$remote_run_root" "$LOCAL_ARTIFACTS_DIR/remote" || true
      remote_validation_exit_code=1
      toastty_record_infrastructure_failure "$LOCAL_ARTIFACTS_DIR/result.json" "Remote directory cleanup failed; inspect retained paths" fail
    fi
  else
    warn "Retaining remote evidence: $remote_run_root"
    if [[ "$KEEP_REMOTE" != "1" && "$copy_succeeded" == "1" ]] \
      && [[ -e "$LOCAL_ARTIFACTS_DIR/remote/EXECUTION_FINISHED" || -e "$LOCAL_ARTIFACTS_DIR/remote/detached-exit.json" ]]; then
      toastty_remove_remote_run_caches "$remote_run_root" "$LOCAL_ARTIFACTS_DIR/remote" || true
    fi
  fi

  if [[ "$remote_validation_exit_code" != "0" ]]; then
    return "$remote_validation_exit_code"
  fi
}

run_remote_smoke_mode() {
  local run_label="$1"
  local remote_run_root="$2"
  local remote_worktree_dir="$3"
  local smoke_test="$4"

  local script_relative_path
  script_relative_path="$(smoke_script_path "$smoke_test")" || fail "Unsupported smoke test: $smoke_test"

  local started_at
  started_at="$(timestamp_utc)"
  local run_root="$remote_run_root/run"
  local stdout_log="$remote_run_root/validation-stdout.log"
  local stderr_log="$remote_run_root/validation-stderr.log"
  local run_id
  run_id="$(smoke_run_id "$smoke_test" "$run_label")"
  local script_exit_code=0
  local status="pass"
  local failure_summary=""
  local smoke_env_b64="${TOASTTY_REMOTE_VALIDATE_SMOKE_ENV_B64:-}"
  local smoke_env_script=""

  if [[ -n "$smoke_env_b64" ]]; then
    smoke_env_script="$(decode_base64 "$smoke_env_b64")"
  fi

  mkdir -p "$remote_run_root"

  if (
    cd "$remote_worktree_dir"
    if [[ -n "$smoke_env_script" ]]; then
      eval "$smoke_env_script"
    fi
    RUN_ID="$run_id" \
    DEV_RUN_ROOT="$run_root" \
    TUIST_TOASTTY_DISABLE_PUSH=1 \
    /bin/bash "$script_relative_path"
  ) >"$stdout_log" 2>"$stderr_log"; then
    :
  else
    script_exit_code=$?
    if [[ "$script_exit_code" == "$SETUP_ERROR_EXIT_CODE" ]]; then
      status="setup_error"
      failure_summary="${smoke_test} failed setup checks"
    else
      status="fail"
      failure_summary="${smoke_test} exited with status ${script_exit_code}"
    fi
  fi

  local ended_at
  ended_at="$(timestamp_utc)"
  write_result_json \
    "$remote_run_root/result.json" \
    "remote" \
    "remote" \
    "$status" \
    "$smoke_test" \
    "$started_at" \
    "$ended_at" \
    "$remote_run_root" \
    "" \
    "$failure_summary"

  return "$script_exit_code"
}

run_remote_custom_mode() {
  require_command xcodebuild
  require_command jq
  require_command peekaboo

  local run_label="${TOASTTY_REMOTE_VALIDATE_RUN_LABEL:?TOASTTY_REMOTE_VALIDATE_RUN_LABEL is required}"
  local runtime_label
  runtime_label="$(toastty_sanitize_runtime_label "$run_label")"
  local remote_run_root="${TOASTTY_REMOTE_VALIDATE_REMOTE_RUN_ROOT:?TOASTTY_REMOTE_VALIDATE_REMOTE_RUN_ROOT is required}"
  local validation_command_b64="${TOASTTY_REMOTE_VALIDATE_VALIDATION_COMMAND_B64:-}"
  local validation_command
  if [[ -n "$validation_command_b64" ]]; then
    validation_command="$(decode_base64 "$validation_command_b64")"
  else
    fail "validation command is required for custom remote mode"
  fi

  local started_at
  started_at="$(timestamp_utc)"
  local derived_path="$remote_run_root/Derived"
  local artifacts_dir="$remote_run_root/artifacts"
  local runtime_home="$remote_run_root/runtime-home"
  local socket_token
  socket_token="$(printf '%s' "$run_label" | shasum | cut -c 1-12)"
  local socket_path="${TMPDIR:-/tmp}/tt-v-${socket_token}.sock"
  local arch="${ARCH:-arm64}"
  local app_binary="$derived_path/Build/Products/Debug/Toastty.app/Contents/MacOS/Toastty"
  local instance_json="$runtime_home/instance.json"
  local app_pid=""
  local exit_code=0
  local status="pass"
  local failure_summary=""

  mkdir -p "$artifacts_dir" "$runtime_home" "$(dirname "$socket_path")"
  rm -f "$socket_path"

  REMOTE_CUSTOM_CLEANUP_SOCKET_PATH="$socket_path"
  REMOTE_CUSTOM_CLEANUP_APP_PID=""
  trap cleanup_remote_validation_mode EXIT

  TUIST_TOASTTY_DISABLE_PUSH=1 ./scripts/dev/bootstrap-worktree.sh >/dev/null

  if ! xcodebuild \
    -workspace toastty.xcworkspace \
    -scheme ToasttyApp \
    -configuration Debug \
    -jobs 4 \
    -destination "platform=macOS,arch=${arch}" \
    -derivedDataPath "$derived_path" \
    build >"$remote_run_root/build.log" 2>&1; then
    tail -n 40 "$remote_run_root/build.log" >&2
    write_result_json "$remote_run_root/result.json" remote remote fail "" "$started_at" "$(timestamp_utc)" \
      "$remote_run_root" "" "The app build failed; see build.log"
    return 1
  fi

  if [[ "${TOASTTY_REMOTE_DESKTOP_AFTER_BUILD:-0}" == 1 ]]; then
    /usr/bin/python3 "$remote_run_root/controller/scripts/remote/admission.py" acquire-desktop \
      --root "${TOASTTY_ADMISSION_ROOT:?}"
  fi
  : >"$TOASTTY_REMOTE_ADMISSION_MARKER"

  # A new runtime home is a first launch, at which Toastty asks whether to
  # start the coordinator, in a sheet over the window. A validation command
  # that is about the question starts its own app.
  TOASTTY_RUNTIME_HOME="$runtime_home" \
  TOASTTY_USER_SKILLS_ROOT="$runtime_home/skills" \
  TOASTTY_RUNTIME_LABEL="$runtime_label" \
  TOASTTY_SOCKET_PATH="$socket_path" \
  TOASTTY_DERIVED_PATH="$derived_path" \
  "$app_binary" -toastty.coordinator.startOfferAnswered YES >"$artifacts_dir/app.log" 2>&1 &
  app_pid=$!
  # Keep the display awake for the app's lifetime; see test.sh for why
  # AppKit animations wedge the process when the display is asleep.
  caffeinate -disu -t 3600 >/dev/null 2>&1 &
  REMOTE_CUSTOM_CLEANUP_CAFFEINATE_PID=$!
  REMOTE_CUSTOM_CLEANUP_APP_PID="$app_pid"

  for _ in $(seq 1 200); do
    if [[ -f "$instance_json" ]]; then
      break
    fi
    if ! kill -0 "$app_pid" >/dev/null 2>&1; then
      break
    fi
    sleep 0.1
  done

  if [[ ! -f "$instance_json" ]]; then
    exit_code=1
    status="fail"
    failure_summary="Remote instance.json was not written: $instance_json"
  else
    local recorded_pid=""
    if ! recorded_pid="$(jq -r '.pid // empty' "$instance_json" 2>/dev/null)"; then
      exit_code=1
      status="fail"
      failure_summary="Remote instance.json did not contain valid JSON"
    elif ! remote_custom_pid_is_safe "$recorded_pid"; then
      exit_code=1
      status="fail"
      failure_summary="Remote instance.json contained an invalid pid"
    elif [[ "$recorded_pid" != "$app_pid" ]]; then
      exit_code=1
      status="fail"
      failure_summary="Remote instance pid did not match the launched Toastty process"
    elif ! kill -0 "$app_pid" >/dev/null 2>&1; then
      exit_code=1
      status="fail"
      failure_summary="Remote Toastty process is not running"
    elif ! toastty_assert_run_owned_instance "$instance_json" "$run_label" "$runtime_home" "$socket_path" 0; then
      exit_code=1
      status="fail"
      failure_summary="Remote Toastty instance did not match run-owned runtime"
    fi
  fi

  if [[ "$exit_code" == "0" ]]; then
    export TOASTTY_PID="$app_pid"
    export TOASTTY_INSTANCE_JSON="$instance_json"
    export TOASTTY_RUNTIME_HOME="$runtime_home"
    export TOASTTY_ARTIFACTS_DIR="$artifacts_dir"
    export TOASTTY_SOCKET_PATH="$socket_path"
    export TOASTTY_DERIVED_PATH="$derived_path"
    export TOASTTY_APP_BUNDLE="$derived_path/Build/Products/Debug/Toastty.app"

    printf '%s\n' "$validation_command" >"$artifacts_dir/validation-command.sh"

    if /bin/bash -lc "set -euo pipefail; $validation_command" \
      >"$remote_run_root/validation-stdout.log" \
      2>"$remote_run_root/validation-stderr.log"; then
      :
    else
      exit_code=$?
      status="fail"
      failure_summary="Custom validation command exited with status ${exit_code}"
    fi
  fi

  local ended_at
  ended_at="$(timestamp_utc)"
  write_result_json \
    "$remote_run_root/result.json" \
    "remote" \
    "remote" \
    "$status" \
    "" \
    "$started_at" \
    "$ended_at" \
    "$remote_run_root" \
    "" \
    "$failure_summary"

  return "$exit_code"
}

cleanup_remote_validation_mode() {
  local cleanup_exit_code=$?
  cleanup_remote_custom_mode || cleanup_exit_code=1
  local root="${TOASTTY_REMOTE_VALIDATE_REMOTE_RUN_ROOT:?}"
  if ! toastty_wait_run_paths_idle "$root/Derived" "$root/runtime-home" 15 \
    || ! toastty_wait_run_paths_idle "$root/run/Derived" "$root/run/runtime-home" 15; then
    warn "Owned process cleanup is unconfirmed; retaining desktop reservation"
    cleanup_exit_code=1
  else
    rm -f "$TOASTTY_REMOTE_ADMISSION_MARKER"
  fi
  exit "$cleanup_exit_code"
}

run_remote_mode() {
  local run_label="${TOASTTY_REMOTE_VALIDATE_RUN_LABEL:?TOASTTY_REMOTE_VALIDATE_RUN_LABEL is required}"
  local remote_run_root="${TOASTTY_REMOTE_VALIDATE_REMOTE_RUN_ROOT:?TOASTTY_REMOTE_VALIDATE_REMOTE_RUN_ROOT is required}"
  local remote_worktree_dir="${TOASTTY_REMOTE_VALIDATE_REMOTE_WORKTREE_DIR:?TOASTTY_REMOTE_VALIDATE_REMOTE_WORKTREE_DIR is required}"
  local smoke_test="${TOASTTY_REMOTE_VALIDATE_SMOKE_TEST:-}"
  # A custom validation creates the marker when it takes the desktop.
  [[ "${TOASTTY_REMOTE_DESKTOP_AFTER_BUILD:-0}" == 1 ]] || : >"$TOASTTY_REMOTE_ADMISSION_MARKER"
  trap cleanup_remote_validation_mode EXIT

  if [[ -n "$smoke_test" ]]; then
    run_remote_smoke_mode "$run_label" "$remote_run_root" "$remote_worktree_dir" "$smoke_test"
    return
  fi

  run_remote_custom_mode
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --smoke-test)
      [[ $# -ge 2 ]] || fail "--smoke-test requires a value"
      SMOKE_TEST="$2"
      shift 2
      ;;
    --scope)
      [[ $# -ge 2 ]] || fail "--scope requires a value"
      VALIDATION_SCOPE="$2"
      shift 2
      ;;
    --ref)
      [[ $# -ge 2 ]] || fail "--ref requires a value"
      REF_SPEC="$2"
      shift 2
      ;;
    --run-label)
      [[ $# -ge 2 ]] || fail "--run-label requires a value"
      RUN_LABEL="$2"
      EXPLICIT_RUN_LABEL="$2"
      shift 2
      ;;
    --require-remote)
      REQUIRE_REMOTE=1
      shift
      ;;
    --host)
      [[ $# -ge 2 ]] || fail "--host requires a value"
      case "$2" in
        auto|nomac|mini) RUN_HOST="$2" ;;
        *) fail "--host must be auto, nomac or mini" ;;
      esac
      shift 2
      ;;
    --full-artifacts)
      FULL_ARTIFACTS=1
      shift
      ;;
    --keep-remote)
      KEEP_REMOTE=1
      shift
      ;;
    --sync-ghostty-artifacts)
      SYNC_GHOSTTY_ARTIFACTS=1
      shift
      ;;
    --validation-command)
      [[ $# -ge 2 ]] || fail "--validation-command requires a value"
      VALIDATION_COMMAND="$2"
      shift 2
      ;;
    --remote-exec)
      REMOTE_EXEC=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      fail "Unknown argument: $1"
      ;;
  esac
done

if [[ "$REMOTE_EXEC" == "1" ]]; then
  run_remote_mode
else
  run_local_mode
fi
