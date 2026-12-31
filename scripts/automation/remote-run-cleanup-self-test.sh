#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
SCRIPT="$ROOT_DIR/scripts/remote/cleanup-remote-runs.sh"
TEST_ROOT="$(mktemp -d /tmp/toastty-remote-run-cleanup.XXXXXX)"
TEST_ROOT="$(cd "$TEST_ROOT" && pwd -P)"
FAKE_BIN="$TEST_ROOT/bin"
REMOTE_REPO="$TEST_ROOT/remote-repo"
REMOTE_GUI="$TEST_ROOT/remote-gui"
DELETE_LOG="$TEST_ROOT/simulator-deleted.log"
PS_CALL_LOG="$TEST_ROOT/ps-calls"
NOW_EPOCH=1735689600
SIMULATOR_ID="AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"

cleanup() {
  rm -rf "$TEST_ROOT"
}
trap cleanup EXIT

fail_test() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

encode_base64() {
  printf '%s' "$1" | base64 | tr -d '\n'
}

write_manifest() {
  local label="$1" parent="${2:-test-runs}" state="${3:-verified}"
  local run="$REMOTE_GUI/$parent/$label" worktree="$REMOTE_GUI/worktrees/$label"
  mkdir -p "$run" "$worktree"
  /usr/bin/python3 -I "$ROOT_DIR/scripts/remote/run-cleanup.py" start "$run" 0
  jq --arg state "$state" '.state=$state' "$run/run-cleanup.json" >"$run/tmp"
  mv "$run/tmp" "$run/run-cleanup.json"
  jq -n --arg label "$label" '{label:$label,state:"finished",endedAt:1735689500,exitCode:0}' >"$run/admission.json"
  echo evidence >"$run/evidence.log"
  if [[ "$parent" == outfit-runs ]]; then
    mkdir -p "$run/src/node_modules" "$run/src/packages/desktop/out"
  else
    mkdir -p "$run/Derived/Build/Products" "$worktree/Tuist/.build"
    echo overlay >"$worktree/changed.txt"
    echo '{"fullArtifacts":false,"keepRemote":false}' >"$run/cache-policy.json"
  fi
  TZ=UTC touch -t 202412200000 "$run/run-cleanup.json" "$run"
}

run_remote_fixture() {
  local mode="$1"
  PATH="$FAKE_BIN:$PATH" \
  FAKE_GIT_TOPLEVEL="$REMOTE_REPO" \
  FAKE_SIMULATOR_DELETE_LOG="$DELETE_LOG" \
  FAKE_SIMULATOR_ID="$SIMULATOR_ID" \
  FAKE_PROCESS_RUN_PATH="$REMOTE_GUI/test-runs/process-run" \
  FAKE_PROCESS_WORKTREE_PATH="$REMOTE_GUI/worktrees/process-worktree" \
  FAKE_SWAP_RUN="${FAKE_SWAP_RUN:-}" \
  FAKE_PS_MODE="${FAKE_PS_MODE:-normal}" \
  FAKE_PS_CALL_LOG="$PS_CALL_LOG" \
    /bin/bash "$SCRIPT" \
      --remote-exec \
      "$mode" \
      "$NOW_EPOCH" \
      24 \
      10 \
      "$(encode_base64 "$REMOTE_REPO")" \
      "$(encode_base64 "$REMOTE_GUI")" \
      cleanup-remote-runs.sh
}

mkdir -p \
  "$FAKE_BIN" \
  "$REMOTE_REPO/scripts/remote" \
  "$REMOTE_GUI/test-runs" \
  "$REMOTE_GUI/worktrees"
touch "$REMOTE_REPO/Project.swift" "$REMOTE_REPO/scripts/remote/test.sh" "$DELETE_LOG"

cat >"$FAKE_BIN/git" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == "-C" && "$3" == "rev-parse" && "$4" == "--show-toplevel" ]]; then
  printf '%s\n' "$FAKE_GIT_TOPLEVEL"
  exit 0
fi
exit 1
EOF

