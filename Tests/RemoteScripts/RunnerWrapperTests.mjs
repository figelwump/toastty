import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const sourceRoot = fileURLToPath(new URL("../../", import.meta.url));
const fixtureHost = "runner-fixture.invalid";
// Bypass Apple's /usr/bin/git launcher, which can probe xcodebuild before it
// starts Git. No build tools are part of these wrapper tests.
const realGit = ["/Applications/Xcode.app/Contents/Developer/usr/bin/git", "/Library/Developer/CommandLineTools/usr/bin/git", "/usr/bin/git"].find(existsSync);
const fixtureExecution = [
  "set -euo pipefail",
  // Build caches and logs, as xcodebuild leaves them in both DerivedData folders.
  'for derived in "$2/Derived" "$2/run/Derived"; do',
  '  mkdir -p "$derived/Build/Products" "$derived/ModuleCache.noindex" "$derived/Logs/Test"',
  `  printf 'cache\\n' >"$derived/Build/Products/cache.bin"`,
  `  printf 'cache\\n' >"$derived/ModuleCache.noindex/module.pcm"`,
  `  printf 'log\\n' >"$derived/Logs/Test/run.log"`,
  'done',
  'mkdir -p "$3/Tuist/.build" "$3/node_modules" "$2/paired-host/Derived/Build/Products"',
  'echo overlay >"$3/source-change"',
  // A process that still refers to the run's DerivedData.
  'if [[ -n "${FIXTURE_HOLD_PID:-}" ]]; then',
  `  /bin/bash -c 'sleep 25; :' "$2/Derived/hold" </dev/null >/dev/null 2>&1 &`,
  '  printf "%s" "$!" >"$FIXTURE_HOLD_PID"',
  'fi',
  'if [[ -n "${FIXTURE_GATE:-}" ]]; then while [[ ! -e "$FIXTURE_GATE" ]]; do sleep 0.1; done; fi',
  "echo fixture session output",
  'test -f "$3/scripts/remote/run-support.sh"',
  'schema_version=2',
  '[[ "$4" != */scripts/remote/validate.sh ]] || schema_version=1',
  'case "${FIXTURE_RESULT_MODE:-valid}" in',
  `  valid) printf '{"schemaVersion":%s,"status":"pass","executionTarget":"remote","cleanupFailureSummary":null}\\n' "$schema_version" >"$2/result.json" ;;`,
  `  malformed) printf '%s' '{"status":' >"$2/result.json" ;;`,
  `  partial) printf '%s' '{"status":"pass"}' >"$2/result.json" ;;`,
  '  missing) ;;',
  '  *) exit 78 ;;',
  'esac',
  `printf 'remote evidence\\n' >"$2/evidence.log"`,
  `printf '{"label":"%s","state":"finished","exitCode":0,"endedAt":%s}' "$(basename "$2")" "$(date +%s)" >"$2/admission.json"`,
  'case "$4" in',
  '  */scripts/remote/test.sh) : >"$2/COMPLETED" ;;',
  '  */scripts/remote/validate.sh) : >"$2/EXECUTION_FINISHED"; : >"$2/CLEANUP_CONFIRMED" ;;',
  '  *) exit 78 ;;',
  'esac',
  'if [[ "${FIXTURE_UNCONFIRMED_GUI:-0}" == 1 ]]; then',
  '  : >"$2/desktop-active"; : >"$2/CLEANUP_FAILED"',
  `  printf '%s' '{"state":"blocked"}' >"$2/admission.json"`,
  '  exit 78',
  'fi',
].join("\n");
const scripts = [
  "scripts/remote/test.sh",
  "scripts/remote/validate.sh",
  "scripts/remote/cancel.sh", "scripts/remote/run-cleanup.py",
  "scripts/remote/run-support.sh", "scripts/remote/admission.py",
  "scripts/remote/live-gateway-test-environment.sh",
  "scripts/remote/ios-simulator-run.sh",
  "scripts/automation/runtime-ownership.sh",
];

function put(path, contents, mode) {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, contents, mode === undefined ? undefined : { mode });
}

function succeeds(result) {
  assert.equal(result.error, undefined, String(result.error));
  assert.equal(result.status, 0, `${result.stdout}\n${result.stderr}`);
}

function git(repo, ...args) {
  const result = spawnSync(realGit, ["-C", repo, ...args], {
    encoding: "utf8",
    env: { PATH: "/usr/bin:/bin:/usr/sbin:/sbin", GIT_CONFIG_NOSYSTEM: "1", GIT_CONFIG_GLOBAL: "/dev/null" },
  });
  succeeds(result);
  return result.stdout.trim();
}

