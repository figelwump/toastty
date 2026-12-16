#!/usr/bin/env python3
"""Closing task spaces on Linux: merge cleanup at once, and no freeze.

Runs toastty-linux on its own private GDK Broadway display (never the user's
session) with a throwaway home, a fake `claude` agent and a fake `gh`, and
checks two things:

1. merge: a task in a worktree has a pull request; the agent runs
   `toastty task merge`. As soon as its turn ends, Toastty closes the task
   space (no 24-hour hold on Linux), removes the worktree and both branches,
   ends the agent and the terminals' processes, and frees their Ghostty
   surfaces (their renderer threads end). The app answers its socket
   throughout.
2. close-many: many task spaces, each with terminals that change their
   title every 50 ms as an agent's spinner does (each change is a message to
   Ghostty's app mailbox), are closed one after another. The app must answer its socket after each close, and every
   closed terminal's renderer thread must end. Before libghostty patch 0010,
   freeing such a terminal joined a thread that waited forever for room in
   the mailbox only the blocked main thread drains: Toastty froze.

Build first:
  linux/ghostty/build-libghostty.sh
  scripts/linux/build.sh --product toastty-linux --product toastty
Usage:
  scripts/linux/e2e-task-close-cleanup.py [--phase merge|close-many|all]
      [--workspaces N] [--terminals N] [--out DIR]
Exit status 0 when every check passes. Evidence (JSON, screenshots, the app
log, and thread stacks if the app freezes) goes to --out, by default
artifacts/manual/linux-task-close/.
"""

import argparse
import ctypes
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import uuid

REPO = Path(__file__).resolve().parents[2]
SLUG = 'toastty-check/project'

# Serves `gh` for the pull requests in the state file next to it.
FAKE_GH = r'''#!/usr/bin/env python3
import json, os, subprocess, sys
path = open(os.path.join(os.path.dirname(os.path.realpath(__file__)), "state-path")).read().strip()
state = json.load(open(path))
args = sys.argv[1:]
with open(path + ".log", "a") as log:
    log.write(json.dumps(args) + "\n")
def save():
    json.dump(state, open(path, "w"))
def number_of(value):
    return value.rstrip("/").split("/")[-1]
def view(pr):
    checks = [{"name": "CI gate", "status": "COMPLETED", "conclusion": "SUCCESS"}]
    return {"number": int(pr["number"]), "state": pr["state"], "isDraft": False, "headRefName": pr["branch"],
            "headRefOid": pr["head"], "baseRefName": "main", "isCrossRepository": False, "mergeable": "MERGEABLE",
            "mergeStateStatus": "CLEAN", "statusCheckRollup": checks,
            "url": f"https://github.com/%s/pull/{pr['number']}" % state["slug"], "body": "",
            "title": "Change", "reviewDecision": None, "reviews": [], "comments": [],
            "mergeCommit": {"oid": pr["head"]} if pr["state"] == "MERGED" else None, "autoMergeRequest": None}
if args[:2] == ["repo", "view"]:
    print(json.dumps({"nameWithOwner": state["slug"], "defaultBranchRef": {"name": "main"}, "mergeCommitAllowed": True}))
elif args[:2] == ["pr", "view"]:
    pr = state["prs"][number_of(args[2])]
    out = view(pr)
    if "--jq" in args:
        print(out[args[args.index("--jq") + 1].lstrip(".")])
    else:
        print(json.dumps(out))
elif args[:2] == ["api", "--method"] and args[2] == "PUT":
    number = args[3].split("/")[-2]
    pr = state["prs"][number]
    sha = next(a.split("=", 1)[1] for a in args if a.startswith("sha="))
    if sha != pr["head"]:
        sys.exit("merge refused")
    subprocess.run(["git", "-C", state["project"], "push", "--quiet", "origin", f"{sha}:refs/heads/main"], check=True)
    pr["state"] = "MERGED"
    save()
    print(json.dumps({"merged": True, "sha": sha}))
elif args[:2] == ["api", "graphql"] or args[:1] == ["api"]:
    print("{}")
elif args[:2] == ["pr", "close"]:
    state["prs"][number_of(args[2])]["state"] = "CLOSED"
    save()
elif args[:2] == ["auth", "status"]:
    print("Logged in to github.com")
else:
    sys.exit(f"unexpected gh call: {args}")
'''