cat >"$FAKE_BIN/ps" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == -axww ]]; then
  case "$FAKE_PS_MODE" in
    fail)
      printf 'fixture-private-command=do-not-log\n' >&2
      exit 1
      ;;
    empty) exit 0 ;;
    unparseable)
      printf 'unparseable process inventory\n'
      exit 0
      ;;
    fail-recheck)
      count=0
      [[ ! -f "$FAKE_PS_CALL_LOG" ]] || count="$(cat "$FAKE_PS_CALL_LOG")"
      count=$((count + 1))
      printf '%s\n' "$count" >"$FAKE_PS_CALL_LOG"
      (( count <= 1 )) || exit 1
      ;;
  esac
  printf '424241 fixture --private-token=do-not-log %s\n' "$FAKE_PROCESS_RUN_PATH"
  printf '424242 fixture --private-token=do-not-log %s\n' "$FAKE_PROCESS_WORKTREE_PATH"
  exit 0
fi
exec /bin/ps "$@"
EOF

cat >"$FAKE_BIN/xcrun" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == simctl ]] || exit 1
if [[ "$2" == list && "$3" == devices && "$4" == --json ]]; then
  if grep -qx "$FAKE_SIMULATOR_ID" "$FAKE_SIMULATOR_DELETE_LOG"; then
    jq -nc '{devices:{runtime:[]}}'
  else
    jq -nc --arg udid "$FAKE_SIMULATOR_ID" '{devices:{runtime:[{
      name:"Toastty Remote test-eligible-simulator-fixture",
      udid:$udid,
      state:"Shutdown"
    }]}}'
  fi
  exit 0
fi
if [[ "$2" == delete && "$3" == "$FAKE_SIMULATOR_ID" ]]; then
  if [[ -n "${FAKE_SWAP_RUN:-}" ]]; then
    mv "$FAKE_SWAP_RUN" "$FAKE_SWAP_RUN.old"
    mkdir -p "$FAKE_SWAP_RUN/Derived/Build/Products"
    echo unrelated >"$FAKE_SWAP_RUN/Derived/Build/Products/sentinel"
  fi
  printf '%s\n' "$3" >>"$FAKE_SIMULATOR_DELETE_LOG"
  exit 0
fi
exit 1
EOF
cat >"$FAKE_BIN/du" <<'EOF'
#!/usr/bin/env bash
for path in "$@"; do
  if [[ "$path" == */test-runs/unowned ]]; then
    touch "$(dirname "$0")/traversed-unowned"
    exit 1
  fi
done
exec /usr/bin/du "$@"
EOF
chmod +x "$FAKE_BIN/git" "$FAKE_BIN/ps" "$FAKE_BIN/xcrun" "$FAKE_BIN/du"

ghost="$TEST_ROOT/ghostty-verification/standalone"
mkdir -p "$ghost/source/.zig-cache" "$ghost/zig-global-cache"
echo overlay >"$ghost/source/changed.zig"
/usr/bin/python3 -I "$ROOT_DIR/scripts/remote/run-cleanup.py" start "$ghost" 0
jq -n '{label:"standalone",state:"finished",endedAt:1735689500,exitCode:0}' >"$ghost/admission.json"
id="$(jq -r .runID "$ghost/run-cleanup.json")"
if /usr/bin/python3 -I "$ROOT_DIR/scripts/remote/run-cleanup.py" finish "$ghost" wrong-id 2>/dev/null; then
  fail_test "accepted stale receipt"
fi
[[ -d "$ghost/source/.zig-cache" ]] || fail_test "stale receipt pruned the current run"
cp "$ghost/run-cleanup.json" "$TEST_ROOT/copy.json"
cmp "$TEST_ROOT/copy.json" "$ghost/run-cleanup.json"
/usr/bin/python3 -I "$ROOT_DIR/scripts/remote/run-cleanup.py" finish "$ghost" "$id"
[[ ! -e "$ghost/source/.zig-cache" && ! -e "$ghost/zig-global-cache" && -f "$ghost/source/changed.zig" ]] || fail_test "wrong Zig cleanup"
# Replay a partial prune. Never infer ownership from a similarly named folder.
mkdir "$ghost/zig-global-cache"
TZ=UTC touch -t 202412200000 "$ghost/run-cleanup.json" "$ghost"

write_manifest eligible-simple
write_manifest eligible-simulator
simulator_run="$REMOTE_GUI/test-runs/eligible-simulator"
jq -n \
  --arg runRoot "$simulator_run" \
  --arg worktree "$REMOTE_GUI/worktrees/eligible-simulator" \
  --arg udid "$SIMULATOR_ID" '{
    schemaVersion:1,
    ownership:"toastty-remote-test",
    runLabel:"eligible-simulator",
    remoteRunRoot:$runRoot,
    remoteWorktreePath:$worktree,
    derivedDataPath:($runRoot + "/Derived"),
    runtimeHomePath:($runRoot + "/runtime-home"),
    simulator:{udid:$udid,name:"Toastty Remote test-eligible-simulator-fixture"}
  }' >"$simulator_run/simulator-ownership.json"