function fixture(t, kind) {
  const root = mkdtempSync(join(tmpdir(), "toastty-wrapper-contract-"));
  // Open the gate first, so that no session that a failed test left waiting
  // outlives the test.
  t.after(() => { writeFileSync(join(root, "gate"), ""); rmSync(root, { recursive: true, force: true }); });
  const repo = join(root, "source");
  const remoteRepo = join(root, "remote-source");
  const remoteRoot = join(root, "remote-runs");
  const bin = join(root, "bin");
  mkdirSync(repo);
  mkdirSync(bin);
  for (const path of scripts) {
    mkdirSync(dirname(join(repo, path)), { recursive: true });
    copyFileSync(join(sourceRoot, path), join(repo, path));
  }
  put(join(repo, ".gitignore"), "artifacts/\n");
  git(repo, "init", "--quiet");
  git(repo, "add", ".");
  git(repo, "-c", "user.name=Runner Test", "-c", "user.email=runner@example.invalid", "-c", "commit.gpgsign=false", "commit", "--quiet", "-m", "Wrapper fixture");
  git(root, "clone", "--quiet", repo, remoteRepo);

  // OpenSSH joins command arguments with spaces before the remote shell parses
  // them. Preserve that behavior, including its quoting rules. Only the remote
  // build/GUI body is replaced; preflight, allocation, and cleanup run unchanged.
  put(join(bin, "ssh"), `#!${process.execPath}
const { readFileSync, appendFileSync } = require("node:fs");
const { spawnSync } = require("node:child_process");
const args = process.argv.slice(2);
let hostIndex = 0;
while (args[hostIndex] === "-o" || args[hostIndex] === "-T") {
  hostIndex += args[hostIndex] === "-o" ? 2 : 1;
}
if (args[hostIndex] !== ${JSON.stringify(fixtureHost)}) throw new Error("Unexpected SSH host");
const script = readFileSync(0, "utf8");
const execution = script.includes('script_path="$4"');
const phase = execution ? "execute" : script.includes("def cancel(") ? "admission" : script.includes("toastty_allocate_remote_run") ? "allocate" : script.includes("-I - finish ") ? "cleanup" : "preflight";
appendFileSync(process.env.FIXTURE_TRANSPORT_LOG, phase + "\\n");
if (execution && process.env.FIXTURE_SSH_PID) require("node:fs").writeFileSync(process.env.FIXTURE_SSH_PID, String(process.pid));
const fixtureExecution = ${JSON.stringify(fixtureExecution)};
// Keep command joining faithful while excluding machine-specific login files.
const command = args.slice(hostIndex + 1);
if (command[0] === "/bin/bash") command.splice(1, 0, "--noprofile");
else if (!command[0].startsWith("/usr/bin/python3 - ")) throw new Error("Unexpected remote shell");
const toolPath = "export PATH=" + ${JSON.stringify(`${dirname(realGit)}:/usr/bin:/bin:/usr/sbin:/sbin`)} + "\\n";
const failRemoval = phase === "cleanup" && process.env.FIXTURE_FAIL_WORKTREE_REMOVAL === "1" && script.includes(process.env.TOASTTY_REMOTE_GUI_REPO_ROOT);
const removalFailure = failRemoval ? 'git -C "' + process.env.TOASTTY_REMOTE_GUI_REPO_ROOT + '" worktree lock "' + process.env.TOASTTY_REMOTE_GUI_ROOT + '/worktrees/explicit-run-label"\\n' : "";
// With FIXTURE_DETACH, keep the real detach-and-follow launcher and replace
// only the session it runs.
const session = /(<<'TOASTTY_REMOTE_SESSION'\\n)[\\s\\S]*?(\\nTOASTTY_REMOTE_SESSION\\n)/;
const body = !execution || process.env.FIXTURE_QUEUE === "1" ? script : process.env.FIXTURE_DETACH === "1"
  ? script.replace(session, (_, open, close) => open + fixtureExecution + close)
  : fixtureExecution;
const result = spawnSync("/bin/bash", ["-c", command.join(" ")], {
  input: command[0] === "/bin/bash" ? toolPath + removalFailure + body : body, env: process.env, stdio: ["pipe", "inherit", "inherit"],
});
if (result.error) throw result.error;
process.exit(result.status ?? 1);
`, 0o755);

  // Use the host rsync for both directions. A failed evidence transfer can
  // already have copied result.json and the completion marker before failing.
  put(join(bin, "rsync"), `#!${process.execPath}
const { appendFileSync } = require("node:fs");
const { spawnSync } = require("node:child_process");
const args = process.argv.slice(2);
const prefix = ${JSON.stringify(`${fixtureHost}:`)};
// Local rsync can start its receiver through PATH as an internal server.
if (args.includes("--server")) {
  const receiver = spawnSync("/usr/bin/rsync", args, { stdio: "inherit", env: process.env });
  if (receiver.error) throw receiver.error;
  process.exit(receiver.status ?? 1);
}
const artifactCopy = args[args.length - 2].startsWith(prefix);
const localArgs = [];
for (let index = 0; index < args.length; index += 1) {
  if (args[index] === "-e") { index += 1; continue; }
  localArgs.push(args[index].startsWith(prefix) ? args[index].slice(prefix.length) : args[index]);
}
const verify = args.includes("--dry-run");
appendFileSync(process.env.FIXTURE_TRANSPORT_LOG, !artifactCopy ? "source-sync\\n" : verify ? "artifact-verify\\n" : "artifact-copy\\n");
const result = spawnSync("/usr/bin/rsync", localArgs, { stdio: "inherit", env: process.env });
if (result.error) throw result.error;
if (result.status !== 0) process.exit(result.status ?? 1);
if (artifactCopy && !verify && process.env.FIXTURE_FAIL_ARTIFACT_COPY === "1") {
  process.stderr.write("fixture: artifact transfer failed after partial copy\\n");
  process.exit(23);
}
process.exit(0);
`, 0o755);

  const label = "explicit-run-label";
  const localArtifacts = join(repo, "artifacts", kind === "test" ? "remote-tests" : "remote-gui", label);
  const remoteRun = join(remoteRoot, kind === "test" ? "test-runs" : "runs", label);
  const remoteWorktree = join(remoteRoot, "worktrees", label);
  const transportLog = join(root, "transport.log");
  const env = {
    PATH: `${bin}:${dirname(realGit)}:/usr/bin:/bin:/usr/sbin:/sbin:${dirname(process.execPath)}`,
    TMPDIR: root,
    ARCH: "arm64",
    GIT_CONFIG_NOSYSTEM: "1",
    GIT_CONFIG_GLOBAL: "/dev/null",
    TOASTTY_REMOTE_GUI_HOST: fixtureHost,
    TOASTTY_REMOTE_GUI_REPO_ROOT: remoteRepo,
    TOASTTY_REMOTE_GUI_ROOT: remoteRoot,
    FIXTURE_TRANSPORT_LOG: transportLog,
  };
  function run(extraEnv = {}, extraArgs = []) {
    const args = [join(repo, `scripts/remote/${kind}.sh`), "--scope", "working-tree", "--run-label", label, ...extraArgs];
    if (kind === "validate") args.push("--validation-command", "true");
    return spawnSync("/bin/bash", args, { cwd: repo, env: { ...env, ...extraEnv }, encoding: "utf8", timeout: 30_000 });
  }
  function start(extraEnv = {}, extraArgs = []) {
    const args = [join(repo, `scripts/remote/${kind}.sh`), "--scope", "working-tree", "--run-label", label, ...extraArgs];
    if (kind === "validate") args.push("--validation-command", "true");
    const child = spawn("/bin/bash", args, { cwd: repo, env: { ...env, ...extraEnv }, detached: true, stdio: "ignore" });
    child.finished = new Promise((resolve) => child.on("exit", resolve));
    return child;
  }
  function cancel(extraEnv = {}) {
    return spawnSync("/bin/bash", [join(repo, "scripts/remote/cancel.sh"), label], { cwd: repo, env: { ...env, ...extraEnv }, encoding: "utf8", timeout: 60_000 });
  }
  function phases() { return readFileSync(transportLog, "utf8").trim().split("\n"); }
  // Build caches are removed from both DerivedData folders; logs stay.
  function remoteCaches() {
    return ["Derived", "run/Derived"].flatMap((base) => ["Build/Products/cache.bin", "ModuleCache.noindex/module.pcm"]
      .map((path) => join(remoteRun, base, path))).filter((path) => existsSync(path));
  }
  function remoteLogsKept() {
    for (const path of [join(remoteWorktree, "Tuist/.build"), join(remoteWorktree, "node_modules"), join(remoteRun, "paired-host/Derived/Build/Products")]) {
      assert.equal(existsSync(path), false, path);
    }
    assert.equal(readFileSync(join(remoteWorktree, "source-change"), "utf8").trim(), "overlay");
    return ["Derived", "run/Derived"].every((base) => readFileSync(join(remoteRun, base, "Logs/Test/run.log"), "utf8") === "log\n");
  }
  function metadata() { return JSON.parse(readFileSync(join(localArtifacts, "run-metadata.json"), "utf8")); }
  return { run, start, cancel, phases, metadata, remoteCaches, remoteLogsKept, localArtifacts, remoteRun, remoteWorktree, remoteRepo, repo, root, env, label };
}

