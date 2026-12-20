#!/usr/bin/env bash
# Run the Linux test suites (shared Tests/ mirrors + linux/Tests) with an
# isolated home, XDG directories, and TMPDIR.
#
# Usage: scripts/linux/test.sh [--shared-only|--app-logic] [FILTER] [-- extra swift test args]
#
#   --shared-only  test only the shared-core subset of linux/Package.swift
#                  (CoreStateTests, ToasttyCLITests, CodexReconciliationTests)
#   --app-logic    shared-core plus the app-logic block (adds ToasttyAppLogicTests);
#                  builds without the GTK targets
#   FILTER   optional `swift test --filter` pattern, e.g. CoreStateTests,
#            ToasttyCLITests.AgentEventParsersTests, RemotePreview
#
# Isolation: tests never see the operator's ~/.toastty, XDG dirs, Toastty
# session variables, or ~/.local/bin and ~/bin (installed agent CLIs). Without a
# FILTER the suites are split over several `swift test` runs at a time
# (scripts/linux/test-units.py), each with its own isolation directory; set
# TOASTTY_LINUX_TEST_JOBS to change how many. TMPDIR is kept
# outside any git checkout and away from /tmp (RepositoryRootLocator tests
# require a temp dir with no enclosing repository) and short enough for 108-byte AF_UNIX socket paths. Linux
# Foundation's NSHomeDirectory() ignores $HOME, so CFFIXED_USER_HOME is set.
# Set TOASTTY_LINUX_TEST_KEEP=1 to keep the isolation directory afterwards.
# umask is 022 like macOS: Toastty's ownership checks reject group-writable
# directories, and Ubuntu's default user umask (002) would trip them in tests.
# Within a run, Swift Testing is serial (--no-parallel): the App-layer suites share
# process-wide state (UserDefaults, environment, NotificationCenter, platform
# services) and a parallel ToasttyAppLogicTests run races and can stall.
# TOASTTY_LINUX_TEST_PARALLEL=1 restores swift test's default.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=/dev/null
source "$repo_root/linux/env.sh"

shared_only=0
app_logic=0
filter=()
extra=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --) shift; extra=("$@"); break ;;
    --shared-only) shared_only=1 ;;
    --app-logic) app_logic=1 ;;
    -h|--help) sed -n '2,32p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) filter=(--filter "$1") ;;
  esac
  shift
done

base="${XDG_RUNTIME_DIR:-}"
if [[ -z "$base" || ! -d "$base" || ! -w "$base" ]]; then
  base="${XDG_CACHE_HOME:-$HOME/.cache}"
fi
mkdir -p "$base"

python3 "$repo_root/scripts/linux/sync-shared-sources.py"
package_dir="$repo_root/linux"
if [[ "$shared_only" == "1" ]]; then
  package_dir="$(python3 "$repo_root/scripts/linux/shared-only-package.py")"
elif [[ "$app_logic" == "1" ]]; then
  package_dir="$(python3 "$repo_root/scripts/linux/shared-only-package.py" --with-app-logic)"
fi
# Build with the operator's environment (SwiftPM caches live under $HOME);
# only the test processes run isolated.
(cd "$package_dir" && swift build --build-tests)

# Drop session state inherited from a Toastty terminal or agent, keeping this
# script's own TOASTTY_LINUX_TEST_* controls.
while IFS='=' read -r name _; do
  case "$name" in
    TOASTTY_LINUX_TEST_*) ;;
    TOASTTY_*|CODEX_*|CLAUDE*) unset "$name" ;;
  esac
done < <(env)

# Agent CLIs the operator installed (codex, claude in ~/.local/bin) change
# what the launch tests plan (e.g. Codex skills provisioning), so the test
# processes do not see the operator's per-user bin directories.
test_path="$(printf '%s' "$PATH" | tr ':' '\n' | grep -vxF -e "$HOME/.local/bin" -e "$HOME/bin" | paste -sd: -)"

