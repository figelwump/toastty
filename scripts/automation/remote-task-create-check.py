#!/usr/bin/env python3
"""Create tasks through the real CLI in a disposable app, then restart it.

Run through scripts/remote/validate.sh --require-remote --validation-command
'python3 scripts/automation/remote-task-create-check.py'.

The check starts its own second instance of the wrapper's build, with a
throwaway runtime home and a throwaway user home. The user home is a git
repository, so the first terminal starts in it and it becomes the workspace's
project root. Its `agents.toml` maps `claude` to a fake agent script that
records its first message, and its `tasks.toml` makes that profile the
default and names a `start_skill`. It also contains a retired triage command
that would create a marker if invoked.

It checks that `toastty task create --wait`:
- makes a task space nested under the workspace, linked to the task, and starts
  the agent there with a first message that starts with the start skill line,
  then the text as written and Toastty's copy of the file;
- returns the first task for a repeated request ID;
- fails at once for an unknown agent, saving nothing;
After an app relaunch it checks that the record and task space survive, then
places a task that waits for a workspace. The marker must remain absent.
"""

import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import tempfile
import time
import uuid

TIMEOUT = 60
TASK_TEXT = 'Fix the unread dot\nIt stays on after reading.'
START_SKILL = 'task-start'

# Records the first message (the last argument) and the session, then waits.
FAKE_AGENT = r'''#!/bin/sh
case "$1" in
  --version) echo "2.1.288 (Claude Code)"; exit 0 ;;
  plugin|mcp|config) exit 0 ;;
esac
for argument in "$@"; do message="$argument"; done
dir="$(dirname "$0")/sessions"; mkdir -p "$dir"
printf '%s' "$message" > "$dir/$TOASTTY_SESSION_ID.message"
printf '%s\n' "$@" > "$dir/$TOASTTY_SESSION_ID.argv"
printf '{"sessionID":"%s","panelID":"%s","cwd":"%s"}\n' "$TOASTTY_SESSION_ID" "$TOASTTY_PANEL_ID" "$PWD" > "$dir/$TOASTTY_SESSION_ID.json"
while IFS= read -r line; do :; done
'''


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def wait_for(description, probe, timeout=TIMEOUT, interval=0.2):
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        last = probe()
        if last:
            return last
        time.sleep(interval)
    raise AssertionError(f'Timed out waiting for {description}; last value: {last!r}')


# A new runtime home is a first launch, at which Toastty asks whether to start
# the coordinator. The question is a sheet over the window. A check that is
# not about the question starts the app with it answered.
START_OFFER_ANSWERED = ('-toastty.coordinator.startOfferAnswered', 'YES')


class Instance:
    """One running app on a private socket and runtime home."""

    def __init__(self, binary, environment, socket_path, runtime_home, log_path, arguments=START_OFFER_ANSWERED):
        self.socket_path, self.runtime_home = socket_path, runtime_home
        self.log = open(log_path, 'a')
        self.process = subprocess.Popen([str(binary), *arguments], env=environment,
                                        stdout=self.log, stderr=subprocess.STDOUT)

    def request(self, command, payload):
        envelope = dict(protocolVersion='1.0', kind='request', requestID=str(uuid.uuid4()),
                        command=command, payload=payload)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
            connection.settimeout(15)
            connection.connect(self.socket_path)
            connection.sendall(json.dumps(envelope).encode() + b'\n')
            data = b''
            while b'\n' not in data:
                chunk = connection.recv(65536)
                if not chunk:
                    break
                data += chunk
        return json.loads(data)

    def query(self, query_id, **args):
        response = self.request('app_control.run_query', dict(id=query_id, args=args))
        require(response.get('ok'), f'{query_id} failed: {response}')
        return response['result']

    def wait_until_ready(self):
        def socket_answers():
            require(self.process.poll() is None, 'The check instance exited during startup')
            if not os.path.exists(self.socket_path):
                return None
            try:
                return self.query('workspace.list')['workspaces']
            except (OSError, AssertionError, json.JSONDecodeError):
                return None

        return wait_for('the automation socket', socket_answers)

    def kill(self):
        self.process.send_signal(signal.SIGKILL)
        self.process.wait(timeout=30)
        self.log.close()