for (const kind of ["test", "validate"]) {
  test(`${kind}.sh preserves blocked admission and its marker even when a pass result exists`, (t) => {
    const context = fixture(t, kind);
    const result = context.run({ FIXTURE_UNCONFIRMED_GUI: "1" });
    assert.notEqual(result.status, 0);
    assert.ok(existsSync(join(context.remoteRun, "desktop-active")));
    assert.ok(existsSync(context.remoteWorktree));
    assert.equal(context.metadata().remoteRemoved, false);
    assert.equal(JSON.parse(readFileSync(join(context.localArtifacts, "result.json"), "utf8")).status, "fail");
    assert.equal(existsSync(join(context.remoteRun, "evidence.log")), true);
    assert.equal(context.remoteCaches().length, 4);
    assert.ok(existsSync(join(context.remoteWorktree, "Tuist/.build")));
    assert.equal(context.metadata().remoteCachesRemoved, false);
  });
  test(`${kind}.sh retains remote evidence and fails when copying a pass result fails`, (t) => {
    const context = fixture(t, kind);
    const result = context.run({ FIXTURE_FAIL_ARTIFACT_COPY: "1" });
    assert.equal(result.error, undefined, String(result.error));
    assert.notEqual(result.status, 0, `${result.stdout}\n${result.stderr}`);
    assert.match(result.stderr, /artifact transfer failed after partial copy/);
    assert.equal(JSON.parse(readFileSync(join(context.remoteRun, "result.json"), "utf8")).status, "pass");
    assert.equal(JSON.parse(readFileSync(join(context.localArtifacts, "result.json"), "utf8")).status, "fail");
    assert.equal(readFileSync(join(context.remoteRun, "evidence.log"), "utf8"), "remote evidence\n");
    assert.equal(git(context.remoteWorktree, "rev-parse", "--is-inside-work-tree"), "true");
    assert.deepEqual(context.phases(), ["preflight", "allocate", "source-sync", "source-sync", "execute", "artifact-copy"]);
    assert.ok(existsSync(join(context.remoteWorktree, "Tuist/.build")));
    assert.equal(JSON.parse(readFileSync(join(context.remoteRun, "run-cleanup.json"))).state, "running");
    assert.equal(context.remoteCaches().length, 4, "caches stay while the evidence copy is unverified");
    const metadata = context.metadata();
    assert.equal(metadata.remoteCachesRemoved, false);
    assert.equal(metadata.status, "fail");
    assert.notEqual(metadata.exitCode, 0);
    assert.equal(metadata.remoteRemoved, false);
    assert.equal(metadata.remoteRunRoot, context.remoteRun);
    assert.equal(metadata.remoteWorktree, context.remoteWorktree);
  });

  for (const collision of ["run", "worktree"]) {
    test(`${kind}.sh rejects an occupied remote ${collision} label without changing existing evidence`, (t) => {
      const context = fixture(t, kind);
      // An existing worktree is registered with Git and has untracked evidence.
      git(context.remoteRepo, "worktree", "add", "--detach", context.remoteWorktree);
      put(join(context.remoteWorktree, "sentinel.log"), "worktree from the earlier run\n");
      if (collision === "run") {
        put(join(context.remoteRun, "result.json"), '{"status":"pass","earlierRun":true}\n');
        put(join(context.remoteRun, "COMPLETED"), "earlier completion\n");
      }
      const registrations = git(context.remoteRepo, "worktree", "list", "--porcelain");
      const result = context.run();
      assert.equal(result.error, undefined, String(result.error));
      assert.notEqual(result.status, 0, `${result.stdout}\n${result.stderr}`);
      assert.match(result.stderr, /already exists or cannot be created/);
      assert.equal(readFileSync(join(context.remoteWorktree, "sentinel.log"), "utf8"), "worktree from the earlier run\n");
      assert.equal(git(context.remoteRepo, "worktree", "list", "--porcelain"), registrations);
      if (collision === "run") {
        assert.equal(readFileSync(join(context.remoteRun, "result.json"), "utf8"), '{"status":"pass","earlierRun":true}\n');
        assert.equal(readFileSync(join(context.remoteRun, "COMPLETED"), "utf8"), "earlier completion\n");
      } else {
        assert.equal(existsSync(context.remoteRun), false);
      }
      assert.deepEqual(context.phases(), ["preflight", "allocate"]);
      assert.equal(context.metadata().status, "fail");
    });
  }

  test(`${kind}.sh copies successful evidence before removing its remote worktree and run`, (t) => {
    const context = fixture(t, kind);
    succeeds(context.run());
    assert.equal(JSON.parse(readFileSync(join(context.localArtifacts, "result.json"), "utf8")).status, "pass");
    const copiedArtifacts = kind === "test" ? context.localArtifacts : join(context.localArtifacts, "remote");
    assert.equal(readFileSync(join(copiedArtifacts, "evidence.log"), "utf8"), "remote evidence\n");
    assert.equal(existsSync(context.remoteRun), false);
    assert.equal(existsSync(context.remoteWorktree), false);
    assert.equal(git(context.remoteRepo, "worktree", "list", "--porcelain").includes(context.remoteWorktree), false);
    assert.deepEqual(context.phases(), ["preflight", "allocate", "source-sync", "source-sync", "execute", "artifact-copy", "artifact-verify", "cleanup"]);
    assert.equal(readFileSync(join(copiedArtifacts, "Derived/Logs/Test/run.log"), "utf8"), "log\n");
    assert.equal(existsSync(join(copiedArtifacts, "Derived/Build/Products")), false);
    assert.equal(context.metadata().status, "pass");
    assert.equal(context.metadata().remoteCachesRemoved, true);
    assert.equal(context.metadata().remoteRemoved, true);
  });

  test(`${kind}.sh reports cleanup failure and retains evidence when Git cannot remove its worktree`, (t) => {
    const context = fixture(t, kind);
    const result = context.run({ FIXTURE_FAIL_WORKTREE_REMOVAL: "1" });
    assert.equal(result.error, undefined, String(result.error));
    assert.notEqual(result.status, 0, `${result.stdout}\n${result.stderr}`);
    assert.match(result.stderr, /locked/i);
    assert.equal(JSON.parse(readFileSync(join(context.localArtifacts, "result.json"), "utf8")).status, "fail");
    assert.equal(JSON.parse(readFileSync(join(context.remoteRun, "result.json"), "utf8")).status, "pass");
    assert.equal(readFileSync(join(context.remoteRun, "evidence.log"), "utf8"), "remote evidence\n");
    assert.equal(git(context.remoteWorktree, "rev-parse", "--is-inside-work-tree"), "true");
    assert.equal(git(context.remoteRepo, "worktree", "list", "--porcelain").includes(context.remoteWorktree), true);
    assert.deepEqual(context.phases(), ["preflight", "allocate", "source-sync", "source-sync", "execute", "artifact-copy", "artifact-verify", "cleanup", "cleanup"]);
    assert.deepEqual(context.remoteCaches(), []);
    assert.ok(context.remoteLogsKept());
    assert.equal(context.metadata().status, "fail");
    assert.equal(context.metadata().remoteRemoved, false);
  });
}

