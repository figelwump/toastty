import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import { realpathSync } from "node:fs";

// Real processes and flock leases, with no Xcode, app, SSH or provider calls.
const helper = fileURLToPath(new URL("../../scripts/remote/admission.py", import.meta.url));
function fixture(t) {
  const root = mkdtempSync(join(tmpdir(), "toastty-admission-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  return root;
}
function status(root) {
  const p = spawnSync("python3", [helper, "status", "--root", root], { encoding: "utf8" });
  assert.equal(p.status, 0, p.stderr);
  return JSON.parse(p.stdout);
}
function run(root, label, resource, options = [], command = ["python3", "-c", "import time; time.sleep(30)"]) {
  const child = spawn("python3", [helper, "run", "--root", root, "--label", label, "--resource", resource, "--timeout", "8", ...options, "--", ...command]);
  let stderr = "";
  child.stderr.on("data", (d) => { stderr += d; });
  child.finished = new Promise((resolve) => child.on("exit", (code, signal) => resolve({ code, signal, stderr })));
  return child;
}
async function until(check) {
  const end = Date.now() + 7000;
  while (Date.now() < end) {
    if (check()) return;
    await new Promise((r) => setTimeout(r, 40));
  }
  assert.fail("Admission state did not reach the expected condition");
}
async function stop(child) { child.kill("SIGTERM"); await child.finished; }

test("status is read-only, including before the first request", (t) => {
  const root = fixture(t);
  assert.deepEqual(status(root).running, []);
  assert.equal(existsSync(join(root, ".admission")), false);
});

test("status reports first-writer initialization without creating its lock", (t) => {
  const root = fixture(t);
  mkdirSync(join(root, ".admission"));
  assert.equal(status(root).initializing, true);
  assert.equal(existsSync(join(root, ".admission", "state.lock")), false);
});

test("killing metadata publication leaves the previous complete request readable", async (t) => {
  const root = fixture(t), ready = join(root, "publication-paused");
  const code = `
import importlib.util,os,pathlib,fcntl,sys,time
spec=importlib.util.spec_from_file_location('admission',sys.argv[1]);m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)
root=pathlib.Path(sys.argv[2]).resolve();state=root/'.admission';m.directory(state);m.directory(state/'requests')
path=state/'requests'/'interrupted.json';fd=m.safe_open(path.with_suffix('.lease'),os.O_CREAT|os.O_EXCL|os.O_RDWR);fcntl.flock(fd,fcntl.LOCK_EX)
row={'id':'interrupted','label':'interrupted','resource':'desktop','pid':os.getpid(),'queuedAt':time.time(),'state':'waiting'}
with m.guard(state):m.write_request(path,row)
def pause(self,target):
 pathlib.Path(sys.argv[3]).touch();time.sleep(30)
pathlib.Path.replace=pause
with m.guard(state):
 row['state']='running';m.write_request(path,row)
`;
  const child = spawn("python3", ["-c", code, helper, root, ready]);
  const finished = new Promise((r) => child.on("exit", r));
  t.after(() => child.kill("SIGKILL"));
  await until(() => existsSync(ready));
  child.kill("SIGKILL"); await finished;
  assert.deepEqual(status(root).running, []);
  const next = run(root, "after-crash", "desktop", [], ["true"]);
  assert.equal((await next.finished).code, 0);
});

test("a closed caller output channel stops an admitted quiet command", async (t) => {
  const root = fixture(t), pidPath = join(root, "pid");
  const child = run(root, "disconnected", "compute", [], ["python3", "-c", "import os,pathlib,sys,time; pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); time.sleep(30)", pidPath]);
  await until(() => existsSync(pidPath));
  child.stderr.destroy();
  assert.equal((await child.finished).code, 141);
  assert.equal(status(root).running.length, 0);
});

test("two compute workers overlap; a third waits and records actual queue time", async (t) => {
  const root = fixture(t);
  const a = run(root, "compute-a", "compute"), b = run(root, "compute-b", "compute");
  t.after(async () => { await stop(a); await stop(b); });
  await until(() => status(root).running.length === 2);
  const report = join(root, "third-report.json");
  const c = run(root, "compute-c", "compute", ["--report", report], ["python3", "-c", "print('done')"]);
  await until(() => status(root).waiting.length === 1);
  await stop(a);
  assert.equal((await c.finished).code, 0);
  const evidence = JSON.parse(readFileSync(report, "utf8"));
  assert.equal(evidence.resource, "compute");
  assert.ok(evidence.queueSeconds > 0);
  assert.equal(evidence.exitCode, 0);
});

test("desktop ownership is exclusive without blocking an eligible compute worker", async (t) => {
  const root = fixture(t);
  const a = run(root, "desktop-a", "desktop");
  await until(() => status(root).running.length === 1);
  const b = run(root, "desktop-b", "desktop");
  await until(() => status(root).waiting.length === 1);
  const c = run(root, "compute", "compute");
  t.after(async () => { await stop(a); await stop(b); await stop(c); });
  await until(() => status(root).running.length === 2);
  assert.deepEqual(status(root).running.map((x) => x.label).sort(), ["compute", "desktop-a"]);
  await stop(a);
  await until(() => status(root).running.some((x) => x.label === "desktop-b"));
});

test("queue timeout and cancellation never start the waiting command", async (t) => {
  const root = fixture(t);
  const a = run(root, "desktop-owner", "desktop");
  t.after(() => stop(a));
  await until(() => status(root).running.length === 1);
  const sentinel = join(root, "must-not-run");
  const command = ["python3", "-c", "import pathlib,sys; pathlib.Path(sys.argv[1]).touch()", sentinel];
  const b = run(root, "timeout", "desktop", ["--timeout", "0.2"], command);
  assert.equal((await b.finished).code, 75);
  assert.equal(existsSync(sentinel), false);
  const c = run(root, "cancelled", "desktop", [], command);
  await until(() => status(root).waiting.some((x) => x.label === "cancelled"));
  await stop(c);
  assert.equal(existsSync(sentinel), false);
  assert.equal(status(root).waiting.length, 0);
});

test("a surviving command retains its lease after the supervisor is killed", async (t) => {
  const root = fixture(t), pidPath = join(root, "child.pid");
  const a = run(root, "survivor", "desktop", [], ["python3", "-c", "import os,pathlib,sys,time; pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); time.sleep(30)", pidPath]);
  await until(() => existsSync(pidPath));
  const pid = Number(readFileSync(pidPath, "utf8"));
  t.after(() => { try { process.kill(pid, "SIGKILL"); } catch {} });
  a.kill("SIGKILL"); await a.finished;
  assert.equal(status(root).running.length, 1);
  const b = run(root, "cannot-overlap", "desktop", ["--timeout", "0.2"], ["true"]);
  assert.equal((await b.finished).code, 75);
  process.kill(pid, "SIGKILL");
  await until(() => status(root).running.length === 0);
});

test("unconfirmed GUI cleanup blocks desktop reuse until the owner's marker is removed", async (t) => {
  const root = fixture(t), marker = join(root, "desktop-active");
  const a = run(root, "unclean", "desktop", ["--release-marker", marker], ["python3", "-c", "import pathlib,sys; pathlib.Path(sys.argv[1]).touch()", marker]);
  assert.notEqual((await a.finished).code, 0);
  assert.equal(status(root).blocked.length, 1);
  const b = run(root, "blocked", "desktop", ["--timeout", "0.2"], ["true"]);
  assert.equal((await b.finished).code, 75);
  rmSync(marker);
  const c = run(root, "clean-again", "desktop", [], ["true"]);
  assert.equal((await c.finished).code, 0);
});

test("a child lease is not hidden when its direct wrapper exits on TERM", async (t) => {
  const root = fixture(t), childPid = join(root, "grandchild.pid");
  const leaf = "import os,pathlib,signal,sys,time; signal.signal(signal.SIGTERM,signal.SIG_IGN); pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); time.sleep(30)";
  const wrapper = "import subprocess,sys,time; subprocess.Popen([sys.executable,'-c',sys.argv[1],sys.argv[2]],close_fds=False); time.sleep(30)";
  const a = run(root, "wrapper", "desktop", [], ["python3", "-c", wrapper, leaf, childPid]);
  await until(() => existsSync(childPid));
  const pid = Number(readFileSync(childPid, "utf8"));
  t.after(() => { try { process.kill(pid, "SIGKILL"); } catch {} });
  await stop(a);
  assert.equal(status(root).running.length, 1);
  const b = run(root, "still-owned", "desktop", ["--timeout", "0.2"], ["true"]);
  assert.equal((await b.finished).code, 75);
  process.kill(pid, "SIGKILL");
  await until(() => status(root).running.length === 0);
});

test("runtime timeout stops the owned command and reports failure", async (t) => {
  const root = fixture(t), report = join(root, "report.json");
  const a = run(root, "runtime-timeout", "compute", ["--runtime-timeout", "0.2", "--report", report]);
  assert.equal((await a.finished).code, 124);
  assert.equal(JSON.parse(readFileSync(report, "utf8")).exitCode, 124);
  assert.equal(status(root).running.length, 0);
});

test("invalid state and out-of-root marker paths fail before a command runs", async (t) => {
  const root = fixture(t), sentinel = join(root, "sentinel");
  const a = run(root, "outside", "desktop", ["--release-marker", join(root, "..", "outside")], ["touch", sentinel]);
  assert.notEqual((await a.finished).code, 0);
  assert.equal(existsSync(sentinel), false);
  // Corrupt live metadata cannot silently turn an active desktop into idle.
  const b = run(root, "owner", "desktop"); t.after(() => stop(b));
  await until(() => status(root).running.length === 1);
  const request = status(root).running[0];
  writeFileSync(join(root, ".admission", "requests", `${request.id}.json`), "{");
  const c = run(root, "corrupt", "desktop", [], ["touch", sentinel]);
  assert.notEqual((await c.finished).code, 0);
  assert.equal(existsSync(sentinel), false);
});

test("compute work leaves the last free slot to desktop work while the desktop is free", async (t) => {
  const root = fixture(t);
  const a = run(root, "compute-a", "compute"), b = run(root, "compute-b", "compute");
  await until(() => status(root).running.length === 2);
  const c = run(root, "compute-c", "compute");
  await until(() => status(root).waiting.length === 1);
  const d = run(root, "desktop-d", "desktop");
  t.after(async () => { for (const x of [a, b, c, d]) await stop(x); });
  await until(() => status(root).waiting.length === 2);
  await stop(a);
  await until(() => status(root).running.some((x) => x.label === "desktop-d"));
  assert.deepEqual(status(root).running.map((x) => x.label).sort(), ["compute-b", "desktop-d"]);
  assert.deepEqual(status(root).waiting.map((x) => x.label), ["compute-c"]);
});

test("a build admitted as compute frees its slot while it waits for the desktop", async (t) => {
  const root = fixture(t), report = join(root, "report.json"), tested = join(root, "tested");
  const owner = run(root, "desktop-owner", "desktop");
  await until(() => status(root).running.length === 1);
  const build = run(root, "build-then-test", "compute", ["--report", report],
    ["bash", "-c", 'python3 "$1" acquire-desktop --root "$2" && touch "$3"', "-", helper, root, tested]);
  await until(() => status(root).waiting.some((x) => x.label === "build-then-test" && x.resource === "desktop"));
  // The waiting build holds no slot: other compute work can run.
  const other = run(root, "other-compute", "compute");
  t.after(async () => { await stop(owner); await stop(other); await stop(build); });
  await until(() => status(root).running.some((x) => x.label === "other-compute"));
  assert.equal(existsSync(tested), false);
  await stop(owner);
  assert.equal((await build.finished).code, 0);
  assert.equal(existsSync(tested), true);
  const evidence = JSON.parse(readFileSync(report, "utf8"));
  assert.equal(evidence.resource, "desktop");
  assert.equal(evidence.state, "finished");
  assert.ok(evidence.desktopQueueSeconds > 0);
  assert.equal(typeof evidence.buildSeconds, "number");
});

function admission(...args) {
  const p = spawnSync("python3", [helper, ...args], { encoding: "utf8" });
  return { code: p.status, stdout: p.stdout, stderr: p.stderr };
}
function follower(root, dir) {
  const child = spawn("python3", [helper, "follow", "--root", root, "--dir", dir]);
  let stdout = "";
  child.stdout.on("data", (d) => { stdout += d; });
  child.finished = new Promise((resolve) => child.on("exit", (code, signal) => resolve({ code, signal, get stdout() { return stdout; } })));
  child.output = () => stdout;
  return child;
}
function probe(root, dir) { return JSON.parse(admission("probe", "--root", root, "--dir", dir).stdout); }

test("a detached run survives its follower, accepts a new follower and stops on cancel", async (t) => {
  const root = fixture(t), dir = join(root, "runs", "detached-run");
  mkdirSync(dir, { recursive: true });
  const script = "trap 'echo stopping; exit 143' TERM; echo hello; while :; do sleep 0.1; done";
  assert.equal(admission("detach", "--root", root, "--dir", dir, "--", "bash", "-c", script).code, 0);
  t.after(() => admission("cancel", "--root", root, "--label", "detached-run"));
  const first = follower(root, dir);
  await until(() => first.output().includes("hello"));
  first.kill("SIGKILL"); await first.finished;
  await until(() => probe(root, dir).followed === false);
  assert.equal(probe(root, dir).running, true);
  const second = follower(root, dir);
  await until(() => second.output().includes("hello"));
  assert.equal(probe(root, dir).followed, true);
  assert.equal(admission("cancel", "--root", root, "--label", "detached-run").code, 0);
  const result = await second.finished;
  assert.equal(result.code, 143);
  assert.match(result.stdout, /stopping/);
  assert.deepEqual({ ...probe(root, dir), running: undefined }, { detached: true, exists: true, finished: true, running: undefined, followed: false, cancelled: true, exitCode: 143 });
  assert.equal(admission("follow", "--root", root, "--dir", join(root, "runs")).code, 69);
});

test("a detached run that nobody follows gives up waiting and never starts", async (t) => {
  const root = fixture(t), dir = join(root, "runs", "orphan"), sentinel = join(root, "must-not-run");
  mkdirSync(dir, { recursive: true });
  const owner = run(root, "desktop-owner", "desktop");
  t.after(() => stop(owner));
  await until(() => status(root).running.length === 1);
  assert.equal(admission("detach", "--root", root, "--dir", dir, "--", "python3", helper, "run", "--root", root,
    "--label", "orphan", "--resource", "desktop", "--timeout", "30", "--orphan-timeout", "0.5", "--", "touch", sentinel).code, 0);
  await until(() => probe(root, dir).finished === true);
  assert.equal(probe(root, dir).exitCode, 76);
  assert.equal(existsSync(sentinel), false);
  assert.equal(status(root).waiting.length, 0);
});

test("a leftover desktop marker is released once no process refers to its run", async (t) => {
  const root = fixture(t), runDir = join(root, "test-runs", "ended"), marker = join(runDir, "desktop-active");
  mkdirSync(runDir, { recursive: true });
  const a = run(root, "ended", "desktop", ["--release-marker", marker], ["python3", "-c", "import pathlib,sys; pathlib.Path(sys.argv[1]).touch()", marker]);
  assert.notEqual((await a.finished).code, 0);
  const [blocked] = status(root).blocked;
  const requestPath = join(root, ".admission", "requests", `${blocked.id}.json`);
  // A process that still refers to the run folder keeps the reservation.
  const holder = spawn("python3", ["-c", "import time; time.sleep(30)", join(runDir, "Derived")]);
  t.after(() => holder.kill("SIGKILL"));
  const old = { ...JSON.parse(readFileSync(requestPath, "utf8")), blockedAt: Date.now() / 1000 - 600 };
  writeFileSync(requestPath, JSON.stringify(old));
  const waiting = run(root, "still-blocked", "desktop", ["--timeout", "1"], ["true"]);
  assert.equal((await waiting.finished).code, 75);
  assert.equal(existsSync(marker), true);
  holder.kill("SIGKILL");
  await new Promise((r) => holder.on("exit", r));
  const next = run(root, "after-release", "desktop", [], ["true"]);
  assert.equal((await next.finished).code, 0);
  assert.equal(existsSync(marker), false);
  assert.equal(JSON.parse(readFileSync(join(runDir, "DESKTOP_RELEASED"), "utf8")).label, "ended");
  // Status itself never releases anything.
  assert.equal(status(root).blocked.length, 0);
});

test("status does not release a leftover marker", async (t) => {
  const root = fixture(t), runDir = join(root, "test-runs", "ended"), marker = join(runDir, "desktop-active");
  mkdirSync(runDir, { recursive: true });
  const a = run(root, "ended", "desktop", ["--release-marker", marker], ["python3", "-c", "import pathlib,sys; pathlib.Path(sys.argv[1]).touch()", marker]);
  await a.finished;
  const [blocked] = status(root).blocked;
  const requestPath = join(root, ".admission", "requests", `${blocked.id}.json`);
  writeFileSync(requestPath, JSON.stringify({ ...JSON.parse(readFileSync(requestPath, "utf8")), blockedAt: 0 }));
  assert.equal(status(root).blocked.length, 1);
  assert.equal(existsSync(marker), true);
});

function fakePS(root) {
  const bin = join(root, "bin"), listing = join(bin, "listing");
  mkdirSync(bin);
  // Only this child PATH sees the fixture. The byte never appears in argv.
  writeFileSync(join(bin, "ps"), String.raw`#!/bin/sh
case "$*" in
  '-axww -o pid=,command=') exec /bin/cat "$(/usr/bin/dirname "$0")/listing" ;;
  '-o lstart= -p 4242')
    printf 'Mon Jan  4 12:00:00 2027\n'
    printf 'ps: diagnostic with byte \377\n' >&2 ;;
  *) exit 2 ;;
esac
`, { mode: 0o700 });
  const env = { ...process.env, PATH: `${bin}:${process.env.PATH}`, LC_ALL: "C", PYTHONUTF8: "0" };
  return {
    list: (rows) => writeFileSync(listing, Buffer.concat(rows.map((row) => Buffer.from(row)))),
    call: (action, ...args) => spawnSync("python3", [helper, action, "--root", root, ...args], { encoding: "utf8", env, timeout: 5000 }),
  };
}

test("invalid UTF-8 in ps output preserves legacy jobs and allows an idle queue to admit work", (t) => {
  const root = join(realpathSync(fixture(t)), "queue-é");
  mkdirSync(root);
  const ps = fakePS(root);
  const unrelated = ["  4241 /bin/other ", [0xff], "\n"];
  ps.list([...unrelated, `  4242 /Applications/Xcode.app/usr/bin/xcodebuild -derivedDataPath ${root}/test-runs/legacy/Derived `, [0xff], "\n"]);
  const busy = ps.call("status");
  assert.equal(busy.status, 0, busy.stderr);
  assert.deepEqual(JSON.parse(busy.stdout).running.map(({ label, pid }) => [label, pid]), [["legacy", 4242]]);

  ps.list(unrelated);
  const sentinel = join(root, "admitted");
  const run = ps.call("run", "--label", "idle", "--resource", "desktop", "--", "touch", sentinel);
  assert.equal(run.status, 0, run.stderr);
  assert.equal(existsSync(sentinel), true);
});

test("invalid UTF-8 in ps output preserves and releases leftover desktop reservations", async (t) => {
  const root = realpathSync(fixture(t)), runDir = join(root, "test-runs", "ended"), marker = join(runDir, "desktop-active");
  mkdirSync(runDir, { recursive: true });
  const setup = run(root, "ended", "desktop", ["--release-marker", marker], ["touch", marker]);
  await setup.finished;
  const [blocked] = status(root).blocked;
  const requestPath = join(root, ".admission", "requests", `${blocked.id}.json`);
  writeFileSync(requestPath, JSON.stringify({ ...JSON.parse(readFileSync(requestPath, "utf8")), blockedAt: 0 }));

  const ps = fakePS(root);
  ps.list(["  4242 /bin/other ", [0xff], ` ${runDir}/Derived\n`]);
  const waiting = ps.call("run", "--label", "still-blocked", "--resource", "desktop", "--timeout", "1", "--", "true");
  assert.equal(waiting.status, 75, waiting.stderr);
  assert.equal(existsSync(marker), true);

  ps.list([`  4242 /bin/other ${runDir}`, [0xff], "\n"]);
  const next = ps.call("run", "--label", "after-release", "--resource", "desktop", "--", "true");
  assert.equal(next.status, 0, next.stderr);
  assert.equal(existsSync(marker), false);
  assert.equal(JSON.parse(readFileSync(join(runDir, "DESKTOP_RELEASED"), "utf8")).label, "ended");
});

test("invalid UTF-8 in ps diagnostics preserves detached process identity", (t) => {
  const root = fixture(t), dir = join(root, "runs", "detached");
  mkdirSync(dir, { recursive: true });
  const ps = fakePS(root);
  for (const [start, running] of [["Mon Jan  4 12:00:00 2027", true], ["Mon Jan  4 12:00:01 2027", false]]) {
    writeFileSync(join(dir, "detached.json"), JSON.stringify({ pid: 4242, start }));
    const probe = ps.call("probe", "--dir", dir);
    assert.equal(probe.status, 0, probe.stderr);
    assert.equal(JSON.parse(probe.stdout).running, running);
  }
});