# A fake Claude: reports its turns through Toastty's hook CLI, as Claude
# Code does, and runs `toastty task merge` when the merge prompt arrives.
FAKE_AGENT = r'''#!/bin/bash
dir="$(dirname "$(realpath "$0")")/.."
out="$dir/agent-$TOASTTY_SESSION_ID.log"
echo "pid=$$ cwd=$PWD args: $*" >> "$out"
echo "$$" > "$dir/agent-$TOASTTY_SESSION_ID.pid"
hook() {
  printf '{"hook_event_name":"%s","prompt":"check","session_id":"native-%s"}' "$1" "$TOASTTY_SESSION_ID" \
    | "$TOASTTY_CLI_PATH" session ingest-agent-event --source claude-hooks >> "$out" 2>&1
}
hook UserPromptSubmit
echo "READY $TOASTTY_SESSION_ID"
hook Stop
while IFS= read -r line; do
  echo "got: $line" >> "$out"
  case "$line" in
  *MERGE-NOW*)
    hook UserPromptSubmit
    "$TOASTTY_CLI_PATH" --json task merge >> "$out" 2>&1
    echo "merge exit=$?" >> "$out"
    echo "MERGE-REQUESTED"
    sleep 1
    hook Stop
    ;;
  esac
done
'''

# What the busy terminals run. Each title change is a message to Ghostty's
# app mailbox (64 slots), which only the main thread drains; an agent's
# spinner sets the title several times a second, in hidden terminals too.
LOADS = {
    # Each loop ends when its write fails, as it does once the terminal's pty
    # is gone, so no shell outlives its terminal. Plain bash: the test sets
    # SHELL=/bin/bash.
    'output': "while echo $RANDOM $RANDOM $RANDOM $RANDOM; do :; done",
    'titles': "while printf '\\033]0;t%s\\007' $RANDOM; do :; done",
    # A title change every 50 ms, as an agent's spinner sets it.
    'agent-titles': "while printf '\\033]0;* working %s\\007' $RANDOM; do sleep 0.05; done",
}
FLOOD = LOADS['agent-titles']


class Failure(Exception):
    pass


def require(condition, message):
    if not condition:
        raise Failure(message)


def wait_for(what, probe, timeout=60, interval=0.25):
    deadline = time.time() + timeout
    while True:
        value = probe()
        if value:
            return value
        if time.time() > deadline:
            raise Failure(f'Timed out waiting for {what}')
        time.sleep(interval)


def allow_any_tracer():
    """Lets gdb attach to the app for stacks if it freezes (Yama scope 1)."""
    try:
        libc = ctypes.CDLL('libc.so.6', use_errno=True)
        libc.prctl(0x59616d61, ctypes.c_ulong(-1 & 0xFFFFFFFFFFFFFFFF), 0, 0, 0)
    except OSError:
        pass