// A NoMac Mac that ends as FIXTURE_NOMAC says, in place of the real nomac.py.
function withNoMac(context, outcome, extraEnv = {}) {
  put(join(context.repo, "scripts/remote/nomac.py"), `
import json, os, pathlib, sys
out = pathlib.Path(sys.argv[sys.argv.index("--out") + 1])
outcome = os.environ["FIXTURE_NOMAC"]
lost_evidence = os.environ.get("FIXTURE_LOST_EVIDENCE") == "1"
assert os.environ["NOMAC_API_KEY"] == "fixture-key"
(out / "session.json").write_text(json.dumps({"failure": "no free Mac" if outcome == "unavailable" else "a file transfer failed" if lost_evidence else None}))
if outcome == "unavailable":
    sys.exit(75)
(out / "result.json").write_text(json.dumps({"schemaVersion": 2, "status": outcome, "failureSummary": "generation failed"}))
if lost_evidence:
    sys.exit(75)
(out / "evidence").mkdir()
(out / "evidence/session.log").write_text("nomac output\\n")
(out / "evidence/result.json").write_text("{}")
(out / "evidence/run-metadata.json.tmp").symlink_to(out / "outside")
`);
  put(join(context.repo, "Dependencies/GhosttyKit.Debug.xcframework/Info.plist"), "");
  put(join(context.root, "ghostty/shell-integration/zsh/ghostty-integration"), "");
  return context.run({ FIXTURE_NOMAC: outcome, NOMAC_API_KEY: "fixture-key", GHOSTTY_RESOURCES_DIR: join(context.root, "ghostty"), ...extraEnv });
}