touch -t 202412200000 "$simulator_run"

write_manifest recent
TZ=UTC touch -t 202412312330 "$REMOTE_GUI/test-runs/recent/run-cleanup.json"
write_manifest kept
: >"$REMOTE_GUI/test-runs/kept/.keep"
write_manifest process-run
write_manifest process-worktree
write_manifest gui runs running
write_manifest outfit outfit-runs
write_manifest active runs running
echo '{"label":"active","state":"running"}' >"$REMOTE_GUI/runs/active/admission.json"
write_manifest copy-failed test-runs running
write_manifest unfinished
echo '{"label":"unfinished","state":"running"}' >"$REMOTE_GUI/test-runs/unfinished/admission.json"
write_manifest detached
echo '{}' >"$REMOTE_GUI/test-runs/detached/detached.json"
write_manifest swapped
mv "$REMOTE_GUI/worktrees/swapped" "$TEST_ROOT/original"
mkdir -p "$REMOTE_GUI/worktrees/swapped/Tuist/.build"
mkdir -p "$REMOTE_GUI/test-runs/unowned/Derived/Build/Products" "$TEST_ROOT/outside/Products"
ln -s "$TEST_ROOT/outside" "$REMOTE_GUI/test-runs/symlink"
write_manifest escape
mv "$REMOTE_GUI/test-runs/escape/Derived/Build" "$TEST_ROOT/old"
ln -s "$TEST_ROOT/outside" "$REMOTE_GUI/test-runs/escape/Derived/Build"
write_manifest malformed
echo '{bad' >"$REMOTE_GUI/test-runs/malformed/run-cleanup.json"

dry_output="$(run_remote_fixture dry-run 2>&1)"
[[ "$dry_output" == *'mode=dry-run eligible=7 deleted=0 retained=6'* && "$dry_output" == *'manual_review=5 delete_failures=0'* ]] \
  || fail_test "unexpected dry-run: $dry_output"
[[ "$dry_output" != *'do-not-log'* && ! -s "$DELETE_LOG" && -d "$REMOTE_GUI/worktrees/gui/Tuist/.build" ]] || fail_test "unsafe dry run"
apply_output="$(run_remote_fixture apply 2>&1)"
[[ ! -e "$FAKE_BIN/traversed-unowned" ]] || fail_test "timed sweep traversed an unidentified folder"
[[ "$apply_output" == *'mode=apply eligible=7 deleted=7 retained=6'* && "$apply_output" == *'manual_review=5 delete_failures=0'* ]] \
  || fail_test "unexpected apply: $apply_output"
[[ ! -e "$ghost/zig-global-cache" ]] || fail_test "missed Zig cleanup retry"
[[ "$(cat "$DELETE_LOG")" == "$SIMULATOR_ID" ]] || fail_test "wrong simulator deletion"
for folder in test-runs/eligible-simple test-runs/eligible-simulator test-runs/recent test-runs/copy-failed runs/gui; do
  tree="$REMOTE_GUI/worktrees/${folder#*/}"
  [[ ! -e "$tree/Tuist/.build" && ! -e "$REMOTE_GUI/$folder/Derived/Build/Products" \
    && -f "$tree/changed.txt" && -f "$REMOTE_GUI/$folder/evidence.log" ]] || fail_test "wrong cleanup: $folder"
done
[[ ! -e "$REMOTE_GUI/outfit-runs/outfit/src/node_modules" && ! -e "$REMOTE_GUI/outfit-runs/outfit/src/packages/desktop/out" && -f "$REMOTE_GUI/outfit-runs/outfit/evidence.log" ]] || fail_test "wrong Outfit cleanup"
for label in kept process-run process-worktree active unfinished detached swapped escape malformed; do
  [[ -d "$REMOTE_GUI/worktrees/$label/Tuist/.build" ]] || fail_test "removed protected cache: $label"
done
[[ -d "$TEST_ROOT/outside/Products" && -d "$REMOTE_GUI/test-runs/unowned/Derived/Build/Products" ]] || fail_test "unowned deletion"