parallel=(--no-parallel)
[[ "${TOASTTY_LINUX_TEST_PARALLEL:-0}" == "1" ]] && parallel=()
umask 022
cd "$package_dir"
work="$(mktemp -d "$base/toastty-tests.XXXXXX")"
cleanup() {
  local pids; pids="$(jobs -pr)"
  [[ -z "$pids" ]] || kill $pids 2>/dev/null || true
  [[ "${TOASTTY_LINUX_TEST_KEEP:-0}" == "1" ]] || rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
[[ "${TOASTTY_LINUX_TEST_KEEP:-0}" == "1" ]] && echo "test.sh: isolation directories kept in $work" >&2

# Runs the tests that match $2 in the isolation directory $1.
run_isolated() (
  isolation="$1"
  mkdir -p "$isolation/tmp" "$isolation/home" "$isolation/run"
  chmod 700 "$isolation/run"
  export TMPDIR="$isolation/tmp/"
  export HOME="$isolation/home"
  export CFFIXED_USER_HOME="$isolation/home"
  export XDG_RUNTIME_DIR="$isolation/run"
  export XDG_CONFIG_HOME="$isolation/home/.config"
  export XDG_DATA_HOME="$isolation/home/.local/share"
  export XDG_STATE_HOME="$isolation/home/.local/state"
  export XDG_CACHE_HOME="$isolation/home/.cache"
  export PATH="$test_path"
  # Linux has no .app bundle. Point skill-loading tests at this checkout's
  # resources, as the running Linux app does, without inheriting a live app path.
  export TOASTTY_APP_RESOURCES_PATH="$repo_root/Sources/App/Resources"
  # The runs only read the finished build, so they do not wait for its lock.
  exec swift test --skip-build --ignore-lock "${parallel[@]}" --filter "$2" "${extra[@]}"
)

if [[ ${#filter[@]} -gt 0 ]]; then
  run_isolated "$work/0" "${filter[1]}"
  exit
fi

swift test list --skip-build --ignore-lock > "$work/tests.txt"
mapfile -t units < <(python3 "$repo_root/scripts/linux/test-units.py" < "$work/tests.txt")
[[ ${#units[@]} -gt 0 ]] || { echo "test.sh: no tests found" >&2; exit 1; }

# A GUI test needs about 700 MB for the app and its web processes.
workers="${TOASTTY_LINUX_TEST_JOBS:-}"
if [[ -z "$workers" ]]; then
  workers="$(nproc)"
  by_memory=$(( $(awk '/^MemAvailable/ { print $2 }' /proc/meminfo) / 700000 ))
  (( by_memory < workers )) && workers=$(( by_memory > 0 ? by_memory : 1 ))
fi
echo "test.sh: $(wc -l < "$work/tests.txt") tests in ${#units[@]} runs, $workers at a time"

declare -A unit_of=() started_at=()
failed=()
# Waits for one run and reports it: one line when it passed and one for each
# skipped test, its output when not.
finish_one() {
  local pid="" result=0 unit log seconds
  wait -n -p pid "${!unit_of[@]}" || result=$?
  unit="${unit_of[$pid]}" seconds=$((SECONDS - started_at[$pid])) log="$work/$unit.log"
  unset "unit_of[$pid]"
  if [[ "$result" == 0 ]]; then
    echo "passed in ${seconds}s: ${units[$unit]}"
    grep -aE 'Test .* skipped(:|\.|$)' "$log" | sed 's/^/  /' || true
  else
    echo "FAILED in ${seconds}s (exit $result): ${units[$unit]}"
    cat "$log"
    failed+=("${units[$unit]}")
  fi
  [[ "${TOASTTY_LINUX_TEST_KEEP:-0}" == "1" ]] || rm -rf "${work:?}/$unit"
}
for unit in "${!units[@]}"; do
  (( ${#unit_of[@]} < workers )) || finish_one
  run_isolated "$work/$unit" "${units[$unit]}" > "$work/$unit.log" 2>&1 < /dev/null &
  unit_of[$!]=$unit started_at[$!]=$SECONDS
done
while (( ${#unit_of[@]} > 0 )); do finish_one; done

# Every listed test must have run in exactly one of the runs.
python3 "$repo_root/scripts/linux/test-units.py" --count "$work"/*.log --listed "$work/tests.txt" || failed+=("test count")
if [[ ${#failed[@]} -gt 0 ]]; then
  echo "test.sh: ${#failed[@]} failed:" >&2
  printf '  %s\n' "${failed[@]}" >&2
  exit 1
fi