class App:
    def __init__(self, binary, cli, environment, socket_path, log_path, cwd):
        self.cli, self.environment, self.socket_path = cli, environment, socket_path
        self.log = open(log_path, 'a')
        self.process = subprocess.Popen([str(binary)], env=environment, cwd=cwd,
                                        stdout=self.log, stderr=subprocess.STDOUT,
                                        preexec_fn=allow_any_tracer)
        self.pid = self.process.pid

    def request(self, command, payload, timeout=15):
        envelope = dict(protocolVersion='1.0', kind='request', requestID=str(uuid.uuid4()),
                        command=command, payload=payload)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
            connection.settimeout(timeout)
            connection.connect(self.socket_path)
            connection.sendall(json.dumps(envelope).encode() + b'\n')
            data = b''
            while b'\n' not in data:
                chunk = connection.recv(1 << 20)
                if not chunk:
                    break
                data += chunk
        return json.loads(data)

    def query(self, query_id, timeout=15, **args):
        response = self.request('app_control.run_query', dict(id=query_id, args=args), timeout)
        require(response.get('ok'), f'{query_id} failed: {response}')
        return response['result']

    def action(self, action_id, timeout=15, **args):
        response = self.request('app_control.run_action', dict(id=action_id, args=args), timeout)
        require(response.get('ok'), f'{action_id} failed: {response}')
        return response.get('result')

    def run_cli(self, *arguments, timeout=120):
        result = subprocess.run([str(self.cli), '--json', '--socket-path', self.socket_path, *arguments],
                                env=self.environment, capture_output=True, text=True, timeout=timeout)
        return result.returncode, result.stdout, result.stderr

    def cli_result(self, *arguments, timeout=120):
        code, out, err = self.run_cli(*arguments, timeout=timeout)
        require(code == 0, f'{" ".join(arguments[:3])} failed ({code}): {out} {err}')
        return json.loads(out)['result']

    def ping(self, timeout=5.0):
        """Seconds the main thread took to answer, or None if it did not."""
        started = time.monotonic()
        try:
            self.query('workspace.list', timeout=timeout)
        except (OSError, socket.timeout, Failure, json.JSONDecodeError):
            return None
        return time.monotonic() - started

    def threads(self):
        names = {}
        for task in Path(f'/proc/{self.pid}/task').iterdir():
            try:
                name = (task / 'comm').read_text().strip()
            except OSError:
                continue
            names[name] = names.get(name, 0) + 1
        return names

    def rss_mb(self):
        for line in Path(f'/proc/{self.pid}/status').read_text().splitlines():
            if line.startswith('VmRSS:'):
                return int(line.split()[1]) // 1024
        return None

    def descendants(self):
        children, frontier = set(), [self.pid]
        while frontier:
            pid = frontier.pop()
            for task in Path(f'/proc/{pid}/task').glob('*'):
                try:
                    found = (task / 'children').read_text().split()
                except OSError:
                    continue
                for child in map(int, found):
                    if child not in children:
                        children.add(child)
                        frontier.append(child)
        return children

    def stacks(self, path):
        """Records every thread's kernel wait and, with gdb, the main thread's stack."""
        lines = []
        for task in sorted(Path(f'/proc/{self.pid}/task').iterdir(), key=lambda p: int(p.name)):
            try:
                lines.append(f"{task.name} {(task / 'comm').read_text().strip()} {(task / 'wchan').read_text().strip()}")
            except OSError:
                pass
        gdb = shutil.which('gdb')
        if gdb:
            result = subprocess.run([gdb, '-batch', '-p', str(self.pid), '-ex', 'set pagination off',
                                     '-ex', 'thread 1', '-ex', 'bt 40', '-ex', 'info threads'],
                                    capture_output=True, text=True, timeout=120)
            lines += ['', '== gdb ==', result.stdout, result.stderr]
        Path(path).write_text('\n'.join(lines))

    def stop(self):
        if self.process.poll() is None:
            self.process.send_signal(signal.SIGTERM)
            try:
                self.process.wait(timeout=15)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=15)
        self.log.close()


