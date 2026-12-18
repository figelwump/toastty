#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
source "$ROOT_DIR/scripts/remote/run-support.sh"

usage() {
  cat <<'EOF'
Usage: sv exec -- scripts/remote/ghostty-run.sh <job.sh> <new-evidence-dir> [job arguments...]

Run a standalone Ghostty job on the configured Mac mini. The script runs
from a newly owned run folder. Prepare the checkout in ./source, write
evidence alongside it, and use the runner's Zig cache environment.
The runner verifies the evidence copy before pruning the two Zig caches.
Set TOASTTY_GHOSTTY_RESOURCE=desktop for jobs that need the shared desktop.
EOF
}

if [[ "${1:-}" == -h || "${1:-}" == --help ]]; then
  usage
  exit 0
fi
if [[ $# -lt 2 || ! -f "$1" ]]; then
  usage >&2
  exit 64
fi

job="$1"
evidence="$2"
shift 2
[[ "$job" == /* ]] || job="$PWD/$job"
[[ "$evidence" == /* ]] || evidence="$PWD/$evidence"
REMOTE_HOST="${TOASTTY_REMOTE_GUI_HOST:?use sv exec to select the Mac mini}"
remote_repo="${TOASTTY_REMOTE_GUI_REPO_ROOT:-$ROOT_DIR}"
gui_root="${TOASTTY_REMOTE_GUI_ROOT:-$(dirname "$remote_repo")/toastty-remote-gui}"
resource="${TOASTTY_GHOSTTY_RESOURCE:-compute}"
if [[ "$gui_root" != /* || ( "$resource" != compute && "$resource" != desktop ) ]]; then
  printf 'error: expected an absolute validation root and compute or desktop resource\n' >&2
  exit 64
fi

toastty_allocate_local_artifacts "$evidence"
run_label="$(toastty_default_run_label ghostty)"
ssh_options=(-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=30 -o ServerAliveCountMax=3)

# Send the helper from this checkout. The Mini's shared checkout can be older.
remote_run="$({
  printf 'set -euo pipefail\numask 077\ncd %q\n' "$gui_root"
  cat <<'EOF'
parent="$(dirname "$(pwd -P)")/ghostty-verification"
mkdir -p "$parent"
[[ -O "$parent" && ! -L "$parent" ]]
EOF
  printf 'REMOTE_RUN_ROOT="$parent/"%q\n' "$run_label"
  declare -f toastty_mkdir_exclusive
  printf 'toastty_mkdir_exclusive "$REMOTE_RUN_ROOT"\n'
  toastty_emit_run_ownership 0
  printf "cat >\"\$REMOTE_RUN_ROOT/admission.py\" <<'TOASTTY_ADMISSION'\n"
  cat "$ROOT_DIR/scripts/remote/admission.py"
  printf 'TOASTTY_ADMISSION\nprintf "%%s\\n" "$REMOTE_RUN_ROOT"\n'
} | ssh -T "${ssh_options[@]}" "$REMOTE_HOST" /bin/bash -s)"
printf 'Ghostty run on the Mac mini: %s\n' "$remote_run"
# macOS openrsync leaves remote path quoting to the remote shell.
remote_rsync="cd $(printf '%q' "$remote_run") && exec rsync"
rsync -a -e "ssh ${ssh_options[*]}" --rsync-path="$remote_rsync" -- "$job" "$REMOTE_HOST:./job.sh"

transport_status=0
{
  printf 'set -euo pipefail\ncd %q\n' "$remote_run"
  printf 'export ZIG_LOCAL_CACHE_DIR="$PWD/source/.zig-cache" ZIG_GLOBAL_CACHE_DIR="$PWD/zig-global-cache"\n'
  printf '/usr/bin/python3 -I admission.py run --root %q --label %q --resource %q --timeout %q ' \
    "$gui_root" "$run_label" "$resource" "${TOASTTY_REMOTE_QUEUE_TIMEOUT_SECONDS:-3600}"
  printf -- '--runtime-timeout %q ' "${TOASTTY_REMOTE_TEST_TIMEOUT_SECONDS:-3600}"
  # Keep job output on disk even if SSH closes while admission stops the job.
  printf -- '--report "$PWD/admission.json" -- /bin/bash -c %q ghostty-job ' \
    'exec /bin/bash ./job.sh "$@" >job.log 2>&1'
  for argument in "$@"; do
    printf '%q ' "$argument"
  done
  # The admitted job's exit code belongs in the receipt, separate from SSH.
  printf '|| test -f admission.json\n'
} | ssh -T "${ssh_options[@]}" "$REMOTE_HOST" /bin/bash -s || transport_status=$?

if [[ "$transport_status" != 0 ]]; then
  printf 'error: the SSH command did not confirm completion for %s\n' "$remote_run" >&2
  exit "$transport_status"
fi

if ! toastty_copy_run_artifacts "$REMOTE_HOST:." "$evidence" 1 \
    --rsync-path="$remote_rsync" --exclude '/source/' --exclude '/zig-global-cache/'; then
  printf 'error: could not verify the evidence copy for %s\n' "$remote_run" >&2
  exit 1
fi

if ! status="$(jq -er 'select(.state == "finished") | .exitCode |
    select(type == "number" and . == floor and . >= 0 and . <= 255)' "$evidence/admission.json")"; then
  printf 'error: the copied admission receipt does not confirm completion for %s\n' "$remote_run" >&2
  exit 1
fi

if ! toastty_finish_remote_run "$remote_run" "$evidence"; then
  printf 'error: Ghostty cache cleanup was not confirmed for %s\n' "$remote_run" >&2
  [[ "$status" != 0 ]] || status=1
fi
if [[ -f "$evidence/job.log" ]]; then
  cat "$evidence/job.log" || true
fi
exit "$status"