for (const kind of ["test", "validate"]) {
  for (const outcome of ["pass", "fail"]) {
    test(`${kind}.sh keeps a ${outcome} result from NoMac and does not use the Mac mini`, (t) => {
      const context = fixture(t, kind);
      const result = withNoMac(context, outcome);
      assert.equal(result.status, outcome === "pass" ? 0 : 1, `${result.stdout}\n${result.stderr}`);
      const saved = JSON.parse(readFileSync(join(context.localArtifacts, "result.json"), "utf8"));
      assert.equal(saved.status, outcome);
      assert.equal(context.metadata().executionTarget, "nomac");
      assert.ok(!existsSync(context.env.FIXTURE_TRANSPORT_LOG));
      assert.ok(!existsSync(join(context.localArtifacts, "nomac/outside")));
    });
  }
  test(`${kind}.sh does not repeat a check on the Mac mini when only its NoMac evidence is lost`, (t) => {
    const context = fixture(t, kind);
    assert.equal(withNoMac(context, "pass", { FIXTURE_LOST_EVIDENCE: "1" }).status, 1);
    const saved = JSON.parse(readFileSync(join(context.localArtifacts, "result.json"), "utf8"));
    assert.match(saved.infrastructureFailureSummary, /a file transfer failed/);
    assert.ok(!existsSync(context.env.FIXTURE_TRANSPORT_LOG));
  });
  for (const [outcome, reason] of [["unavailable", "no free Mac"], ["setup_error", "generation failed"]]) {
    test(`${kind}.sh uses the Mac mini when NoMac ends as ${outcome}`, (t) => {
      const context = fixture(t, kind);
      succeeds(withNoMac(context, outcome));
      assert.ok(context.phases().includes("execute"));
      assert.equal(context.metadata().status, "pass");
      assert.equal(context.metadata().executionTarget, "remote");
      assert.equal(context.metadata().fallbackReason, reason);
    });
  }
}