def stop_process_groups(pids):
    """Kills each process and its process group (a terminal's shell leads one)."""
    own = os.getpgrp()
    for pid in pids:
        try:
            group = os.getpgid(pid)
            if group != own:
                os.killpg(group, signal.SIGKILL)
            os.kill(pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass


def panel_ids(snapshot):
    """The terminals of the workspace's selected tab."""
    return [slot['panelID'] for slot in snapshot.get('slotMappings', []) if slot.get('panelKind') == 'terminal']


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--phase', choices=('merge', 'close-many', 'all'), default='all')
    parser.add_argument('--workspaces', type=int, default=14)
    parser.add_argument('--terminals', type=int, default=3, help='terminals per closed workspace')
    parser.add_argument('--visible-busy', type=int, default=4,
                        help='busy terminals in the shown workspace while the others close')
    parser.add_argument('--out', default=str(REPO / 'artifacts/manual/linux-task-close'))
    parser.add_argument('--bin', default=os.environ.get('TOASTTY_LINUX_E2E_BIN', str(REPO / 'linux/.build/debug')))
    parser.add_argument('--label', default='run')
    parser.add_argument('--load', choices=sorted(LOADS), default='agent-titles',
                        help='what the busy terminals run (default: a title change every 50 ms)')
    options = parser.parse_args()
    global FLOOD
    FLOOD = LOADS[options.load]

    out = Path(options.out) / options.label
    out.mkdir(parents=True, exist_ok=True)
    binary, cli = Path(options.bin) / 'toastty-linux', Path(options.bin) / 'toastty'
    require(binary.is_file() and cli.is_file(), f'Build first: no {binary} or {cli}')

    runtime_dir = os.environ.get('XDG_RUNTIME_DIR') or tempfile.gettempdir()
    work = Path(tempfile.mkdtemp(prefix='ttclose.', dir=runtime_dir))
    home, rt, fake_bin = work / 'home', work / 'rt', work / 'bin'
    for directory in (home / '.toastty', rt, fake_bin):
        directory.mkdir(parents=True)
    rt.chmod(0o700)
    socket_path = str(work / 's.sock')
    display = 180 + (os.getpid() % 20)

    origin, project = work / 'origin.git', work / 'project'

    def git(*arguments, cwd=project):
        return subprocess.run(['git', '-C', str(cwd), *arguments], check=True,
                              capture_output=True, text=True).stdout.strip()

    subprocess.run(['git', 'init', '-q', '--bare', '-b', 'main', str(origin)], check=True)
    subprocess.run(['git', 'clone', '-q', str(origin), str(project)], check=True, capture_output=True)
    git('config', 'user.name', 'Close Check')
    git('config', 'user.email', 'close-check@example.invalid')
    (project / 'README.md').write_text('close check\n')
    git('add', '.')
    git('commit', '-q', '-m', 'base')
    git('push', '-q', 'origin', 'main')

    gh_state = work / 'gh-state.json'
    gh_state.write_text(json.dumps(dict(slug=SLUG, project=str(project), prs={})))
    (fake_bin / 'gh').write_text(FAKE_GH)
    (fake_bin / 'state-path').write_text(str(gh_state))
    (fake_bin / 'claude').write_text(FAKE_AGENT)
    for name in ('gh', 'claude'):
        (fake_bin / name).chmod(0o755)
    (home / '.toastty/agents.toml').write_text(
        f'[claude]\ndisplayName = "Fake Claude"\nargv = ["{fake_bin}/claude"]\n')
    (home / '.toastty/tasks.toml').write_text(
        f'[defaults]\nagent = "claude"\n\n[workspace.{json.dumps(str(project))}]\nmerge_prompt = "MERGE-NOW"\n')
    (home / '.profile').write_text(f'export PATH="{fake_bin}:$PATH"\n')
    (home / '.bashrc').write_text(f'export PATH="{fake_bin}:$PATH"\n')
    (home / '.zshenv').write_text(f'export PATH="{fake_bin}:$PATH"\n')

    environment = dict(
        PATH=f'{fake_bin}:/usr/local/bin:/usr/bin:/bin', HOME=str(home), CFFIXED_USER_HOME=str(home),
        XDG_RUNTIME_DIR=str(rt), XDG_CONFIG_HOME=str(home / '.config'), XDG_STATE_HOME=str(home / '.local/state'),
        XDG_DATA_HOME=str(home / '.local/share'), XDG_CACHE_HOME=str(home / '.cache'), SHELL='/bin/bash',
        TERM='xterm-256color', LANG='C.UTF-8', GDK_BACKEND='broadway', BROADWAY_DISPLAY=f':{display}',
        GTK_A11Y='none', NO_AT_BRIDGE='1', GDK_DEBUG='no-portals', GSETTINGS_BACKEND='memory',
        TOASTTY_LINUX_NON_UNIQUE='1', TOASTTY_SOCKET_PATH=socket_path, TOASTTY_WORKSPACE_SYNOPSIS_COMMAND='off',
        TOASTTY_RUNTIME_HOME=str(work / 'runtime-home'), TOASTTY_LINUX_TEST_START_OFFER='0',
    )
    if os.environ.get('LD_LIBRARY_PATH'):
        environment['LD_LIBRARY_PATH'] = os.environ['LD_LIBRARY_PATH']

    evidence = dict(status='failed', label=options.label, steps=[], pings=[])

    def step(name, **facts):
        evidence['steps'].append(dict(step=name, at=round(time.time(), 2), **facts))
        print(f'[close-check] {name} {json.dumps(facts, default=str)}', flush=True)

    broadway = subprocess.Popen([str(Path(__file__).resolve().parents[1] / 'automation/broadway-display.py'), f':{display}'], env=dict(environment),
                                stdout=open(work / 'broadwayd.log', 'w'), stderr=subprocess.STDOUT)
    time.sleep(0.5)
    app = App(binary, cli, environment, socket_path, work / 'app.log', project)

    def responsive(context, timeout=10.0):
        latency = app.ping(timeout)
        evidence['pings'].append(dict(context=context, seconds=None if latency is None else round(latency, 3)))
        if latency is None:
            app.stacks(out / 'freeze-stacks.txt')
            step('FROZE', context=context, threads=app.threads(), stacks='freeze-stacks.txt')
            raise Failure(f'The app did not answer its socket within {timeout:.0f} s {context}')
        return latency

    def renderers():
        return app.threads().get('renderer', 0)

    def wait_terminal(panel, marker, timeout=30):
        return wait_for(f'{marker!r} in terminal {panel}', lambda: marker in app.query(
            'terminal.visible-text', panelID=panel).get('text', ''), timeout=timeout)

    def workspace_terminals(workspace_id):
        return panel_ids(app.query('workspace.snapshot', workspaceID=workspace_id))

    try:
        listed = wait_for('the automation socket', lambda: os.path.exists(socket_path) and app.ping(5) is not None, timeout=60)
        workspaces = app.query('workspace.list')['workspaces']
        window_id, project_ws = workspaces[0]['windowID'], workspaces[0]['workspaceID']
        first_panel = workspace_terminals(project_ws)[0]
        send_when_ready(app, first_panel, f'cd {project}')
        wait_for('the project terminal in the repository', lambda: str(project) in [
            os.path.realpath(c) for w in app.query('workspace.list')['workspaces'] if w['workspaceID'] == project_ws
            for c in w.get('terminalCwds', [])], timeout=30)
        maps = Path(f'/proc/{app.pid}/maps').read_text().split('\n')
        library = next((line.split()[-1] for line in maps if line.endswith('/libghostty.so')), None)
        step('booted', pid=app.pid, renderers=renderers(), rssMB=app.rss_mb(), libghostty=library)

        if options.phase in ('merge', 'all'):
            merge_phase(app, git, gh_state, project, project_ws, work, step, responsive, renderers,
                        workspace_terminals, wait_terminal, evidence)
        if options.phase in ('close-many', 'all'):
            close_many_phase(app, window_id, project_ws, options, step, responsive, renderers, workspace_terminals, evidence)
        evidence['status'] = 'passed'
    except Exception as failure:  # noqa: BLE001 - every failure leaves evidence
        evidence['error'] = f'{type(failure).__name__}: {failure}'
        print(f'[close-check] FAIL {failure}', flush=True)
    finally:
        if evidence['status'] != 'passed' and app.process.poll() is None and not (out / 'freeze-stacks.txt').exists():
            app.stacks(out / 'final-stacks.txt')
        # The terminals' shells and agents, found while the app still runs: a
        # frozen app is killed and cannot end them itself.
        started = app.descendants() if app.process.poll() is None else set()
        app.stop()
        stop_process_groups(started)
        subprocess.run(['pkill', '-KILL', '-f', str(work)], check=False)
        broadway.kill()
        broadway.wait()
        shutil.copyfile(work / 'app.log', out / 'app.log')
        log = Path(environment['XDG_STATE_HOME']) / 'toastty/toastty.log'
        runtime_log = work / 'runtime-home/logs/toastty.log'
        for candidate in (runtime_log, log):
            if candidate.exists():
                shutil.copyfile(candidate, out / 'toastty.log')
                break
        (out / 'evidence.json').write_text(json.dumps(evidence, indent=2, default=str))
        shutil.rmtree(work, ignore_errors=True)
    print(f'[close-check] {evidence["status"].upper()} evidence: {out / "evidence.json"}', flush=True)
    return 0 if evidence['status'] == 'passed' else 1


def merge_phase(app, git, gh_state, project, project_ws, work, step, responsive, renderers,
                workspace_terminals, wait_terminal, evidence):
    before = dict(renderers=renderers(), rssMB=app.rss_mb(), processes=len(app.descendants()))
    created = app.cli_result('task', 'create', 'Close check: change the README', '--title', 'Close check',
                             '--workspace', project_ws, '--start-work', '--branch-prefix', 'check',
                             '--wait', '--timeout', '120', timeout=180)
    task_id = created['taskID']
    record = wait_for('the task in its worktree', lambda: (lambda r: r if (r.get('worktree') or {}).get('state') == 'finished'
                                                           and r['setup'].get('state') == 'started' else None)(
        app.cli_result('task', 'get', task_id)), timeout=120, interval=1)
    space = record['setup']['taskSpaceWorkspaceID']
    worktree, branch = record['worktree']['path'], record['worktree']['branch']
    agent_panel = workspace_terminals(space)[0]
    wait_terminal(agent_panel, 'READY')
    # Two more terminals in the task space, one busy, as a user leaves them.
    app.action('workspace.split.right', workspaceID=space)
    app.action('workspace.split.down', workspaceID=space)
    panels = workspace_terminals(space)
    require(len(panels) >= 3, f'The task space has {len(panels)} terminals')
    send_when_ready(app, panels[-1], f'echo $$ > {work}/flood.pid; {FLOOD}')
    wait_for('the busy terminal', lambda: (work / 'flood.pid').exists(), timeout=20)
    agent_pid = int(wait_for('the agent pid', lambda: next(iter(work.glob('agent-*.pid')), None), timeout=20).read_text())
    flood_pid = int((work / 'flood.pid').read_text())

    # A commit on the task's branch, pushed, with its pull request.
    (Path(worktree) / 'change.txt').write_text('change\n')
    git('add', '.', cwd=worktree)
    git('commit', '-q', '-m', 'change', cwd=worktree)
    git('push', '-q', 'origin', f'HEAD:refs/heads/{branch}', cwd=worktree)
    head = git('rev-parse', 'HEAD', cwd=worktree)
    state = json.loads(gh_state.read_text())
    state['prs']['7'] = dict(number=7, head=head, branch=branch, state='OPEN')
    gh_state.write_text(json.dumps(state))
    app.action('workspace.set-annotation', workspaceID=space, key='github-pr', text='PR #7',
               url=f'https://github.com/{SLUG}/pull/7')
    open_state = dict(renderers=renderers(), rssMB=app.rss_mb(), processes=len(app.descendants()),
                      terminals=len(panels))
    step('task space open', taskID=task_id, workspaceID=space, worktree=worktree, branch=branch,
         agentPID=agent_pid, floodPID=flood_pid, **open_state)

    app.cli_result('task', 'request-merge', task_id)
    wait_terminal(agent_panel, 'MERGE-REQUESTED', timeout=120)
    merged_at = time.time()
    step('agent ran task merge')

    def closed():
        responsive('while the merged task space closes')
        ids = [w['workspaceID'] for w in app.query('workspace.list')['workspaces']]
        return space not in ids
    wait_for('the task space to close', closed, timeout=120, interval=0.5)
    closed_after = round(time.time() - merged_at, 1)
    record = wait_for('the cleanup to finish', lambda: (lambda r: r if (r.get('cleanup') or {}).get('finishedAt') else None)(
        app.cli_result('task', 'get', task_id)), timeout=120, interval=1)
    require(record.get('mergeCommit') == head, f'The merge is not recorded: {record.get("mergeCommit")}')
    require((record.get('cleanup') or {}).get('taskSpaceClosesAt') is None, 'The task space was held')
    require(not Path(worktree).exists(), 'The worktree is still there')
    require(git('branch', '--list', branch) == '', 'The local branch is still there')
    require(git('ls-remote', '--heads', 'origin', branch) == '', 'The remote branch is still there')

    def gone(pid):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        return Path(f'/proc/{pid}/stat').exists() and Path(f'/proc/{pid}/stat').read_text().split()[2] == 'Z'
    wait_for('the agent to exit', lambda: gone(agent_pid), timeout=30)
    wait_for('the busy terminal\'s shell to exit', lambda: gone(flood_pid), timeout=30)
    wait_for('the closed terminals\' renderer threads to end', lambda: renderers() <= before['renderers'], timeout=30)
    responsive('after the merge cleanup')
    after = dict(renderers=renderers(), rssMB=app.rss_mb(), processes=len(app.descendants()))
    step('merged and cleaned up', closedSecondsAfterMerge=closed_after, cleanup=record.get('cleanup'),
         stage=record.get('stage'), before=before, open=open_state, after=after)
    evidence['merge'] = dict(before=before, open=open_state, after=after, closedSecondsAfterMerge=closed_after,
                             cleanup=record.get('cleanup'))


def send_when_ready(app, panel, text, timeout=30):
    """Types into a terminal once its surface exists."""
    def sent():
        response = app.request('app_control.run_action', dict(
            id='terminal.send-text', args=dict(panelID=panel, text=text, submit=True)))
        return response.get('ok')
    wait_for(f'terminal {panel} to accept text', sent, timeout=timeout, interval=0.3)


def close_many_phase(app, window_id, parent_ws, options, step, responsive, renderers, workspace_terminals, evidence):
    baseline = dict(renderers=renderers(), rssMB=app.rss_mb(), processes=len(app.descendants()))
    made = []
    for index in range(options.workspaces):
        # Shown once, as a task space the user visited: its terminals get
        # their Ghostty surfaces, which stay alive after it is hidden.
        created = app.action('workspace.create', windowID=window_id, title=f'Busy {index + 1}', activate=True)
        workspace_id = created['workspaceID']
        # Done subspaces of the project, as finished task spaces are.
        app.action('workspace.set-parent', workspaceID=workspace_id, parent=parent_ws)
        app.action('workspace.set-done', workspaceID=workspace_id)
        for _ in range(options.terminals - 1):
            app.action('workspace.split.right', workspaceID=workspace_id)
        panels = workspace_terminals(workspace_id)
        for panel in panels:
            send_when_ready(app, panel, FLOOD)
        made.append(dict(workspaceID=workspace_id, terminals=len(panels)))
    app.action('workspace.select', workspaceID=parent_ws)
    # Busy terminals on screen keep sending frames to the main thread while
    # the hidden workspaces close, as agents working in view do.
    shown = app.action('workspace.create', windowID=window_id, title='Shown busy', activate=True)['workspaceID']
    for _ in range(options.visible_busy - 1):
        app.action('workspace.split.right' if _ % 2 else 'workspace.split.down', workspaceID=shown)
    for panel in workspace_terminals(shown):
        send_when_ready(app, panel, FLOOD)
    time.sleep(3)
    opened = dict(renderers=renderers(), rssMB=app.rss_mb(), processes=len(app.descendants()),
                  terminals=sum(m['terminals'] for m in made))
    step('busy workspaces open', workspaces=len(made), shownBusyTerminals=len(workspace_terminals(shown)), **opened)
    shown_terminals = len(workspace_terminals(shown))
    require(opened['renderers'] - baseline['renderers'] >= opened['terminals'] + shown_terminals,
            f'Expected a renderer thread per busy terminal: {opened}')

    latencies = []
    expected = opened['renderers']
    for index, made_one in enumerate(made):
        context = f'after closing busy workspace {index + 1} of {len(made)}'
        app.action('workspace.close', workspaceID=made_one['workspaceID'], timeout=30)
        expected -= made_one['terminals']
        # The surfaces are freed from idle callbacks after the close: the
        # main thread must keep answering while each one's threads end.

        def freed():
            latencies.append(responsive(context))
            return renderers() <= expected
        wait_for(f'the renderer threads of busy workspace {index + 1} to end', freed, timeout=30, interval=0.2)
    time.sleep(2)
    after = dict(renderers=renderers(), rssMB=app.rss_mb(), processes=len(app.descendants()))
    responsive('after closing every busy workspace')
    step('closed every busy workspace', closed=len(made), maxPingSeconds=round(max(latencies), 3),
         baseline=baseline, open=opened, after=after)
    evidence['closeMany'] = dict(baseline=baseline, open=opened, after=after, workspaces=len(made),
                                 maxPingSeconds=round(max(latencies), 3))


if __name__ == '__main__':
    sys.exit(main())
