#!/usr/bin/env bash
set -euo pipefail
# Stops one detached remote run on purpose. The run's own cleanup still runs.
# A started run keeps its remote evidence. Collect a verified copy even
# when the original follower is gone. Never sweep both namespaces by label.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
source "$ROOT_DIR/scripts/remote/run-support.sh"
[[ $# -eq 1 && "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] || { echo 'usage: scripts/remote/cancel.sh <run-label>' >&2; exit 64; }
[[ -n "${TOASTTY_REMOTE_GUI_HOST:-}" ]] || { echo 'error: TOASTTY_REMOTE_GUI_HOST is required; use sv exec' >&2; exit 78; }
remote_repo="${TOASTTY_REMOTE_GUI_REPO_ROOT:-$ROOT_DIR}"
remote_root="${TOASTTY_REMOTE_GUI_ROOT:-$(dirname "$remote_repo")/toastty-remote-gui}"
ssh_options=(-T -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=30 -o ServerAliveCountMax=3)
REMOTE_HOST="$TOASTTY_REMOTE_GUI_HOST"
printf -v remote_command '%q ' /usr/bin/python3 - cancel --collect --root "$remote_root" --label "$1"
target="$(ssh "${ssh_options[@]}" "$REMOTE_HOST" "$remote_command" <"$ROOT_DIR/scripts/remote/admission.py")"
[[ -n "$target" ]] || exit 0
parent="$(jq -er '.parent' <<<"$target")"
token="$(jq -er '.runID' <<<"$target")"
full="$(jq -er '.full | if . == true then 1 elif . == false then 0 else error("invalid copy policy") end' <<<"$target")"
[[ "$parent" == runs || "$parent" == test-runs ]] && [[ "$token" =~ ^[a-f0-9]{32}$ ]] || exit 1
run="$remote_root/$parent/$1"
mkdir -p "$ROOT_DIR/artifacts/remote-cancel"
copy="$(mktemp -d "$ROOT_DIR/artifacts/remote-cancel/$1.XXXXXXXX")"
echo "[cancel] collecting evidence in $copy"
toastty_copy_run_artifacts "$REMOTE_HOST:$run" "$copy" "$full"
jq -e --arg token "$token" '.runID == $token' "$copy/run-cleanup.json" >/dev/null
if [[ -f "$copy/admission.json" ]] && jq -e '.state == "finished" and (has("startedAt") | not)' "$copy/admission.json" >/dev/null; then
  toastty_finish_remote_run "$run" "$copy" "$remote_repo"
  echo "[cancel] $1 never started; removed its remote folders"
else
  echo "[cancel] $1 had started; its evidence stays: $run"
  toastty_finish_remote_run "$run" "$copy"
  echo "[cancel] removed the build caches of $1"
fi