# Two runs overlap a sweep. One still owns the lock and the other has a
# background process whose only reference to the run is its working directory.
write_manifest locked
write_manifest cwd
PATH="$FAKE_BIN:$PATH" FAKE_GIT_TOPLEVEL="$REMOTE_REPO" FAKE_SIMULATOR_DELETE_LOG="$DELETE_LOG" \
FAKE_SIMULATOR_ID="$SIMULATOR_ID" FAKE_PS_MODE=normal FAKE_PROCESS_RUN_PATH="$REMOTE_GUI/test-runs/process-run" \
FAKE_PROCESS_WORKTREE_PATH="$REMOTE_GUI/worktrees/process-worktree" \
/usr/bin/python3 -I - "$REMOTE_GUI" "$SCRIPT" "$(encode_base64 "$REMOTE_REPO")" "$(encode_base64 "$REMOTE_GUI")" "$NOW_EPOCH" <<'PYTHON'
import fcntl, os, subprocess, sys
from pathlib import Path
root, script, repo, gui, now = sys.argv[1:]
runs = Path(root) / "test-runs"
fd = os.open(runs / "locked", os.O_RDONLY)
fcntl.flock(fd, fcntl.LOCK_EX)
# Hold the other run's cwd while we inspect the same root.
os.chdir(runs / "cwd")
for mode in ["dry-run", "apply"]:
    result = subprocess.run(["/bin/bash", script, "--remote-exec", mode, now, "24", "10", repo, gui,
                             "cleanup-remote-runs.sh"], capture_output=True, text=True)
    # This fixture's remote repository uses the same fake tools as the shell.
    if result.returncode:
        sys.exit(result.stderr)
    if "open file in " not in result.stdout:
        sys.exit("working directory was not detected")
    for label in ("locked", "cwd"):
        if not (runs / label / "Derived/Build/Products").exists():
            sys.exit("removed a live run")
PYTHON

# Swap after the last inventory, between deleting the clone and its caches.
: >"$DELETE_LOG"
mkdir -p "$simulator_run/Derived/Build/Products"
if swap_output="$(FAKE_SWAP_RUN="$simulator_run" run_remote_fixture apply 2>&1)"; then
  fail_test "accepted a replaced run"
fi
[[ "$swap_output" == *'directory-identity-changed'* && -f "$simulator_run/Derived/Build/Products/sentinel" ]] \
  || fail_test "removed a replacement after the last inventory: $swap_output"

# Isolate one candidate to fail the apply-time process inventory.
REMOTE_GUI="$TEST_ROOT/recheck"
mkdir -p "$REMOTE_GUI/test-runs" "$REMOTE_GUI/worktrees"
write_manifest inventory-failure
for inventory_mode in fail empty unparseable; do
  if failure_output="$(FAKE_PS_MODE="$inventory_mode" run_remote_fixture apply 2>&1)"; then
    fail_test "failed process inventory returned success"
  fi
  [[ "$failure_output" == *'process-inventory-failed'* && "$failure_output" != *'do-not-log'* ]] || fail_test "unsafe process inventory"
done
if recheck_output="$(FAKE_PS_MODE=fail-recheck run_remote_fixture apply 2>&1)"; then
  fail_test "failed apply inventory recheck returned success"
fi
[[ "$recheck_output" == *'delete_failures=1'* && -d "$REMOTE_GUI/worktrees/inventory-failure/Tuist/.build" ]] || fail_test "unsafe recheck"