for (const [mode, rawResult] of [["malformed", '{"status":'], ["partial", '{"status":"pass"}']]) {
  test(`validate.sh retains raw evidence and fails when result.json is ${mode}`, (t) => {
    const context = fixture(t, "validate");
    const result = context.run({ FIXTURE_RESULT_MODE: mode });
    assert.equal(result.error, undefined, String(result.error));
    assert.notEqual(result.status, 0, `${result.stdout}\n${result.stderr}`);
    assert.equal(JSON.parse(readFileSync(join(context.localArtifacts, "result.json"), "utf8")).status, "fail");
    assert.equal(readFileSync(join(context.localArtifacts, "remote/result.json"), "utf8"), rawResult);
    assert.equal(readFileSync(join(context.remoteRun, "result.json"), "utf8"), rawResult);
    assert.equal(readFileSync(join(context.remoteRun, "evidence.log"), "utf8"), "remote evidence\n");
    assert.equal(git(context.remoteWorktree, "rev-parse", "--is-inside-work-tree"), "true");
    assert.deepEqual(context.phases(), ["preflight", "allocate", "source-sync", "source-sync", "execute", "artifact-copy", "artifact-verify", "cleanup"]);
    assert.deepEqual(context.remoteCaches(), []);
    assert.ok(context.remoteLogsKept());
    assert.equal(context.metadata().status, "fail");
    assert.equal(context.metadata().remoteRemoved, false);
  });
}

test("test.sh cannot authorize remote removal from COMPLETED and a synthesized missing result", (t) => {
  const context = fixture(t, "test");
  const result = context.run({ FIXTURE_RESULT_MODE: "missing" });
  assert.equal(result.error, undefined, String(result.error));
  assert.notEqual(result.status, 0, `${result.stdout}\n${result.stderr}`);
  assert.equal(JSON.parse(readFileSync(join(context.localArtifacts, "result.json"), "utf8")).status, "fail");
  assert.equal(existsSync(join(context.localArtifacts, "COMPLETED")), true);
  assert.equal(existsSync(join(context.remoteRun, "COMPLETED")), true);
  assert.equal(existsSync(join(context.remoteRun, "result.json")), false);
  assert.equal(readFileSync(join(context.remoteRun, "evidence.log"), "utf8"), "remote evidence\n");
  assert.equal(git(context.remoteWorktree, "rev-parse", "--is-inside-work-tree"), "true");
  assert.deepEqual(context.phases(), ["preflight", "allocate", "source-sync", "source-sync", "execute", "artifact-copy", "artifact-verify", "cleanup"]);
  assert.deepEqual(context.remoteCaches(), []);
  assert.ok(context.remoteLogsKept());
  assert.equal(context.metadata().status, "fail");
  assert.equal(context.metadata().remoteRemoved, false);
});

async function until(check, ms = 15000) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (check()) return;
    await new Promise((r) => setTimeout(r, 50));
  }
  assert.fail("condition not reached");
}

for (const kind of ["test", "validate"]) {
  test(`${kind}.sh keeps a remote run going after its wrapper stops, and the same command reattaches`, { timeout: 60000 }, async (t) => {
    const context = fixture(t, kind);
    const gate = join(context.root, "gate");
    const detach = { FIXTURE_DETACH: "1", FIXTURE_GATE: gate };
    const first = context.start(detach);
    await until(() => existsSync(join(context.remoteRun, "detached.json")));
    // Toastty quitting sends TERM to the wrapper and its SSH session.
    process.kill(-first.pid, "SIGTERM");
    await first.finished;
    assert.equal(existsSync(join(context.localArtifacts, "result.json")), false);
    assert.equal(existsSync(join(context.localArtifacts, "attach.env")), true);
    assert.equal(existsSync(join(context.remoteRun, "detached-exit.json")), false);
    writeFileSync(gate, "");
    await until(() => existsSync(join(context.remoteRun, "detached-exit.json")));
    const second = context.run(detach);
    succeeds(second);
    assert.match(second.stdout + second.stderr, /Reattaching to remote run explicit-run-label/);
    assert.equal(JSON.parse(readFileSync(join(context.localArtifacts, "result.json"), "utf8")).status, "pass");
    assert.match(readFileSync(join(context.localArtifacts, "remote-stdout.log"), "utf8"), /fixture session output/);
    assert.equal(existsSync(context.remoteRun), false);
    assert.equal(context.metadata().remoteRemoved, true);
  });

  test(`${kind}.sh does not reattach to a stopped run after the source changed`, { timeout: 60000 }, async (t) => {
    const context = fixture(t, kind);
    const gate = join(context.root, "gate");
    const first = context.start({ FIXTURE_DETACH: "1", FIXTURE_GATE: gate });
    await until(() => existsSync(join(context.remoteRun, "detached.json")));
    process.kill(-first.pid, "SIGTERM");
    await first.finished;
    put(join(context.repo, "changed.txt"), "new source\n");
    const second = context.run({ FIXTURE_DETACH: "1", FIXTURE_GATE: gate });
    assert.notEqual(second.status, 0);
    assert.doesNotMatch(second.stdout + second.stderr, /Reattaching/);
    assert.match(second.stderr, /already exists/);
    // Let the earlier detached run end so that no process outlives the test.
    writeFileSync(gate, "");
    await until(() => existsSync(join(context.remoteRun, "detached-exit.json")));
  });
}

