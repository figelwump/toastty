#!/usr/bin/env bash

toastty_sanitize_runtime_label() {
  local raw="${1:-}"
  local label
  label="$(printf '%s' "$raw" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -E 's/[^[:alnum:]]+/-/g; s/-+/-/g; s/^-+//; s/-+$//' \
    | cut -c 1-80 \
    | sed -E 's/^-+//; s/-+$//')"
  if [[ -z "$label" ]]; then
    label="run"
  fi
  printf '%s' "$label"
}

toastty_canonical_path() {
  local input_path="$1"
  if [[ -d "$input_path" ]]; then
    (cd "$input_path" && pwd -P)
    return
  fi

  local directory
  local basename
  directory="$(dirname "$input_path")"
  basename="$(basename "$input_path")"
  if [[ -d "$directory" ]]; then
    (cd "$directory" && printf '%s/%s\n' "$(pwd -P)" "$basename")
    return
  fi

  printf '%s\n' "$input_path"
}

# Toastty finds Ghostty's shell-integration resources only in an installed
# Ghostty.app or a system share directory. A machine that only built GhosttyKit
# from a checkout has neither, so terminals fall back to a 30 second cwd poll
# and cwd assertions time out. Point the app at the checkout recorded by
# install-local-xcframework.sh when the caller has not chosen a directory.
toastty_export_local_ghostty_resources_dir() {
  local root_dir="$1"
  local metadata_path source_repo resources_dir

  if [[ -n "${GHOSTTY_RESOURCES_DIR:-}" ]]; then
    return 0
  fi

  for metadata_path in \
    "$root_dir/Dependencies/GhosttyKit.Debug.metadata.env" \
    "$root_dir/Dependencies/GhosttyKit.Release.metadata.env"; do
    [[ -f "$metadata_path" ]] || continue
    source_repo="$(
      # shellcheck disable=SC1090
      source "$metadata_path" >/dev/null 2>&1 && printf '%s' "${GHOSTTY_SOURCE_REPO:-}"
    )" || continue
    [[ -n "$source_repo" ]] || continue
    resources_dir="$source_repo/zig-out/share/ghostty"
    if [[ -f "$resources_dir/shell-integration/zsh/ghostty-integration" ]]; then
      export GHOSTTY_RESOURCES_DIR="$resources_dir"
      return 0
    fi
  done
}

toastty_assert_run_owned_instance() {
  local instance_json="$1"
  local run_id="$2"
  local runtime_home="$3"
  local socket_path="${4:-}"
  local require_run_id="${5:-0}"

  if ! command -v jq >/dev/null 2>&1; then
    echo "error: jq is required to verify Toastty runtime ownership" >&2
    return 1
  fi
  if [[ ! -f "$instance_json" ]]; then
    echo "error: instance manifest not found: $instance_json" >&2
    return 1
  fi

  local expected_label
  local actual_label
  expected_label="$(toastty_sanitize_runtime_label "$run_id")"
  actual_label="$(jq -r '.runtimeLabel // empty' "$instance_json")"
  if [[ "$actual_label" != "$expected_label" ]]; then
    echo "error: refusing to target Toastty runtime without run-owned label" >&2
    echo "  expected runtimeLabel: $expected_label" >&2
    echo "  actual runtimeLabel:   ${actual_label:-<empty>}" >&2
    echo "  manifest:              $instance_json" >&2
    return 1
  fi

  local expected_runtime_home
  local actual_runtime_home
  expected_runtime_home="$(toastty_canonical_path "$runtime_home")"
  actual_runtime_home="$(jq -r '.runtimeHomePath // empty' "$instance_json")"
  if [[ -n "$actual_runtime_home" ]]; then
    actual_runtime_home="$(toastty_canonical_path "$actual_runtime_home")"
  fi
  if [[ "$actual_runtime_home" != "$expected_runtime_home" ]]; then
    echo "error: refusing to target Toastty runtime from a different runtime home" >&2
    echo "  expected runtimeHomePath: $expected_runtime_home" >&2
    echo "  actual runtimeHomePath:   ${actual_runtime_home:-<empty>}" >&2
    echo "  manifest:                 $instance_json" >&2
    return 1
  fi

  if [[ -n "$socket_path" ]]; then
    local expected_socket_path
    local actual_socket_path
    expected_socket_path="$(toastty_canonical_path "$socket_path")"
    actual_socket_path="$(jq -r '.socketPath // empty' "$instance_json")"
    if [[ -n "$actual_socket_path" ]]; then
      actual_socket_path="$(toastty_canonical_path "$actual_socket_path")"
    fi
    if [[ "$actual_socket_path" != "$expected_socket_path" ]]; then
      echo "error: refusing to target Toastty runtime with a different socket" >&2
      echo "  expected socketPath: $expected_socket_path" >&2
      echo "  actual socketPath:   ${actual_socket_path:-<empty>}" >&2
      echo "  manifest:            $instance_json" >&2
      return 1
    fi
  fi

  if [[ "$require_run_id" == "1" ]]; then
    local actual_run_id
    actual_run_id="$(jq -r '.runID // empty' "$instance_json")"
    if [[ "$actual_run_id" != "$run_id" ]]; then
      echo "error: refusing to target Toastty automation runtime with a different run id" >&2
      echo "  expected runID: $run_id" >&2
      echo "  actual runID:   ${actual_run_id:-<empty>}" >&2
      echo "  manifest:       $instance_json" >&2
      return 1
    fi
  fi

  local pid
  pid="$(jq -r '.pid // empty' "$instance_json")"
  if [[ "$pid" =~ ^[0-9]+$ ]] && ! kill -0 "$pid" >/dev/null 2>&1; then
    echo "error: refusing to target stale Toastty runtime manifest; pid is not live: $pid" >&2
    echo "  manifest: $instance_json" >&2
    return 1
  fi
}