# An ended run can release its caches before collection, but an output
# included in a full evidence copy must stay until the copy is acknowledged.
REMOTE_GUI="$TEST_ROOT/evidence-contract"
fixture_repo="$TEST_ROOT/evidence-repo"
mkdir -p "$REMOTE_GUI/.cleanup-service" "$fixture_repo/scripts/remote"
git init --quiet "$fixture_repo"
touch "$fixture_repo/Project.swift" "$fixture_repo/scripts/remote/test.sh"
write_manifest full test-runs running
write_manifest legacy test-runs running
write_manifest outfit outfit-runs running
write_manifest no-end outfit-runs running
write_manifest marked outfit-runs running
rm "$REMOTE_GUI/test-runs/legacy/cache-policy.json" "$REMOTE_GUI/outfit-runs/no-end/admission.json"
echo '{"fullArtifacts":true,"keepRemote":false}' >"$REMOTE_GUI/test-runs/full/cache-policy.json"
framework="$REMOTE_GUI/worktrees/full/Dependencies/GhosttyKit.Debug.xcframework"
mkdir -p "$framework" "$REMOTE_GUI/worktrees/legacy/Dependencies"
echo shared >"$framework/framework"
ln -s "$framework" "$REMOTE_GUI/worktrees/legacy/Dependencies/GhosttyKit.Debug.xcframework"
outfit="$REMOTE_GUI/outfit-runs"
touch "$outfit/marked/desktop-active"
mkdir -p "$outfit/outfit/src/node_modules/sdk/lib"
touch "$outfit/outfit/src/node_modules/sdk/lib/.keep"
echo evidence >"$outfit/outfit/src/node_modules/sdk/lib/record.txt"
echo source >"$outfit/outfit/src/untouched.ts"
ln -s "$outfit/outfit/src/untouched.ts" "$outfit/outfit/src/node_modules/workspace-link"
ghost="$TEST_ROOT/ghostty-verification/no-copy"
mkdir -p "$ghost/source/.zig-cache" "$ghost/zig-global-cache"
echo evidence >"$ghost/job.log"
/usr/bin/python3 -I "$ROOT_DIR/scripts/remote/run-cleanup.py" start "$ghost" 0
jq -n '{label:"no-copy",state:"finished",endedAt:1735689500,exitCode:1}' >"$ghost/admission.json"

# Use the service’s real shell entry point and inherited lock for the apply.
/usr/bin/python3 -I - "$SCRIPT" "$REMOTE_GUI" "$fixture_repo" <<'PYTHON'
import base64, fcntl, os, subprocess, sys, time
from pathlib import Path

script, root, repo = sys.argv[1:]
root = Path(root)
lock = root / ".cleanup-service/run.lock"
lock.touch(mode=0o600)
encode = lambda value: base64.b64encode(os.fsencode(value)).decode()
with lock.open("rb+") as guard:
    fcntl.flock(guard, fcntl.LOCK_EX)
    for mode in ("dry-run", "apply"):
        args = ["/bin/bash", script, "--remote-exec", mode, str(int(time.time())), "24", "30",
                encode(repo), encode(root), "cleanup-remote-runs.sh", str(guard.fileno())]
        result = subprocess.run(args, pass_fds=(guard.fileno(),), text=True, capture_output=True)
        assert result.returncode == 0 and "eligible=4" in result.stdout, result.stdout + result.stderr
        assert (root / "outfit-runs/outfit/src/packages/desktop/out").exists() == (mode == "dry-run")
assert not (root / ".remote-run-cleanup.lock").exists()
PYTHON
for label in full legacy; do
  [[ -d "$REMOTE_GUI/test-runs/$label/Derived/Build/Products" &&
     ! -e "$REMOTE_GUI/worktrees/$label/Tuist/.build" &&
     -f "$REMOTE_GUI/test-runs/$label/evidence.log" ]] || fail_test "lost part of the requested copy"
done
[[ ! -L "$outfit/outfit/src/node_modules/workspace-link" &&
   -f "$outfit/outfit/src/node_modules/sdk/lib/.keep" &&
   -f "$outfit/outfit/src/node_modules/sdk/lib/record.txt" &&
   -f "$outfit/outfit/src/untouched.ts" && -f "$outfit/outfit/evidence.log" &&
   ! -e "$ghost/source/.zig-cache" && ! -e "$ghost/zig-global-cache" &&
   -f "$ghost/job.log" ]] || fail_test "wrong cache cleanup without a copy"
[[ "$(jq -r .state "$outfit/outfit/run-cleanup.json")" == running &&
   "$(jq -r .state "$ghost/run-cleanup.json")" == running ]] || fail_test "the sweep changed the copy receipt"
for label in no-end marked; do
  [[ -d "$outfit/$label/src/node_modules" ]] || fail_test "removed a protected run"
done
full="$REMOTE_GUI/test-runs/full"
id="$(jq -r .runID "$full/run-cleanup.json")"
/usr/bin/python3 -I "$ROOT_DIR/scripts/remote/run-cleanup.py" finish "$full" "$id"
[[ ! -e "$full/Derived/Build/Products" && -f "$full/evidence.log" ]] || fail_test "acknowledged output was not pruned"
[[ -f "$REMOTE_GUI/worktrees/legacy/Dependencies/GhosttyKit.Debug.xcframework/framework" ]] ||
  fail_test "the sweep removed an input linked by another worktree"
printf 'ok: remote run cleanup self-test passed\n'