for (const kind of ["test", "validate"]) {
  test(`${kind}.sh stops without a result when only its connection drops, and a rerun reattaches`, { timeout: 90000 }, async (t) => {
    const context = fixture(t, kind);
    const gate = join(context.root, "gate"), sshPid = join(context.root, "ssh.pid");
    const first = context.start({ FIXTURE_DETACH: "1", FIXTURE_GATE: gate, FIXTURE_SSH_PID: sshPid });
    await until(() => existsSync(join(context.remoteRun, "detached.json")) && existsSync(sshPid));
    process.kill(Number(readFileSync(sshPid, "utf8")), "SIGKILL");
    assert.notEqual(await first.finished, 0);
    assert.equal(existsSync(join(context.localArtifacts, "result.json")), false);
    assert.equal(existsSync(join(context.remoteRun, "detached-exit.json")), false);
    writeFileSync(gate, "");
    const second = context.run({ FIXTURE_DETACH: "1", FIXTURE_GATE: gate });
    succeeds(second);
    assert.match(second.stdout + second.stderr, /Reattaching to remote run explicit-run-label/);
    assert.equal(JSON.parse(readFileSync(join(context.localArtifacts, "result.json"), "utf8")).status, "pass");
    assert.equal(existsSync(context.remoteRun), false);
  });
}

test("test.sh copies build caches with --full-artifacts before it removes them from a retained run", (t) => {
  const context = fixture(t, "test");
  const result = context.run({ FIXTURE_RESULT_MODE: "missing" }, ["--full-artifacts"]);
  assert.notEqual(result.status, 0);
  assert.equal(readFileSync(join(context.localArtifacts, "Derived/Build/Products/cache.bin"), "utf8"), "cache\n");
  assert.equal(readFileSync(join(context.localArtifacts, "run/Derived/ModuleCache.noindex/module.pcm"), "utf8"), "cache\n");
  assert.deepEqual(context.remoteCaches(), []);
  assert.ok(context.remoteLogsKept());
  assert.equal(git(context.remoteWorktree, "rev-parse", "--is-inside-work-tree"), "true");
});