def main():
    bundle = Path(os.environ['TOASTTY_APP_BUNDLE'])
    artifacts = Path(os.environ['TOASTTY_ARTIFACTS_DIR'])
    binary = bundle / 'Contents/MacOS/Toastty'
    cli = bundle / 'Contents/Helpers/toastty'
    require(binary.is_file() and cli.is_file(), f'No Toastty binary or CLI in {bundle}')

    root = Path(tempfile.mkdtemp(prefix='toastty-task-check-', dir='/tmp')).resolve()
    runtime_home, user_home, fake_bin = root / 'runtime-home', root / 'user-home', root / 'bin'
    for directory in (runtime_home, user_home / '.toastty', fake_bin):
        directory.mkdir(parents=True)
    subprocess.run(['git', 'init', '-q', str(user_home)], check=True)
    agent = fake_bin / 'claude'
    agent.write_text(FAKE_AGENT)
    agent.chmod(0o755)
    (user_home / '.toastty/agents.toml').write_text(
        f'[claude]\ndisplayName = "Claude Code"\nargv = {json.dumps([str(agent)])}\n')
    marker = root / 'legacy-command-ran'
    (user_home / '.toastty/tasks.toml').write_text(
        f'[triage]\ncommand = {json.dumps(f"touch {marker}")}\n'
        'guidelines = """\n[defaults]\nagent = "ignored"\n"""\n'
        f'[defaults]\nagent = "claude"\nstart_skill = "{START_SKILL}"\n'
        f'[workspace.{json.dumps(str(user_home))}]\nguidelines = "Old project instructions."\n')
    screenshot = root / 'repro shot.png'
    screenshot.write_bytes(b'png')

    socket_path = str(root / 'socket.sock')
    environment = {key: value for key, value in os.environ.items()
                   if not key.startswith('TOASTTY_') and key not in ('CLAUDECODE', 'CLAUDE_CODE_ENTRYPOINT')}
    environment.update(
        TOASTTY_RUNTIME_HOME=str(runtime_home),
        TOASTTY_USER_SKILLS_ROOT=str(runtime_home / 'skills'),
        TOASTTY_RUNTIME_LABEL='remote-task-create-check',
        TOASTTY_SOCKET_PATH=socket_path,
        HOME=str(user_home),
        CFFIXED_USER_HOME=str(user_home),
        DISABLE_AUTOUPDATER='1',
    )
    cli_environment = dict(environment)
    evidence = dict(status='failed', steps=[], root=str(root))

    def step(name, **facts):
        evidence['steps'].append(dict(step=name, **facts))
        print(f'[task-check] {name} {json.dumps(facts, default=str)}', flush=True)

    def run_cli(*arguments):
        result = subprocess.run([str(cli), '--json', *arguments], env=cli_environment,
                                capture_output=True, text=True, timeout=180)
        return result.returncode, result.stdout, result.stderr

    app_log = artifacts / 'remote-task-create-check-app.log'
    instance = Instance(binary, environment, socket_path, runtime_home, app_log)
    try:
        workspaces = instance.wait_until_ready()
        workspace_id = workspaces[0]['workspaceID']

        def terminal_in_home():
            listed = instance.query('workspace.list')['workspaces']
            cwds = next(w for w in listed if w['workspaceID'] == workspace_id)['terminalCwds']
            if str(user_home) in [os.path.realpath(cwd) for cwd in cwds]:
                return cwds
            step('waiting for the terminal directory', cwds=cwds)
            return None

        wait_for('the first terminal in the user home', terminal_in_home, interval=1)
        step('booted', workspaceID=workspace_id)

        # 1. Create and wait for the agent to start.
        code, out, err = run_cli('task', 'create', TASK_TEXT, '--file', str(screenshot),
                                 '--workspace', workspace_id, '--request-id', 'live-1', '--wait', '--timeout', '90')
        require(code == 0, f'task create --wait failed ({code}): {out} {err}')
        task = json.loads(out)['result']
        task_id = task['taskID']
        task_space_id = task['setup']['taskSpaceWorkspaceID']
        require(task['setup']['state'] == 'started', f'Task did not start: {task}')
        require(task['agent'] == 'claude', f'Default agent not used: {task}')
        require(os.path.realpath(task['projectRoot']) == str(user_home), f'Project root is not the repo: {task}')
        step('created', taskID=task_id, taskSpace=task_space_id, sessionID=task['setup']['sessionID'])

        # The agent ran in the task space, in the repo, with the text and file.
        session_file = fake_bin / 'sessions' / f"{task['setup']['sessionID']}.json"
        session = json.loads(wait_for('the fake agent to record its session', lambda: session_file.is_file() and session_file.read_text()))
        message = (fake_bin / 'sessions' / f"{task['setup']['sessionID']}.message").read_text()
        require(message.startswith(f'Use the {START_SKILL} skill.\n\n{TASK_TEXT}'),
                f'First message does not start with the skill line, then the task: {message!r}')
        attachment = task['files'][0]
        require(os.path.realpath(attachment).startswith(str(runtime_home / 'task-attachments' / task_id)),
                f'Attachment not copied: {attachment}')
        require(Path(attachment).read_bytes() == b'png', f'Attachment copy has the wrong content: {attachment}')
        require(attachment in message, f'Attachment path not in the prompt: {message!r}')
        require(os.path.realpath(session['cwd']) == str(user_home), f'Agent did not start in the project root: {session}')
        listed = {w['workspaceID']: w for w in instance.query('workspace.list')['workspaces']}
        require(task_space_id in listed, 'Task space is not listed')
        require(listed[workspace_id]['isSelected'], 'The original workspace lost selection')
        require(listed[task_space_id]['activeSessions'], f'No agent session in the task space: {listed[task_space_id]}')
        step('agent started in task space', message=message, cwd=session['cwd'])

        # 2. A repeat with the same request ID returns the first task.
        code, out, err = run_cli('task', 'create', 'ignored', '--workspace', workspace_id, '--request-id', 'live-1')
        require(code == 0 and json.loads(out)['result']['taskID'] == task_id, f'Repeat made a new task: {out} {err}')
        step('repeat returned the first task')

        # 3. A bad agent fails at once and saves nothing.
        code, out, err = run_cli('task', 'create', 'x', '--workspace', workspace_id, '--agent', 'gemini')
        require(code != 0 and 'available: claude' in (out + err), f'Bad agent was accepted: {code} {out} {err}')
        code, out, _ = run_cli('task', 'list')
        tasks = json.loads(out)['result']['tasks']
        require(len(tasks) == 1, f'Expected one task, got {tasks}')
        step('bad agent refused', listed=len(tasks))

        # 4. Kill the app at once: setup saved the layout when it made the
        # task space, so the task link must already be on disk. Then relaunch.
        layout_file = runtime_home / 'workspace-layout-profiles.json'
        require(layout_file.is_file() and task_id.lower() in layout_file.read_text().lower(),
                'The layout file did not hold the task link when setup finished')
        instance.kill()
        step('killed')
        instance = Instance(binary, environment, socket_path, runtime_home, app_log)
        instance.wait_until_ready()
        code, out, err = run_cli('task', 'get', task_id)
        require(code == 0, f'task get after relaunch failed: {out} {err}')
        restored = json.loads(out)['result']
        require(restored['setup']['state'] == 'started', f'Record not kept: {restored}')
        listed = {w['workspaceID']: w for w in instance.query('workspace.list')['workspaces']}
        require(task_space_id in listed, 'Task space not restored after relaunch')
        code, out, _ = run_cli('task', 'list')
        require(len(json.loads(out)['result']['tasks']) == 1, f'Relaunch added records: {out}')
        layout = json.loads(layout_file.read_text())
        require(task_id.lower() in json.dumps(layout).lower(), 'Restored layout lost the task link')
        step('relaunched', taskSpaceRestored=True)

        # 5. With no project, the CLI creates a task that waits for a picker choice.
        code, out, err = run_cli('task', 'create', 'Place this task later', '--agent', 'claude',
                                 '--model', 'claude-opus-5-5', '--effort', 'medium', '--prompt', 'Follow the checklist.')
        require(code == 0, f'Creating a task without a workspace failed: {out} {err}')
        pending = json.loads(out)['result']
        pending_id = pending['taskID']
        require(pending['setup']['state'] == 'needsWorkspace', f'Task did not wait for a workspace: {pending}')
        code, out, err = run_cli('task', 'workspace-choices', pending_id)
        require(code == 0, f'Looking up workspace choices failed: {out} {err}')
        choices = json.loads(out)['result']
        require(any(choice['workspaceID'] == workspace_id for choice in choices['open']),
                f'Project absent from workspace choices: {choices}')
        require('suggested' not in choices, f'A legacy suggestion appeared: {choices}')

        code, out, err = run_cli('task', 'set-workspace', pending_id, '--workspace', workspace_id)
        require(code == 0, f'Choosing a workspace failed: {out} {err}')

        def started():
            code, out, err = run_cli('task', 'get', pending_id)
            require(code == 0, f'Querying the placed task failed: {out} {err}')
            placed = json.loads(out)['result']
            require(placed['setup']['state'] != 'setupFailed', f'Task setup failed: {placed}')
            return placed if placed['setup']['state'] == 'started' else None

        placed = wait_for('the manually placed task to start', started)
        require(placed['workspaceID'] == workspace_id, f'Task started in a different workspace: {placed}')
        require(placed['model'] == 'claude-opus-5-5' and placed['effort'] == 'medium'
                and placed['prompt'] == 'Follow the checklist.', f'Explicit inputs were lost: {placed}')
        require(not marker.exists(), 'The retired triage command ran')
        step('manual workspace selection preserved explicit inputs', taskID=pending_id, legacyCommandRan=False)

        evidence['status'] = 'passed'
    finally:
        try:
            instance.kill()
        except Exception:
            pass
        (artifacts / 'remote-task-create-check.json').write_text(json.dumps(evidence, indent=2, default=str))
    print('[task-check] passed', flush=True)


if __name__ == '__main__':
    main()