for (const kind of ["test", "validate"]) {
  test(`${kind}.sh keeps a retained run's build caches while a process still refers to them`, { timeout: 60000 }, (t) => {
    const context = fixture(t, kind);
    const holdPid = join(context.root, "hold.pid");
    t.after(() => { try { process.kill(Number(readFileSync(holdPid, "utf8"))); } catch {} });
    const result = context.run({ FIXTURE_RESULT_MODE: kind === "test" ? "missing" : "malformed", FIXTURE_HOLD_PID: holdPid });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /a process still refers to .*; its build caches stay/);
    assert.equal(context.remoteCaches().length, 4);
    assert.equal(context.metadata().remoteCachesRemoved, false);
  });

  test(`cancel.sh removes the build caches of a started ${kind} run that no wrapper follows`, { timeout: 90000 }, async (t) => {
    const context = fixture(t, kind);
    const gate = join(context.root, "gate");
    const first = context.start({ FIXTURE_DETACH: "1", FIXTURE_GATE: gate }, ["--full-artifacts"]);
    await until(() => existsSync(join(context.remoteRun, "detached.json")) && existsSync(join(context.remoteRun, "run/Derived/Logs/Test/run.log")));
    process.kill(-first.pid, "SIGTERM");
    await first.finished;
    const failed = context.cancel({ FIXTURE_FAIL_ARTIFACT_COPY: "1" });
    assert.notEqual(failed.status, 0);
    assert.match(failed.stderr, /artifact transfer failed after partial copy/);
    assert.equal(context.remoteCaches().length, 4);
    assert.ok(existsSync(join(context.remoteWorktree, "node_modules")));
    const result = context.cancel();
    succeeds(result);
    const copy = result.stdout.match(/collecting evidence in (.+)/)[1];
    assert.equal(readFileSync(join(copy, "Derived/Build/Products/cache.bin"), "utf8"), "cache\n");
    assert.match(result.stdout, /had started; its evidence stays/);
    assert.match(result.stdout, /removed the build caches of explicit-run-label/);
    assert.deepEqual(context.remoteCaches(), []);
    assert.ok(context.remoteLogsKept());
    assert.ok(existsSync(join(context.remoteRun, "detached-exit.json")));
    assert.equal(git(context.remoteWorktree, "rev-parse", "--is-inside-work-tree"), "true");
  });

  test(`cancel.sh keeps the build caches of a started ${kind} run that keeps its remote files`, { timeout: 90000 }, async (t) => {
    const context = fixture(t, kind);
    const gate = join(context.root, "gate");
    const first = context.start({ FIXTURE_DETACH: "1", FIXTURE_GATE: gate }, ["--keep-remote"]);
    await until(() => existsSync(join(context.remoteRun, "detached.json")) && existsSync(join(context.remoteRun, "run/Derived/Logs/Test/run.log")));
    process.kill(-first.pid, "SIGTERM");
    await first.finished;
    const result = context.cancel();
    succeeds(result);
    assert.doesNotMatch(result.stdout, /removed the build caches/);
    assert.deepEqual(JSON.parse(readFileSync(join(context.remoteRun, "cache-policy.json"), "utf8")), { fullArtifacts: false, keepRemote: true });
    assert.equal(context.remoteCaches().length, 4);
  });

  for (const failedCopy of [false, true]) {
    test(`a queued ${kind} cancellation with a follower and ${failedCopy ? "failed" : "verified"} copy`, { timeout: 90000 }, async (t) => {
      const context = fixture(t, kind);
      // Occupy both workers so the real session stops inside admission.
      const root = context.env.TOASTTY_REMOTE_GUI_ROOT;
      mkdirSync(root);
      const blockers = [];
      try {
        for (const label of ["first", "second"]) {
          const ready = join(root, label);
          const worker = spawn("/usr/bin/python3", [join(context.repo, "scripts/remote/admission.py"), "run",
            "--root", root, "--resource", "compute", "--label", label, "--", "/bin/sh", "-c",
            'touch "$1" && exec sleep 60', "worker", ready], { env: context.env, stdio: "ignore" });
          blockers.push(worker);
          await until(() => existsSync(ready));
        }
        const wrapper = context.start({ FIXTURE_QUEUE: "1", FIXTURE_FAIL_ARTIFACT_COPY: failedCopy ? "1" : "0" });
        const log = join(context.remoteRun, "detached.stderr");
        await until(() => existsSync(join(context.remoteRun, "follower.lock")) && readFileSync(log, "utf8").includes("waiting for compute"));
        const cancel = context.cancel();
        succeeds(cancel);
        assert.match(cancel.stderr, /following wrapper collects/);
        assert.notEqual(await wrapper.finished, 0);
        assert.equal(existsSync(context.remoteRun), failedCopy);
        assert.equal(existsSync(context.remoteWorktree), failedCopy);
        if (failedCopy) {
          assert.ok(existsSync(join(context.remoteRun, "CANCELLED")));
          const retry = context.cancel();
          succeeds(retry);
          assert.match(retry.stdout, /never started/);
          assert.equal(existsSync(context.remoteWorktree), false);
        } else {
          const result = JSON.parse(readFileSync(join(context.localArtifacts, "result.json"), "utf8"));
          assert.match(result.failureSummary, /cancelled before it started/);
          assert.equal(context.metadata().remoteRemoved, true);
          assert.ok(context.phases().includes("artifact-verify"));
          const copy = kind === "test" ? context.localArtifacts : join(context.localArtifacts, "remote");
          assert.ok(existsSync(join(copy, "CANCELLED")));
        }
      } finally {
        for (const worker of blockers) worker.kill();
        await until(() => blockers.every((worker) => worker.exitCode !== null || worker.signalCode));
      }
    });
  }

  test(`a cancelled ${kind} run's following wrapper owns evidence copy and cleanup`, { timeout: 90000 }, async (t) => {
    const context = fixture(t, kind);
    const gate = join(context.root, "gate");
    const wrapper = context.start({ FIXTURE_DETACH: "1", FIXTURE_GATE: gate });
    await until(() => existsSync(join(context.remoteRun, "follower.lock")) && existsSync(join(context.remoteRun, "run/Derived/Logs/Test/run.log")));
    await new Promise((r) => setTimeout(r, 500));
    const result = context.cancel();
    succeeds(result);
    assert.match(result.stderr, /following wrapper collects/);
    assert.notEqual(await wrapper.finished, 0);
    assert.ok(context.phases().includes("artifact-verify"));
    assert.deepEqual(context.remoteCaches(), []);
    assert.ok(context.remoteLogsKept());
    const copied = kind === "test" ? context.localArtifacts : join(context.localArtifacts, "remote");
    assert.ok(existsSync(join(copied, "detached.stdout")));
  });
}
