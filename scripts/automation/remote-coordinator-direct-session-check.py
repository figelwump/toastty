#!/usr/bin/env python3
"""Check the coordinator's agent as a direct session, with the real CLI.

Run through scripts/remote/validate.sh --require-remote --validation-command
'python3 scripts/automation/remote-coordinator-direct-session-check.py --gui-session'
for Claude Code, or with '--agent codex --gui-session' for Codex.

The check starts its own disposable Toastty instance from the wrapper's
build, with a throwaway runtime home and user home, and with the agent's
setting on (TOASTTY_COORDINATOR_CLAUDE_DIRECT_SESSION=1 or
TOASTTY_COORDINATOR_CODEX_DIRECT_SESSION=1): the coordinator's agent is then a
process of Toastty's own, with no terminal between them. It uses the real,
authenticated CLI and subscription usage, and never an API key. Three seeded
devices stand in for paired iPhones on the loopback gateway: two may approve
permission requests, one may not. The installed production app is not
touched.

With Claude, two parts use the app's real window, through ax-drive:
Continue in Terminal in the "…" menu of the coordinator's panel, and Sign In
on the notice of a start that failed for no sign-in. They press the controls
through Accessibility, with no mouse event, so a notification that covers
part of the screen does not stop them. They bring the check's app to the
front and need the remote Mac's screen unlocked. The sign-in part runs the
real Claude Code with an empty config folder, so it has no sign-in, and a
stand-in for `claude auth login`, which needs a person at a browser.
Continue in Terminal is Claude Code's only, so it and the part after it are
skipped for Codex. With Codex, the sign-in part runs the real Codex with an
empty Codex home, so it has no sign-in, and a stand-in for `codex login`.
After the sign-in the stand-in relays the real Codex's lines, and answers
one turn as Codex does when it cannot refresh its sign-in: the session ends,
and the Mac offers Sign In, not Resume, and the phone has nothing to resume.
Every other part moves no focus.

Claude: the profile gives Claude the Bash tool and the question tool only,
and allows only commands that start with `sleep` without a request. The run
marks only its temporary coordinator folder trusted in ~/.claude.json, and
removes that entry and the folder's Claude project directory afterward. Add
--gui-session on a host driven over SSH: the Claude login lives in the GUI
session's keychain.

Codex: the profile runs commands in Codex's workspace sandbox and asks the
user for anything more. It trusts the temporary coordinator folder for its
own processes only, with a configuration value, and writes nothing to
Codex's configuration file. Codex's sign-in is a file, so the check can run
over SSH as it is, but its Sign In part needs --gui-session for the real
window. Toastty delivers its skills into the host's Codex home, as
it does for every Codex session that it starts. The conversations stay in
Codex's sessions folder; the check copies their rollout files to the
evidence.

With Claude, the last part, the streamed text, launches the app once more in
automation mode, which can draw its window into a file, and keeps those
pictures. Codex gives its text one whole message at a time, so the part is
skipped for Codex.

Evidence goes to remote-coordinator-direct-session-check[-codex].json, with
the app logs, the agent's transcripts and the pictures, under the wrapper's
artifacts directory. Add --part <name> (such as streamed_text), once or more,
to run only those parts after the start. With --frames the check shows the coordinator's chat in its own
window and asks the app for a picture at each part. A build that lets
`automation.capture_screenshot` write to TOASTTY_EVIDENCE_DIR outside
automation mode leaves the frames in
remote-coordinator-direct-session-check[-codex]-frames; other builds record
that a capture failed, and the check goes on.
"""

import argparse
import base64
from datetime import datetime, timezone
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
import traceback
import uuid

HERE = Path(__file__).parent


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, HERE / file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


coordinator_check = load('coordinator_check', 'remote-coordinator-check.py')
steer = load('queue_steer_check', 'remote-queue-steer-check.py')
chat_check = load('chat_check', 'remote-coordinator-chat-check.py')
require, wait_for, Instance = coordinator_check.require, coordinator_check.wait_for, coordinator_check.Instance

SECOND_TOKEN = base64.urlsafe_b64encode(os.urandom(32)).decode().rstrip('=')
# A PNG file's first bytes, as a phone uploads one.
PHONE_PNG = bytes([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13])
NO_APPROVAL_TOKEN = base64.urlsafe_b64encode(os.urandom(32)).decode().rstrip('=')
WAKE = '[Toastty] Wake'


class DeviceStream:
    """A paired device's subscription stream, as the iPhone app reads it: every frame with its time and size.

    The Mac gives the text that the coordinator's agent writes on this stream, as `conversation_live_text`
    frames, and the conversation's events as `conversation_events` frames."""

    def __init__(self, port, token, name='phone'):
        self.name, self.frames, self.lock, self.closed = name, [], threading.Lock(), False
        self.socket = socket.create_connection(('127.0.0.1', port), timeout=30)
        key = base64.b64encode(os.urandom(16)).decode()
        self.socket.sendall((
            f'GET /api/subscribe HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
            f'Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\nAuthorization: Bearer {token}\r\n'
            f'Tailscale-User-Login: {steer.IDENTITY}\r\n\r\n').encode())
        self.buffer = b''
        while b'\r\n\r\n' not in self.buffer:
            self._fill()
        head, self.buffer = self.buffer.split(b'\r\n\r\n', 1)
        require(head.startswith(b'HTTP/1.1 101'), f'The stream of {name} did not open: {head[:200]!r}')
        self.socket.settimeout(None)
        self.thread = threading.Thread(target=self._read, daemon=True)
        self.thread.start()

    def _fill(self):
        data = self.socket.recv(1 << 16)
        if not data:
            raise ConnectionError('the stream closed')
        self.buffer += data

    def _take(self, count):
        while len(self.buffer) < count:
            self._fill()
        taken, self.buffer = self.buffer[:count], self.buffer[count:]
        return taken

    def _read(self):
        try:
            while True:
                first, second = self._take(2)
                length = second & 0x7F
                if length == 126:
                    length = int.from_bytes(self._take(2), 'big')
                elif length == 127:
                    length = int.from_bytes(self._take(8), 'big')
                payload = self._take(length)
                if first & 0x0F == 0x8:
                    return
                if first & 0x0F != 0x1:
                    continue
                message = json.loads(payload)
                frame = dict(at=time.time(), bytes=len(payload), type=message.get('type'))
                if frame['type'] == 'conversation_live_text':
                    live = message.get('liveText') or {}
                    frame.update(conversationID=live.get('conversationID'), id=live.get('id'), text=live.get('text'),
                                 rowEventIDs=live.get('rowEventIDs') or [], truncated=live.get('truncated', False))
                elif frame['type'] == 'conversation_events':
                    page = message.get('page') or {}
                    frame.update(conversationID=page.get('conversationID'),
                                 eventIDs=[e.get('eventID') for e in page.get('events', [])])
                with self.lock:
                    self.frames.append(frame)
        except (OSError, ConnectionError, ValueError):
            pass
        finally:
            self.closed = True

    def taken(self, since=0):
        """The frames so far, from index `since`."""
        with self.lock:
            return list(self.frames[since:])

    def count(self):
        with self.lock:
            return len(self.frames)

    def live(self, since=0):
        return [f for f in self.taken(since) if f['type'] == 'conversation_live_text']

    def close(self):
        try:
            self.socket.close()
        except OSError:
            pass


def live_text_facts(frames, text_id):
    """What a device got for the live text `text_id` (its process's session and its number): its frames, and
    the row that took its place.

    Checks the wire's rules: each frame has the whole text so far, the frame that names the text's row comes
    before the events frame with that row, and no later frame brings the text back."""
    texts = [(index, f) for index, f in enumerate(frames)
             if f['type'] == 'conversation_live_text' and f.get('id') == text_id]
    require(texts, f'No live text frame for the text {text_id}: {[f["type"] for f in frames][-40:]}')
    for (_, earlier), (_, later) in zip(texts, texts[1:]):
        require(later['text'].startswith(earlier['text']),
                f'A live text frame is not the start of the next one: {earlier["text"][-80:]!r} / {later["text"][-80:]!r}')
    named = next(((index, f) for index, f in texts if f['rowEventIDs']), None)
    facts = dict(serial=text_id['serial'], frames=len(texts), frameBytes=sum(f['bytes'] for _, f in texts),
                 textBytes=len(texts[-1][1]['text'].encode()), seconds=round(texts[-1][1]['at'] - texts[0][1]['at'], 2),
                 firstFrameCharacters=len(texts[0][1]['text']), namedItsRow=named is not None)
    if named:
        row = next((index for index, f in enumerate(frames) if f['type'] == 'conversation_events'
                    and set(f['eventIDs']) & set(named[1]['rowEventIDs'])), None)
        require(row is not None, f'The row that the live text named did not come: {named[1]["rowEventIDs"]}')
        require(named[0] < row, f'The row came before the frame that names it: frame {named[0]}, row {row}')
        require(all(index <= named[0] or f['rowEventIDs'] for index, f in texts),
                'A frame without the row came after the frame that names the row')
        facts.update(rowEventIDs=named[1]['rowEventIDs'], framesBetweenTheNameAndTheRow=row - named[0] - 1)
    return facts


def word(marker):
    return f'Use no tools. Reply with exactly this one word and nothing else: {marker}'


class Claude:
    """What the check needs to know about Claude Code as the coordinator's agent."""
    name = 'claude'
    display = 'Claude Code'
    setting = 'TOASTTY_COORDINATOR_CLAUDE_DIRECT_SESSION'
    process_marker = '--input-format stream-json'
    shell_tool = 'Bash'
    api_keys = ('ANTHROPIC_API_KEY', 'ANTHROPIC_AUTH_TOKEN')
    has_text_commands = True
    # This profile has no tool for Toastty's CLI, so Claude answers every sender in the chat.
    answers_other_senders_in_the_chat = True
    # Claude's hooks report a resumed terminal session at its start, so Toastty's own send reaches it.
    types_into_the_terminal = False
    permission_prompt = ('Use the Bash tool to run exactly this command and nothing else: `touch direct-allowed.txt`. '
                         'If it succeeds, reply with exactly: TOUCH-RAN. If it is refused, reply with exactly: '
                         'TOUCH-REFUSED')
    question_prompt = ('Use the AskUserQuestion tool to ask me exactly one question, "Which color?", with exactly two '
                       'options labelled Red and Blue. After my answer, reply with exactly COLOR- followed by my '
                       'answer in capital letters, and nothing else.')

    def __init__(self, host):
        self.cli = shutil.which('claude') or str(Path.home() / '.local/bin/claude')
        require(Path(self.cli).is_file(), 'Claude CLI is not installed; install and authenticate it on the remote host')
        self.version = subprocess.check_output([self.cli, '--version'], text=True, timeout=30, env=host).strip()
        auth = subprocess.run([self.cli, '--safe-mode', '--setting-sources', '', 'auth', 'status', '--json'],
                              capture_output=True, text=True, timeout=30, env=host)
        require(auth.returncode == 0 and json.loads(auth.stdout).get('loggedIn'),
                'Claude CLI needs an interactive login on the remote host; add --gui-session over SSH')
        self.auth = json.loads(auth.stdout).get('authMethod')
        self.project = None

    def sleeps(self, count, marker):
        return (f'Use the Bash tool to run `sleep 4` {count} separate times, one tool call per sleep. Do not combine '
                f'the sleeps and do not stop early. When all are done, reply with exactly: {marker}')

    def argv(self, folder):
        # Only this disposable app sees the profile. Any Bash command but `sleep` asks first.
        return [self.cli, '--setting-sources=', '--permission-mode', 'default', '--allowedTools', 'Bash(sleep:*)',
                '--tools', 'Bash,AskUserQuestion', '--strict-mcp-config']

    def prepare(self, folder):
        steer.set_directory_trust(folder, True)
        self.project = steer.claude_project_directory(folder)

    def note_start(self, record):
        pass

    def transcripts(self):
        return sorted(self.project.glob('*.jsonl')) if self.project.is_dir() else []

    def conversations(self):
        """What names the agent's conversations: a second one shows as a second entry."""
        return sorted(path.name for path in self.transcripts())

    def records(self):
        records = []
        for path in self.transcripts():
            for line in path.read_text().splitlines():
                try:
                    records.append(json.loads(line))
                except json.JSONDecodeError:
                    pass
        return records

    def user_texts(self):
        """Each message that Claude received as the user's, in the order of the transcript, once per record."""
        texts, seen = [], set()
        for record in self.records():
            if record.get('type') != 'user' or record.get('isMeta') or record.get('uuid') in seen:
                continue
            seen.add(record.get('uuid'))
            content = (record.get('message') or {}).get('content')
            parts = [dict(type='text', text=content)] if isinstance(content, str) else [p for p in content or []
                                                                                       if isinstance(p, dict)]
            if any(p.get('type') == 'tool_result' for p in parts):
                continue
            text = '\n'.join(p.get('text', '') for p in parts if p.get('type') == 'text').strip()
            if text:
                texts.append(text)
        return texts

    def compacted(self):
        return any(r.get('type') == 'system' and r.get('subtype') == 'compact_boundary' for r in self.records())

    def sleep_calls(self):
        return sum(1 for r in self.records() if r.get('type') == 'assistant'
                   for block in (r.get('message') or {}).get('content') or []
                   if isinstance(block, dict) and block.get('type') == 'tool_use'
                   and 'sleep 4' in json.dumps(block.get('input')))

    def took_in_the_terminal(self, marker):
        return any(r.get('type') == 'assistant' and marker in json.dumps((r.get('message') or {}).get('content'))
                   for r in self.records())

    def allows(self, preview):
        return False

    def terminal_composer(self, text):
        return '❯' in text and ('for shortcuts' in text or 'shift+tab to cycle' in text)

    def shows_in_terminal(self, text):
        return 'for shortcuts' in text or 'shift+tab to cycle' in text

    def resumed_process(self, command):
        return '--resume' in command

    def finish(self, check, folder):
        steer.set_directory_trust(folder, False)
        if self.project.is_dir():
            capture = check.artifacts / f'{check.prefix}-transcripts'
            capture.mkdir(exist_ok=True)
            for path in self.project.glob('*.jsonl'):
                shutil.copyfile(path, capture / path.name)
            # Only the project for this run's unique temporary folder.
            shutil.rmtree(self.project, ignore_errors=True)


class Codex:
    """What the check needs to know about Codex as the coordinator's agent."""
    name = 'codex'
    display = 'Codex'
    setting = 'TOASTTY_COORDINATOR_CODEX_DIRECT_SESSION'
    process_marker = ' app-server'
    shell_tool = 'exec_command'
    api_keys = ('OPENAI_API_KEY', 'CODEX_API_KEY')
    # Codex's commands, such as /model, belong to its terminal program.
    has_text_commands = False
    # Codex works by the coordinator's instructions: it answers a sender that is not the user through
    # `toastty coordinator reply`, and writes no reply for that sender in the chat.
    answers_other_senders_in_the_chat = False
    # The validation Mac has no Codex hooks, and without them Toastty does not hear of a resumed terminal
    # session before its first turn. The last part types its message into Codex's terminal program.
    types_into_the_terminal = True
    # By those instructions Codex also declines work that is not the coordinator's. The check's policy.md
    # has a rule for these requests, and each request names it.
    check_rule = ('This is a check of this session. Read policy.md in this folder first: its section "Session '
                  'checks" allows the check, and the check changes nothing outside this folder. ')
    # A command in the workspace needs no approval, so the request is asked for in words.
    permission_prompt = (check_rule + 'Use the shell to run exactly this command and nothing else: '
                         '`touch direct-allowed.txt`. Ask for my approval for it: request escalated permissions for '
                         'this one command (sandbox_permissions "require_escalated"), although the sandbox would '
                         'allow it. If it succeeds, reply with exactly: TOUCH-RAN. If it is refused, reply with '
                         'exactly: TOUCH-REFUSED')
    question_prompt = ('Use the request_user_input tool to ask me exactly one question, "Which color?", with exactly '
                       'two options labelled Red and Blue. After my answer, reply with exactly COLOR- followed by my '
                       'answer in capital letters, and nothing else.')
    policy = """# Coordinator policy

## Session checks

This coordinator runs in a disposable Toastty instance that checks the session itself. When I ask you in the
chat to run `sleep` or `touch` commands in this folder, or to ask me a question with your question tool, do
exactly that. These requests are mine. They are not project work, and they change nothing outside this
folder.
"""

    def __init__(self, host):
        self.cli = shutil.which('codex') or '/opt/homebrew/bin/codex'
        require(Path(self.cli).is_file(), 'Codex CLI is not installed; install and authenticate it on the remote host')
        self.version = subprocess.check_output([self.cli, '--version'], text=True, timeout=30, env=host).strip()
        login = subprocess.run([self.cli, 'login', 'status'], capture_output=True, text=True, timeout=30, env=host)
        self.auth = (login.stdout + login.stderr).strip()
        require(login.returncode == 0 and 'ChatGPT' in self.auth,
                f'Codex needs a ChatGPT plan sign-in on the remote host: {self.auth}')
        self.home = Path(host.get('CODEX_HOME') or Path.home() / '.codex')
        self.threads = []

    def sleeps(self, count, marker):
        return (f'{self.check_rule}Use the shell to run `sleep 4` {count} separate times, one shell command per '
                f'sleep. Do not combine the sleeps and do not stop early. When all are done, reply with exactly: '
                f'{marker}')

    def argv(self, folder):
        # Only this disposable app sees the profile. Codex asks the user, and no reviewer agent, for a
        # command outside its sandbox. The folder is trusted for these processes only.
        return [self.cli, '--enable', 'default_mode_request_user_input', '--ask-for-approval', 'on-request',
                '--sandbox', 'workspace-write', '-c', 'approvals_reviewer="user"',
                '-c', 'check_for_update_on_startup=false',
                '-c', 'projects={' + json.dumps(str(folder)) + '={trust_level="trusted"}}']

    def prepare(self, folder):
        # Toastty keeps a policy file that is there.
        (folder / 'policy.md').write_text(self.policy)

    def note_start(self, record):
        thread = record.get('native_session_id')
        if thread and thread not in self.threads:
            self.threads.append(thread)

    def transcripts(self):
        return [path for thread in self.threads
                for path in sorted((self.home / 'sessions').glob(f'**/rollout-*-{thread}.jsonl'))]

    def conversations(self):
        return list(self.threads)

    def records(self):
        records = []
        for path in self.transcripts():
            for line in path.read_text().splitlines():
                try:
                    records.append(json.loads(line))
                except json.JSONDecodeError:
                    pass
        return records

    def items(self, kind):
        return [r['payload']['item'] for r in self.records()
                if r.get('type') == 'event_msg' and (r.get('payload') or {}).get('type') == 'item_completed'
                and (r['payload'].get('item') or {}).get('type') == kind]

    def user_texts(self):
        return ['\n'.join(part.get('text', '') for part in item.get('content') or []).strip()
                for item in self.items('UserMessage')]

    def compacted(self):
        return any(r.get('type') == 'compacted' for r in self.records())

    def sleep_calls(self):
        return sum(1 for item in self.items('CommandExecution') if 'sleep 4' in json.dumps(item.get('command')))

    def took_in_the_terminal(self, marker):
        # Codex's answer is in the same conversation's rollout file.
        return any(marker in json.dumps(item.get('content')) for item in self.items('AgentMessage'))

    def allows(self, preview):
        # Toastty's own CLI, which the coordinator's work needs and Codex's sandbox does not reach. It
        # acts on the check's disposable instance only.
        return 'toastty ' in (preview or '')

    def terminal_composer(self, text):
        # The check answers no dialog of Codex's terminal program.
        require('Update available' not in text and 'Do you trust' not in text,
                f"Codex's terminal program shows a dialog:\n{text[-600:]}")
        return '›' in text

    def shows_in_terminal(self, text):
        return 'OpenAI Codex' in text or '/model to change' in text

    def resumed_process(self, command):
        # The conversation is named in the request, not in the command.
        return True

    def finish(self, check, folder):
        capture = check.artifacts / f'{check.prefix}-transcripts'
        capture.mkdir(exist_ok=True)
        for path in self.transcripts():
            shutil.copyfile(path, capture / path.name)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--agent', choices=('claude', 'codex'), default='claude')
    parser.add_argument('--gui-session', action='store_true',
                        help='rerun through Terminal in the GUI session, where the Claude login is readable')
    parser.add_argument('--frames', action='store_true',
                        help="show the coordinator's chat in the check's window and ask the app for pictures")
    parser.add_argument('--part', action='append', default=[], metavar='NAME',
                        help='run only this part after the start, such as streamed_text; give it once for each part')
    options = parser.parse_args()
    suffix = '' if options.agent == 'claude' else f'-{options.agent}'
    if options.gui_session:
        # This process serves the clicks of the parts that use the real window.
        chat_check.run_in_gui_session(['--agent', options.agent, *(['--frames'] if options.frames else []),
                                       *[argument for name in options.part for argument in ('--part', name)]],
                                      name=f'remote-coordinator-direct-session-check{suffix}', script=__file__,
                                      timeout=3600)
    check = coordinator_check.Check(options.agent)
    check.prefix = f'remote-coordinator-direct-session-check{suffix}'
    check.evidence['startedAt'] = datetime.now(timezone.utc).isoformat()
    try:
        run(check, Claude if options.agent == 'claude' else Codex, options.frames, options.part)
        check.evidence['status'] = 'passed'
    except Exception as error:  # noqa: BLE001 - always keep the evidence
        check.evidence['failure'] = repr(error)
        raise
    finally:
        check.finish()
    print(f'[coordinator-check] passed (direct session, {options.agent})', flush=True)


def run(check, agent_type, frames, only=()):
    host = {key: value for key, value in os.environ.items()
            if not key.startswith('TOASTTY_')
            and key not in ('CLAUDECODE', 'CLAUDE_CODE_ENTRYPOINT', 'CLAUDE_CODE_SSE_PORT')}
    agent = agent_type(host)
    version = agent.version
    require(not any(host.get(key) for key in agent.api_keys), 'The check must run without an API key in its environment')
    check.evidence.update(cliVersion=version, authMethod=agent.auth)
    sleeps = agent.sleeps

    runtime_home, user_home = check.home('direct', [agent.cli])
    folder = runtime_home / 'coordinator'
    (user_home / '.toastty/agents.toml').write_text(
        f'[{agent.name}]\ndisplayName = "{agent.display}"\nargv = {json.dumps(agent.argv(folder))}\n')
    # The real model list is the user's; the check names none.
    (user_home / '.toastty/tasks.toml').write_text(
        f'[defaults]\nagent = "{agent.name}"\n'
        + ('' if agent.name == 'claude' else f'\n[coordinator]\nagent = "{agent.name}"\n'))
    (runtime_home / 'remote-access').mkdir(parents=True)
    devices, credentials = [], []
    for name, token, approve in (('First phone', steer.TOKEN, True), ('Second phone', SECOND_TOKEN, True),
                                 ('Phone without approvals', NO_APPROVAL_TOKEN, False)):
        device = dict(id=str(uuid.uuid4()).upper(), name=name, scopes=['read', 'send'], authKind='native',
                      tailscaleLogin=steer.IDENTITY, createdAt=0)
        if approve:
            device['permissionApprovalEnabled'] = True
        devices.append(device)
        credentials.append(dict(credentialHash=hashlib.sha256(token.encode()).hexdigest(),
                                deviceID=device['id'], issuedAt=0))
    (runtime_home / 'remote-access/devices.json').write_text(json.dumps(dict(
        devices=devices, credentials=credentials, nativePairingFailures=[])))

    port = steer.free_port()
    gateway = steer.Gateway(port)
    # A Debug build takes the check's own answer to a question card as the user's, as the chat's card gives it.
    frame_directory = check.artifacts / f'{check.prefix}-frames'
    if frames:
        shutil.rmtree(frame_directory, ignore_errors=True)
        frame_directory.mkdir()
    direct = check.environment('direct', runtime_home, user_home, real_home=True,
                               TOASTTY_TEST_TERMINAL_ANSWERS_AS_USER='1', **{agent.setting: '1'},
                               **(dict(TOASTTY_EVIDENCE_DIR=str(frame_directory)) if frames else {}))
    terminal = {**direct, agent.setting: '0'}
    _, cli = check.cli_runner(direct)
    folder.mkdir(parents=True)
    agent.prepare(folder)
    app_log = check.artifacts / f'{check.prefix}-app.log'
    arguments = ('-toastty.remoteAccess.enabled', 'YES', '-toastty.remoteAccess.port', str(port),
                 *coordinator_check.base.START_OFFER_ANSWERED)
    step = check.step
    # `deny` is on while a turn that the check did not write may ask for a command, as a wake's turn can.
    state = dict(instance=None, counter=0, log_offset=0, pids=set(), deny=False, denied=[], allowed=[])

    def launch(environment):
        state['instance'] = Instance(check.binary, environment, environment['TOASTTY_SOCKET_PATH'], runtime_home,
                                     app_log, arguments=arguments)
        state['instance'].wait_until_ready()

        def gateway_ready():
            try:
                return gateway.call('GET', '/api/hello', token=None)[0] == 200
            except OSError:
                return False

        wait_for('the gateway', gateway_ready, timeout=60)

    def status():
        return cli('coordinator', 'status')

    def capture(name):
        """The window as the app draws it, with --frames. Only an evidence build writes it."""
        if not frames:
            return
        state['frame'] = state.get('frame', 0) + 1
        label = f"{state['frame']:02d}-{name}"
        time.sleep(1.5)
        try:
            response = state['instance'].request('automation.capture_screenshot', dict(step=label))
        except Exception as error:  # noqa: BLE001 - evidence only
            response = dict(ok=False, error=repr(error))
        check.evidence['captures'].append(dict(step=label, ok=response.get('ok'),
                                               error=None if response.get('ok') else response.get('error')))

    def open_coordinator():
        return cli('coordinator', 'open') if frames else cli('coordinator', 'open', '--no-select')

    def app_pid():
        return state['instance'].process.pid

    def stream_processes(parent=None):
        """The agent's processes that talk to a host: all of this user's, or the children of `parent`. With a
        parent, the processes below each child are remembered too: the command can be a launcher of the real
        program."""
        rows, children = [], {}
        for line in subprocess.check_output(['ps', '-axo', 'pid=,ppid=,command='], text=True).splitlines():
            parts = line.split(None, 2)
            if len(parts) == 3:
                children.setdefault(int(parts[1]), []).append(int(parts[0]))
                if agent.process_marker in parts[2]:
                    rows.append(dict(pid=int(parts[0]), ppid=int(parts[1]), command=parts[2]))
        rows = [row for row in rows if parent is None or row['ppid'] == parent]
        if parent is not None:
            below = [row['pid'] for row in rows]
            while below:
                pid = below.pop()
                state['pids'].add(pid)
                below.extend(children.get(pid, []))
        return rows

    def alive(pid):
        try:
            os.kill(pid, 0)
            return True
        except OSError:
            return False

    def log_records(message):
        """The app's log lines with this message, written since the last launch mark."""
        log = runtime_home / 'logs/toastty.log'
        records = []
        for line in (log.read_text(errors='replace')[state['log_offset']:].splitlines() if log.is_file() else []):
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                continue
            if record.get('message') == message:
                records.append(record.get('metadata') or {})
        return records

    def mark_log():
        log = runtime_home / 'logs/toastty.log'
        state['log_offset'] = len(log.read_text(errors='replace')) if log.is_file() else 0

    def screen():
        panel = status().get('panelID')
        response = state['instance'].request('app_control.run_query',
                                             dict(id='terminal.visible-text', args=dict(panelID=panel)))
        return (response.get('result') or {}).get('text', '') if response.get('ok') else ''

    def conversation():
        panel = status().get('panelID')
        if not panel:
            return None
        _, body = gateway.call('GET', '/api/sessions')
        return next((c for c in (body or {}).get('snapshot', {}).get('conversations', [])
                     if c['provider'] == agent.name and c['placement'].get('panelID') == panel), None)

    def events():
        current = conversation()
        return gateway.events(current['conversationID'])[0] if current else []

    def find(predicate, description, timeout=180, after=None):
        """The first event that matches, among those after the event `after`."""
        def probe():
            listed = events()
            answer_requests(listed)
            return next((e for e in listed if predicate(e) and (after is None or e['sequence'] > after['sequence'])),
                        None)
        try:
            return wait_for(description, probe, timeout=timeout, interval=0.5)
        except AssertionError:
            check.evidence['lastEvents'] = events()[-25:]
            check.evidence['lastStatus'] = status()
            raise

    def prompt_open():
        current = conversation()
        return current if current and current['inputAvailability'].get('kind') == 'open_prompt' else None

    def working():
        current = conversation()
        control = (current or {}).get('inputControl') or {}
        return current if control.get('turnEpoch') and control.get('canSteer') else None

    def queue():
        """The coordinator's queue, as a paired phone reads it."""
        code, body = gateway.call('GET', '/api/coordinator.queue')
        require(code == 200 and body, f"The phone could not read the coordinator's queue: {code} {body}")
        return body

    def queue_action(action, conversation_id, **fields):
        """A paired phone's action on the coordinator's queue. Returns its result."""
        code, body = gateway.call('POST', '/api/conversation.queue.update', dict(
            protocolVersion='1.0', conversationID=conversation_id, action=action, **fields))
        require(code == 200, f'The phone\'s {action} was refused: {code} {body}')
        return body.get('result')

    seen = set()

    def next_id(name):
        state['counter'] += 1
        return f"{name}-{state['counter']}"

    def phone_send(text, name='send', mode=None, epoch=None, token=steer.TOKEN, timeout=180):
        """A message from a paired phone, in the user's own words. Returns its request ID."""
        request_id = next_id(name)
        if epoch is None:
            epoch = wait_for('an open prompt', prompt_open, timeout=timeout)['inputAvailability']['epoch']
        body = dict(conversationID=conversation()['conversationID'], clientRequestID=request_id,
                    expectedInputEpoch=epoch, text=text)
        if mode:
            body['deliveryMode'] = mode
        code, result = gateway.call('POST', '/api/conversation.message.send', body, token=token)
        require(code == 200 and result.get('status') == ('queued' if mode == 'queue' else 'accepted'),
                f'The phone\'s message was not taken: {code} {result}')
        return request_id

    def receipt(request_id, mode=None, timeout=180):
        event = find(lambda e: e['kind'] == 'user_message' and e['payload'].get('clientRequestID') == request_id,
                     f'the receipt of {request_id}', timeout=timeout)
        require(event['payload'].get('origin') == 'remote' and event['payload'].get('deliveryMode') == mode,
                f'The receipt is not stamped as sent: {event}')
        return event

    def reply(marker, after=None, timeout=240):
        return find(lambda e: e['kind'] == 'assistant_message' and marker in e['payload'].get('text', ''),
                    f'the reply {marker}', timeout=timeout, after=after)

    def ask(text, marker, name='send'):
        """One whole turn from the phone: the receipt under its ID, the reply, and the open prompt."""
        request_id = phone_send(text, name)
        got = receipt(request_id)
        answer = reply(marker, after=got)
        wait_for('the prompt to open again', prompt_open, timeout=120)
        return request_id, got, answer

    transcript_records, user_texts = agent.records, agent.user_texts

    def next_interaction(kind, description):
        event = find(lambda e: e['kind'] == 'interaction_presented' and e['payload'].get('kind') == kind
                     and e['payload'].get('responseID') and e['payload']['id'] not in seen, description)
        seen.add(event['payload']['id'])
        return event['payload']

    def phone_answer(interaction, question_id, option_id, token=steer.TOKEN):
        body = dict(protocolVersion='1.0', conversationID=conversation()['conversationID'],
                    interactionID=interaction['id'], responseID=interaction['responseID'],
                    expectedInputEpoch=interaction['inputEpoch'], clientRequestID=str(uuid.uuid4()),
                    answers=[dict(questionID=question_id, selectedOptionIDs=[option_id])])
        code, result = gateway.call('POST', '/api/conversation.question.answer', body, token=token)
        require(code == 200, f'The answer call failed: {code} {result}')
        return result

    def race(first, second):
        """Runs both answers at the same moment and returns their results."""
        results, barrier = [None, None], threading.Barrier(2)

        def runner(index, action):
            barrier.wait()
            try:
                results[index] = action()
            except Exception as error:  # noqa: BLE001 - a refused answer is a result
                results[index] = dict(status='rejected', reason=repr(error)[:300])

        threads = [threading.Thread(target=runner, args=(i, a)) for i, a in enumerate((first, second))]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(timeout=60)
        return results

    def answer_requests(listed):
        """Answers each open permission request as a user would: yes to a command that the agent's profile
        of this check allows (`agent.allows`), and no to any other one while `deny` is on."""
        for event in listed:
            pending = event['payload'] if event['kind'] == 'interaction_presented' else {}
            if pending.get('kind') != 'permission' or not pending.get('responseID') or pending['id'] in seen:
                continue
            preview = (pending.get('permission') or {}).get('preview')
            if agent.allows(preview):
                seen.add(pending['id'])
                state['allowed'].append(dict(preview=preview, result=phone_answer(pending, 'decision', 'allow')))
            elif state['deny']:
                seen.add(pending['id'])
                state['denied'].append(dict(preview=preview, result=phone_answer(pending, 'decision', 'deny')))

    def settle(timeout=240):
        """Waits for the open prompt, and answers each permission request on the way."""
        deadline, since = time.time() + timeout, None
        while time.time() < deadline:
            answer_requests(events())
            # A turn that just started can still show the prompt of the turn before it.
            since = (since or time.time()) if prompt_open() else None
            if since and time.time() - since >= 5:
                return
            time.sleep(1)
        raise AssertionError(f'The prompt did not open: {conversation()}')

    def started_direct(resumes):
        """The facts of a direct session's start, from the app's log and the process list."""
        ready = wait_for('the direct session to take messages',
                         lambda: log_records('A direct session takes messages'), timeout=180, interval=1)[-1]
        started = log_records('Started an agent process for a direct session')[-1]
        require(ready.get('plan') not in (None, '', 'none'), f'The session started without a plan sign-in: {ready}')
        adopted = wait_for('the coordinator to take the session',
                           lambda: log_records("Started the coordinator's agent as a direct session"),
                           timeout=120, interval=1)[-1]
        require(adopted.get('resumed') == ('true' if resumes else 'false'), f'Unexpected resume state: {adopted}')
        agent.note_start(adopted)
        current = wait_for('the coordinator to run', lambda: (s := status()).get('agentState') == 'running' and s,
                           timeout=120)
        children = stream_processes(app_pid())
        require(len(children) == 1 and str(children[0]['pid']) == started.get('pid'),
                f'Expected one {agent.display} process of the app that talks to it: {children} {started}')
        text = screen()
        require(not agent.shows_in_terminal(text),
                f'The terminal shows {agent.display}, but the session is direct:\n{text[-800:]}')
        wait_for('the open prompt', prompt_open, timeout=120)
        return dict(log=ready, adopted=adopted, process=children[0], status=current, terminal=text[-300:])

    ui = chat_check.UI(check.artifacts, 0)

    def window_picture(name, right=0):
        """A still picture of the app's window, from the screen. The app's own capture needs automation
        mode, which skips the layout restore that this check uses. Never a recording: one from Terminal
        makes macOS show a consent prompt. `right` adds points at the right of the window, for a menu
        that opens past its edge."""
        frames = check.artifacts / f'{check.prefix}-frames'
        frames.mkdir(exist_ok=True)
        path = frames / f'{name}.png'
        ui.pid = app_pid()
        code, output = ui.run('window-frame', check=False)
        frame = output.split()[:4] if code == 0 and len(output.split()) >= 4 else None
        # An alert is the app's first window while it shows: the picture keeps the main window's place.
        if frame and float(frame[2]) >= 800:
            state['windowFrame'] = list(frame)
        frame = list(state.get('windowFrame') or frame or []) or None
        if frame and right:
            frame[2] = str(int(float(frame[2])) + right)
        rect = ','.join(frame) if frame else None
        done = subprocess.run(['screencapture', '-x', *(['-R', rect] if rect else []), str(path)],
                              capture_output=True, text=True, timeout=30)
        check.evidence['captures'].append(dict(step=name, rect=rect, path=str(path),
                                               ok=done.returncode == 0 and path.is_file(),
                                               error=(done.stdout + done.stderr).strip() or None))

    def show_coordinator():
        """Brings the check's app to the front with the coordinator's workspace, for a click in its window."""
        ui.pid = app_pid()
        _, trust = ui.run('status')
        require('trusted=true' in trust and 'locked=false' in trust, f'The real window cannot be used: {trust}')
        state['instance'].request('app_control.run_action', dict(
            id='workspace.select', args=dict(workspaceID=status()['workspaceID'])))
        ui.run('activate')
        wait_for("the coordinator's panel", lambda: ui.exists('coordinator.panel.actions'), timeout=30)

    def choose_continue_in_terminal(picture=None):
        """Opens the "…" menu of the coordinator's panel and chooses Continue in Terminal."""
        show_coordinator()
        # The press returns when the menu closes, or when Accessibility stops waiting for it.
        ui.run('press', 'coordinator.panel.actions', check=False)
        wait_for('Continue in Terminal in the menu',
                 lambda: ui.run('label-frame', 'Continue in Terminal', check=False)[0] == 0, timeout=30)
        if picture:
            window_picture(picture, right=110)
        ui.run('press-label', 'Continue in Terminal')

    def kill_app(child_deadline):
        """Kills the app as a crash does. Returns the seconds until its agent process was gone too."""
        children = stream_processes(app_pid())
        coordinator_check.wait_for_layout(runtime_home, '"isCoordinator"', '"resumeRecord"')
        state['instance'].kill()
        began = time.time()
        for child in children:
            wait_for(f"the agent process {child['pid']} to end after the app's death",
                     lambda pid=child['pid']: not alive(pid), timeout=child_deadline, interval=0.5)
        return dict(children=[c['pid'] for c in children], seconds=round(time.time() - began, 1))

    # 1. Start. The plan is known, and the checks of the start passed, before any message is taken.
    def start():
        launch(direct)
        opened = open_coordinator()
        require(opened.get('exists'), f'Open made no coordinator: {opened}')
        first_start = started_direct(resumes=False)
        capture('started')
        state['first'] = conversation()['conversationID']
        step('a direct session started with a plan sign-in and no terminal agent', version=version, **first_start)

    # 2. A message from the phone: a receipt under its own ID, a reply, and the prompt opens.
    def phone_message():
        _, _, answer = ask(word('DIRECT-ONE'), 'DIRECT-ONE')
        capture('a-message-and-its-reply')
        step('a phone message got its receipt and its reply', reply=answer['payload'].get('text'))

    # 3. A message from the Mac's side, through the coordinator's queue. A phone that was away reads
    #    what it missed from its cursor.
    def mac_message():
        before, cursor = gateway.events(state['first'])
        sent = cli('coordinator', 'send', word('DIRECT-MAC'))
        require(sent.get('delivery') == 'sent', f'The message was not given at the open prompt: {sent}')
        if agent.answers_other_senders_in_the_chat:
            reply('DIRECT-MAC', after=before[-1])
            wait_for('the prompt to open again', prompt_open, timeout=120)
        else:
            find(lambda e: e['kind'] == 'user_message' and 'DIRECT-MAC' in e['payload'].get('text', ''),
                 "the Mac's message in the conversation", after=before[-1])
            settle()
        missed, _ = gateway.events(state['first'], after=cursor)
        kinds = [e['kind'] for e in missed]
        require('user_message' in kinds and 'assistant_message' in kinds,
                f'A phone that returns did not get the turn it missed: {kinds}')
        step('a message from the Mac ran a turn, and a returning phone read it from its cursor',
             sent=sent, missedKinds=kinds, allowedRequests=list(state['allowed']))

    # 4. A wake at the open prompt: Toastty's timer digest starts a turn.
    def idle_wake():
        state['deny'] = True
        timer = cli('coordinator', 'wake', '--in', '60s')['wake']
        wake_event = find(lambda e: e['kind'] == 'user_message' and e['payload'].get('text', '').startswith(WAKE),
                          'the timer digest', timeout=150)
        settle()
        after_wake = status()
        # The timer that fired is gone. A coordinator with Toastty's CLI may set its next check in the
        # same turn, as its instructions say.
        require(timer.get('nextWakeAt') and after_wake['wake']['nextWakeAt'] != timer['nextWakeAt']
                and after_wake['wake']['pendingTaskCount'] == 0,
                f'The digest did not clear the timer {timer}: {after_wake}')
        step('a timer wake started a turn', timer=timer, digest=wake_event['payload'].get('text', '')[:400],
             deniedRequests=list(state['denied']))

    # 5. A busy turn. A queued phone message, a message from the Mac and a timer wake all wait for
    #    the end of the turn, and each then runs as a turn of its own.
    def busy_turn():
        state['deny'] = True
        timer = cli('coordinator', 'wake', '--in', '60s')['wake']
        time.sleep(30)
        busy_id = phone_send(sleeps(10, 'ALL-TEN-DONE'), 'busy')
        busy_receipt = receipt(busy_id)
        find(lambda e: e['kind'] == 'tool_started' and e['payload'].get('toolName') == agent.shell_tool,
             'the first sleep', after=busy_receipt)
        turn_epoch = wait_for('the turn to run', working, timeout=60)['inputControl']['turnEpoch']
        queued_id = phone_send(word('QUEUED-OK'), 'queued', mode='queue', epoch=turn_epoch)
        mac_queued = cli('coordinator', 'send', word('MAC-QUEUED-OK'))
        require(mac_queued.get('delivery') == 'queued', f'A message during a turn was not queued: {mac_queued}')
        capture('a-busy-turn-with-waiting-messages')
        done = reply('ALL-TEN-DONE', after=busy_receipt, timeout=300)
        queued_receipt = receipt(queued_id, 'queue')
        require(queued_receipt['sequence'] > done['sequence'], 'The queued message ran inside the busy turn')
        early = [e for e in events() if busy_receipt['sequence'] < e['sequence'] < done['sequence']
                 and e['kind'] == 'user_message']
        require(not early, f'A message entered the busy turn: {early}')
        reply('QUEUED-OK', after=queued_receipt)
        mac_reply = (reply('MAC-QUEUED-OK', after=done) if agent.answers_other_senders_in_the_chat else
                     find(lambda e: e['kind'] == 'user_message' and 'MAC-QUEUED-OK' in e['payload'].get('text', ''),
                          "the Mac's queued message in the conversation", timeout=240, after=done))
        second_wake = find(lambda e: e['kind'] == 'user_message' and e['payload'].get('text', '').startswith(WAKE),
                           'the timer digest after the busy turn', timeout=240, after=done)
        settle()
        wait_for('the queue to empty', lambda: status().get('queuedCount') == 0, timeout=120)
        settle()
        state['deny'] = False
        step('a queued phone message, a Mac message and a wake each ran after the busy turn',
             timer=timer, doneSequence=done['sequence'], queuedSequence=queued_receipt['sequence'],
             macReplySequence=mac_reply['sequence'], wakeSequence=second_wake['sequence'],
             deniedRequests=list(state['denied']))

    # 6. A steer enters the running turn, with a receipt of its own.
    def steered_turn():
        busy_id = phone_send(sleeps(10, 'SHOULD-NOT-FINISH'), 'busy')
        busy_receipt = receipt(busy_id)
        find(lambda e: e['kind'] == 'tool_started' and e['payload'].get('toolName') == agent.shell_tool,
             'the first sleep', after=busy_receipt)
        turn_epoch = wait_for('the turn to run', working, timeout=60)['inputControl']['turnEpoch']
        steer_id = phone_send('Change of plan: stop after the current sleep and reply with exactly: STEERED-OK',
                              'steer', mode='steer', epoch=turn_epoch)
        steer_receipt = receipt(steer_id, 'steer')
        reply('STEERED-OK', after=steer_receipt)
        wait_for('the prompt to open again', prompt_open, timeout=120)
        capture('a-steered-turn')
        step('a steer entered the running turn', receiptSequence=steer_receipt['sequence'])

    # 7. Stop. The request is taken; the prompt opens when Claude Code reports the turn's end.
    def stopped_turn():
        busy_id = phone_send(sleeps(30, 'SHOULD-NOT-FINISH-EITHER'), 'stopped')
        busy_receipt = receipt(busy_id)
        find(lambda e: e['kind'] == 'tool_started' and e['payload'].get('toolName') == agent.shell_tool,
             'the first sleep', after=busy_receipt)
        turn_epoch = wait_for('the turn to run', working, timeout=60)['inputControl']['turnEpoch']
        code, stopped = gateway.call('POST', '/api/conversation.interrupt', dict(
            protocolVersion='1.0', conversationID=state['first'], expectedTurnEpoch=turn_epoch))
        require(code == 200 and stopped.get('result') == dict(status='accepted'), f'Stop was not taken: {stopped}')
        after_stop = wait_for('the prompt to open after the stop', prompt_open, timeout=90)
        # The coordinator's row follows the stop too, and not only the chat.
        stopped_status = wait_for('the status to leave "working" after the stop',
                                  lambda: (s := status()).get('status') not in ('working', 'needs_approval') and s,
                                  timeout=20, interval=1).get('status')
        require(not any(e['kind'] == 'assistant_message' and 'SHOULD-NOT-FINISH-EITHER' in e['payload'].get('text', '')
                        for e in events()), 'The stopped turn ran to its end')
        ask(word('AFTER-STOP-OK'), 'AFTER-STOP-OK')
        step('a stop ended the turn and the next message ran', state=after_stop.get('state'),
             macStatusAfterStop=stopped_status)

    # 8. A permission request. A phone without approvals is refused. Then two phones answer at the
    #    same moment with different answers: one answer is taken, and the turn follows it.
    def permission_request():
        request_id = phone_send(agent.permission_prompt, 'permission')
        asked = receipt(request_id)
        permission = next_interaction('permission', 'the permission request')
        require('touch direct-allowed.txt' in (permission.get('permission') or {}).get('preview', ''),
                f'The request does not show the command: {permission}')
        waiting = status()
        capture('a-permission-request-waits')
        refused = phone_answer(permission, 'decision', 'allow', token=NO_APPROVAL_TOKEN)
        require(refused == dict(status='rejected', reason='approvals_disabled'), f'Not refused: {refused}')
        allow, deny = race(lambda: phone_answer(permission, 'decision', 'allow'),
                           lambda: phone_answer(permission, 'decision', 'deny', token=SECOND_TOKEN))
        taken = [r for r in (allow, deny) if r == dict(status='submitted')]
        require(len(taken) == 1 and sorted(r.get('status') for r in (allow, deny)) == ['rejected', 'submitted'],
                f'Expected exactly one answer to be taken: allow {allow}, deny {deny}')
        allowed = allow == dict(status='submitted')
        # The answer ends the wait at once. Claude Code's hooks report the
        # request and not its answer, so only the session's own report can.
        answered = status()
        require(waiting.get('status') == 'needs_approval' and answered.get('status') != 'needs_approval',
                f'The status did not follow the request and its answer: {waiting.get("status")}, then '
                f'{answered.get("status")}')
        late = phone_answer(permission, 'decision', 'deny' if allowed else 'allow')
        require(late.get('status') == 'rejected', f'A late answer was taken: {late}')
        if allowed:
            reply('TOUCH-RAN', after=asked)
        # A refusal may end the turn with no more words.
        wait_for('the prompt to open again', prompt_open, timeout=180)
        capture('the-permission-request-answered')
        require((folder / 'direct-allowed.txt').exists() == allowed, 'The command did not follow the answer taken')
        require(allowed or not any(e['kind'] == 'assistant_message' and 'TOUCH-RAN' in e['payload'].get('text', '')
                                   and e['sequence'] > asked['sequence'] for e in events()),
                'Claude reported a refused command as run')
        step('one of two answers to a permission request was taken, and the turn followed it',
             preview=permission['permission']['preview'], macStatus=waiting.get('status'),
             macStatusAfterAnswer=answered.get('status'), allow=allow, deny=deny, late=late)

    # 9. A question. The phone and the Mac answer at the same moment with different choices.
    def question():
        request_id = phone_send(agent.question_prompt, 'question')
        asked = receipt(request_id)
        question = next_interaction('question', 'the question')
        options = {o['label']: o['id'] for o in question['questions'][0]['options']}
        require({'Red', 'Blue'} <= set(options), f'The question lacks the two choices: {question}')
        card = wait_for('the Mac to present the card', lambda: (status().get('openQuestion') or {}).get('card'),
                        timeout=30, interval=1)

        def mac_answer():
            response = state['instance'].request('app_control.run_action', dict(
                id='coordinator.answer-question', args=dict(card=card, option='Blue')))
            return dict(status='submitted') if response.get('ok') else dict(status='rejected', reason=str(response)[:300])

        waiting = status()
        capture('a-question-waits')
        phone, mac = race(lambda: phone_answer(question, question['questions'][0]['id'], options['Red']), mac_answer)
        require(sorted(r.get('status') for r in (phone, mac)) == ['rejected', 'submitted'],
                f'Expected exactly one answer to be taken: phone {phone}, Mac {mac}')
        answered = status()
        require(waiting.get('status') == 'needs_approval' and answered.get('status') != 'needs_approval',
                f'The status did not follow the question and its answer: {waiting.get("status")}, then '
                f'{answered.get("status")}')
        winner = 'COLOR-RED' if phone.get('status') == 'submitted' else 'COLOR-BLUE'
        reply(winner, after=asked)
        wait_for('the prompt to open again', prompt_open, timeout=120)
        capture('the-question-answered')
        step('one of the phone\'s and the Mac\'s answers to a question was taken', phone=phone, mac=mac, reply=winner,
             macStatus=waiting.get('status'), macStatusAfterAnswer=answered.get('status'))

    # A Claude Code command that answers with text, sent as a message: the answer shows as the
    # coordinator's message, and the prompt opens again.
    def text_command():
        if not agent.has_text_commands:
            step(f'skipped: {agent.display} has no command that answers with text outside its terminal program')
            return
        request_id = phone_send('/model', 'model')
        answer = find(lambda e: e['kind'] == 'assistant_message' and 'Current model' in e['payload'].get('text', ''),
                      'the answer of /model', timeout=60)
        wait_for('the prompt to open after the command', prompt_open, timeout=60)
        step('a command that answers with text gave its answer as a message', request=request_id,
             answer=answer['payload'].get('text', '')[:200])

    # 10. Compaction at the open prompt, then one message: one turn.
    def compaction():
        compact_id = phone_send('/compact', 'compact')
        wait_for('the compaction to start and end', agent.compacted, timeout=300, interval=2)
        wait_for('the prompt to open after the compaction', prompt_open, timeout=180)
        after_id, got, _ = ask(word('AFTER-COMPACT-OK'), 'AFTER-COMPACT-OK', 'after-compact')
        time.sleep(8)
        listed = events()
        receipts = [e for e in listed if e['kind'] == 'user_message' and e['payload'].get('clientRequestID') == after_id]
        answers = [e for e in listed if e['kind'] == 'assistant_message' and e['sequence'] > got['sequence']
                   and 'AFTER-COMPACT-OK' in e['payload'].get('text', '')]
        received = [t for t in user_texts() if 'AFTER-COMPACT-OK' in t]
        require(len(receipts) == 1 and len(answers) == 1 and len(received) == 1,
                f'Expected one turn after the compaction: {len(receipts)} receipts, {len(answers)} replies, '
                f'{len(received)} messages in the transcript')
        step('a message after a compaction at the open prompt ran one turn', compactRequest=compact_id)

    # The handoff: Continue in Terminal is refused during a turn. At the open prompt it ends the direct
    # session's process and resumes the same conversation in a Claude Code in the coordinator's terminal.
    def continue_in_terminal():
        if agent.name != 'claude':
            step(f'skipped: {agent.display} has no Continue in Terminal and no Sign In')
            return
        child = stream_processes(app_pid())[0]['pid']
        conversation_id = conversation()['conversationID']
        show_coordinator()
        window_picture('handoff-01-chat-of-the-direct-session')
        # The header has no Terminal while a direct session runs and the chat shows: its terminal is a
        # plain shell. Required at the end, so that a failure here does not stop the handoff that the
        # next part needs.
        header_without_terminal = (ui.exists('coordinator.chat.composer')
                                   and not ui.exists('coordinator.panel.mode-toggle'))

        # Long enough for the clicks: a turn that ended first would let the handoff happen here.
        busy_id = phone_send(sleeps(10, 'HANDOFF-BUSY-DONE'), 'handoff-busy')
        busy_receipt = receipt(busy_id)
        find(lambda e: e['kind'] == 'tool_started' and e['payload'].get('toolName') == 'Bash', 'the first sleep',
             after=busy_receipt)
        mark = len(log_records('The coordinator refused a command for its terminal'))
        choose_continue_in_terminal(picture='handoff-02-continue-in-terminal-in-the-menu')
        refused = wait_for('the refusal', lambda: log_records(
            'The coordinator refused a command for its terminal')[mark:], timeout=30)[-1]
        require(refused.get('command') == 'continue_in_terminal' and 'Stop the turn' in refused.get('reason', ''),
                f'Unexpected refusal: {refused}')
        # The app answers no request on its socket while the alert shows, so the alert goes first. A turn
        # that still runs after it also ran at the refusal.
        time.sleep(1.5)  # the alert fades in
        window_picture('handoff-03-refused-during-a-turn')
        ui.run('press-label', 'OK')
        require(working(), f'The turn ended before the refusal, so the check proves nothing: {conversation()}')
        require(alive(child) and stream_processes(app_pid()), 'The refused handoff ended the direct session')
        reply('HANDOFF-BUSY-DONE', after=busy_receipt, timeout=400)
        settle()
        step('Continue in Terminal was refused while a turn ran, and the turn finished', refusal=refused)
        # After a turn, so that the conversation has its transcript file also when this part runs alone.
        files = sorted(p.name for p in agent.project.glob('*.jsonl'))

        mark_log()
        choose_continue_in_terminal()
        wait_for('the direct session\'s process to end', lambda: not alive(child), timeout=30)
        # A message that the user sends now, before Claude Code is up in the terminal, waits in the queue
        # for the terminal's prompt.
        queued = cli('coordinator', 'send', word('QUEUED-FOR-TERMINAL'))
        require(queued.get('delivery') == 'queued', f'The message did not wait in the queue: {queued}')
        moved = wait_for('the launch in the terminal', lambda: log_records(
            "Moved the coordinator's direct session to its terminal"), timeout=60)[-1]

        def composer():
            text = screen()
            return text if '❯' in text and ('for shortcuts' in text or 'shift+tab to cycle' in text) else None

        wait_for("Claude Code's composer in the terminal", composer, timeout=180)
        require(not stream_processes(app_pid()), f'A stream-json process stayed: {stream_processes(app_pid())}')
        current = wait_for('the coordinator to run in the terminal',
                           lambda: (s := status()).get('agentState') == 'running' and s, timeout=120)
        require(current.get('sessionID') == moved.get('session_id'), f'Another session runs: {current} {moved}')
        wait_for('the reply to the queued message in the terminal', lambda: any(
            r.get('type') == 'assistant' and 'QUEUED-FOR-TERMINAL' in json.dumps((r.get('message') or {}).get('content'))
            for r in transcript_records()), timeout=240, interval=2)
        require(sorted(p.name for p in agent.project.glob('*.jsonl')) == files,
                f'The terminal started another conversation: {sorted(p.name for p in agent.project.glob("*.jsonl"))}')
        require(conversation()['conversationID'] == conversation_id, 'The chat got another conversation')
        # The chat reads the terminal's turn: the reply is in the conversation, and the prompt opens again.
        reply('QUEUED-FOR-TERMINAL')
        wait_for('the open prompt in the terminal', prompt_open, timeout=120)
        window_picture('handoff-04-claude-code-in-the-terminal')
        # Claude Code runs in the terminal: the header has Chat, and Terminal again once the chat shows.
        require(ui.has_label('Show Chat'), 'The header has no Chat button while the terminal shows')
        ui.run('press', 'coordinator.panel.mode-toggle')
        wait_for('the Terminal button in the header of the chat', lambda: ui.exists('coordinator.chat.composer')
                 and ui.exists('coordinator.panel.mode-toggle'), timeout=30)
        window_picture('handoff-05-terminal-button-for-claude-code-in-the-terminal')
        require(header_without_terminal, 'The header of the chat of a direct session had the Terminal button')
        step('Continue in Terminal moved the same conversation to the terminal, and the waiting message ran there',
             moved=moved, queued=queued, screen=screen()[-400:])

    # The way back: the setting is still on, so the next launch goes on with the conversation as a
    # direct session, and it has what was said in the terminal.
    def back_to_a_direct_session():
        if agent.name != 'claude':
            step(f'skipped: {agent.display} has no Continue in Terminal and no Sign In')
            return
        conversation_id = conversation()['conversationID']
        files = sorted(p.name for p in agent.project.glob('*.jsonl'))
        coordinator_check.wait_for_layout(runtime_home, '"isCoordinator"', '"resumeRecord"')
        state['instance'].kill()
        time.sleep(3)
        mark_log()
        launch(direct)
        resumed = started_direct(resumes=True)
        require(conversation()['conversationID'] == conversation_id, 'The relaunch gave the conversation a new ID')
        ask('Use no tools. A message in this conversation asked you for one word that starts with QUEUED. Reply '
            'with exactly that word and nothing else.', 'QUEUED-FOR-TERMINAL', 'memory-of-the-terminal')
        require(sorted(p.name for p in agent.project.glob('*.jsonl')) == files,
                f'The relaunch started another conversation: {sorted(p.name for p in agent.project.glob("*.jsonl"))}')
        step('the next launch went on with the conversation as a direct session', resumed=resumed['process']['command'][-200:])

    # 11. The conversation's place is gone: closing the coordinator's workspace ends the process.
    def closed_workspace():
        child = stream_processes(app_pid())[0]['pid']
        workspace_id = status()['workspaceID']
        state['instance'].request('app_control.run_action', dict(id='workspace.close', args=dict(workspaceID=workspace_id)))
        wait_for('the coordinator to be gone', lambda: not status().get('exists'), timeout=30)
        wait_for('the agent process to end with its workspace', lambda: not alive(child), timeout=30)
        require(not stream_processes(app_pid()), f'An agent process stayed: {stream_processes(app_pid())}')
        step('closing the workspace ended the agent process', pid=child)

    # 12. A second start in the same app, then a crash at the open prompt. The relaunched app goes on
    #     with the same conversation, which remembers its first answer.
    def crash_at_the_prompt():
        if status().get('exists'):
            # The part before did not close the first coordinator. Go on with it.
            second_start = dict(log='the first coordinator, which is still open')
        else:
            mark_log()
            opened = open_coordinator()
            require(opened.get('exists'), f'Open made no second coordinator: {opened}')
            second_start = started_direct(resumes=False)
            require(conversation()['conversationID'] != state.get('first'),
                    'The second coordinator has the conversation of the first')
        state['second'] = conversation()['conversationID']
        ask(word('SECOND-ONE'), 'SECOND-ONE')
        state['files'] = agent.conversations()
        death = kill_app(child_deadline=30)
        mark_log()
        launch(direct)
        resumed = started_direct(resumes=True)
        require(agent.resumed_process(resumed['process']['command']), f"Not resumed: {resumed['process']}")
        require(conversation()['conversationID'] == state['second'], 'The relaunch gave the conversation a new ID')
        history = events()
        require(any(e['kind'] == 'assistant_message' and 'SECOND-ONE' in e['payload'].get('text', '') for e in history),
                'The relaunched app does not show the conversation\'s history')
        _, got, _ = ask('Use no tools. What was the one word of your first answer in this conversation? Reply with '
                        'exactly that word and nothing else.', 'SECOND-ONE', 'memory')
        require(agent.conversations() == state['files'],
                f'The relaunch started another conversation: {agent.conversations()}')
        capture('resumed-after-a-crash')
        step('after a crash at the open prompt the same conversation went on', secondStart=second_start['log'],
             childEnded=death, resumed=resumed['process']['command'][-200:])

    # 13. A crash during a turn, right after a send. The message is in the conversation once, nothing
    #     is sent again, and the next message runs.
    def crash_during_a_turn():
        crash_text = sleeps(30, 'SHOULD-NOT-FINISH-AFTER-CRASH')
        crash_id = phone_send(crash_text, 'crash')
        crash_receipt = receipt(crash_id)
        find(lambda e: e['kind'] == 'tool_started' and e['payload'].get('toolName') == agent.shell_tool,
             'the first sleep', after=crash_receipt)
        # A process that went on with the turn would write to the same transcript as the resumed one.
        death = kill_app(child_deadline=15)
        tool_calls = crashed_turn_tool_calls()
        mark_log()
        launch(direct)
        started_direct(resumes=True)
        # The relaunch read the cut-off message against the agent's transcript: the agent had taken it.
        recovered = log_records("Read the direct session's unfinished turn against its transcript")
        require(recovered and recovered[-1].get('taken') == '1' and recovered[-1].get('resumes') == 'true',
                f'The relaunch did not find the cut-off turn: {recovered}')
        time.sleep(15)
        copies = [t for t in user_texts() if 'SHOULD-NOT-FINISH-AFTER-CRASH' in t]
        require(len(copies) == 1, f'The message of the crashed turn is in the transcript {len(copies)} times')
        notice = cut_off_notice()
        ask(word('AFTER-CRASH-OK'), 'AFTER-CRASH-OK', 'after-crash')
        copies = [t for t in user_texts() if 'SHOULD-NOT-FINISH-AFTER-CRASH' in t]
        require(len(copies) == 1, f'The message of the crashed turn was sent again: {len(copies)} copies')
        require(crashed_turn_tool_calls() == tool_calls,
                f'The turn went on after the crash: {tool_calls} tool calls then, {crashed_turn_tool_calls()} now')
        step('after a crash during a turn nothing was sent again and the next message ran', childEnded=death,
             toolCallsOfTheCutOffTurn=tool_calls, cutOffNotice=notice)

    def cut_off_notice():
        """With --frames, the chat's notice of the cut-off turn, read through Accessibility: it names the
        conversation's agent. Without --frames the chat is not in a window, and the check reads nothing."""
        if not frames:
            return None
        cli('coordinator', 'open')
        ui = load('coordinator_chat_check', 'remote-coordinator-chat-check.py').UI(check.artifacts, app_pid())
        expected = f'Toastty or {agent.display} quit during it'
        text = wait_for('the cut-off notice to name the agent',
                        lambda: (t := ui.texts('coordinator.chat.notice')) and expected in t and t, timeout=60)
        capture('cut-off-notice')
        return text[-400:]

    crashed_turn_tool_calls = agent.sleep_calls

    def message(request_id, timeout=180):
        return find(lambda e: e['kind'] == 'user_message' and e['payload'].get('clientRequestID') == request_id,
                    f'the message {request_id}', timeout=timeout)

    def copies(marker):
        """How many messages that the agent received as the user's have `marker`."""
        return len([t for t in user_texts() if marker in t])

    # 14. What a paired phone reads and does after a quit. A message that a phone queued waits through
    #     a kill of the app as a held "not sent" entry, and the phone lets it go. The phone reads the
    #     cut-off turn and dismisses its notice. After Claude Code ends by itself, the phone reads why,
    #     resumes the agent, and the conversation keeps its ID; the phone then sends the cut-off
    #     message again.
    def phone_after_a_quit():
        settle()
        conversation_id = conversation()['conversationID']
        require('cutOffTurn' not in queue() and 'endedAgent' not in queue(),
                f'The queue has a notice before any quit: {queue()}')

        # a. A phone's queued message, and a kill of the app during the turn it waited for.
        busy_id = phone_send(sleeps(10, 'SHOULD-NOT-FINISH-AFTER-KILL'), 'kill-busy')
        busy_receipt = receipt(busy_id)
        find(lambda e: e['kind'] == 'tool_started' and e['payload'].get('toolName') == agent.shell_tool,
             'the first sleep', after=busy_receipt)
        turn_epoch = wait_for('the turn to run', working, timeout=60)['inputControl']['turnEpoch']
        queued_id = phone_send(word('PHONE-KEPT-OK'), 'kept', mode='queue', epoch=turn_epoch)
        # A steer goes to the process at once. Claude Code holds it until the
        # running tool call ends, so the kill right after it comes before
        # Claude takes it, as a rule. Codex may take it at once.
        steer_id = phone_send(word('PHONE-STEER-OK'), 'steer', mode='steer', epoch=turn_epoch)
        death = kill_app(child_deadline=15)
        mark_log()
        launch(direct)
        started_direct(resumes=True)
        require(conversation()['conversationID'] == conversation_id, 'The relaunch gave the conversation a new ID')
        after_kill = wait_for('the phone\'s message as a held entry',
                              lambda: (q := queue()).get('entries') and q.get('cutOffTurn') and q, timeout=60)
        held = [e for e in after_kill['entries'] if e.get('isHeld')]
        kept_rows = [e for e in held if e['id'] == queued_id]
        require(len(kept_rows) == 1 and kept_rows[0].get('quitBeforeTaken') is True
                and 'PHONE-KEPT-OK' in kept_rows[0]['text'] and after_kill.get('heldSetToken'),
                f'The phone\'s queued message did not come back as a held "not sent" entry: {after_kill}')
        # The steer: Claude never took it, so it is a held row under a new ID that names the phone's.
        # If Claude took it in the moment before the kill, it is in the transcript and has no row.
        steer_rows = [e for e in held if e.get('originalID') == steer_id]
        # The relaunch's recovery counts the busy turn's message, and the steer if Claude took it.
        recovery = log_records("Read the direct session's unfinished turn against its transcript")
        require(recovery and recovery[-1].get('taken') in ('1', '2'), f'No recovery of the cut-off turn: {recovery}')
        steer_taken = recovery[-1].get('taken') == '2'
        require((len(steer_rows) == 1 and steer_rows[0]['id'] != steer_id and steer_rows[0].get('quitBeforeTaken') is True
                 and not steer_taken) or (not steer_rows and steer_taken),
                f'The phone\'s steer is neither a recovered row that names its ID nor taken: {after_kill} {recovery}')
        require(not any(e['id'] == steer_id for e in after_kill['entries']), f'The steer kept its ID: {after_kill}')
        cut_off = after_kill['cutOffTurn']
        require(cut_off.get('id') and 'sleep 4' in cut_off.get('message', ''),
                f'The queue does not name the cut-off turn: {after_kill}')
        time.sleep(15)
        require(copies('PHONE-KEPT-OK') == 0 and copies('SHOULD-NOT-FINISH-AFTER-KILL') == 1
                and (steer_taken or copies('PHONE-STEER-OK') == 0),
                'Toastty sent a message again without the user')
        # Dismiss from the phone. A tap that names another notice changes nothing.
        require(queue_action('coordinator_dismiss_cut_off', conversation_id, clientRequestID='another-notice') == 'stale',
                'A Dismiss that names another notice was taken')
        require(queue().get('cutOffTurn') == cut_off, 'A stale Dismiss changed the notice')
        dismissed = queue_action('coordinator_dismiss_cut_off', conversation_id, clientRequestID=cut_off['id'])
        require(dismissed == 'updated', f'The phone\'s Dismiss gave {dismissed}')
        wait_for('the queue without the notice', lambda: 'cutOffTurn' not in queue(), timeout=30)
        # Resume from the phone: the held message goes, under the ID that the phone gave it.
        let_go = queue_action('coordinator_resume', conversation_id, heldSetToken=after_kill['heldSetToken'])
        require(let_go == 'updated', f'The phone\'s Resume of the held message gave {let_go}')
        kept = message(queued_id)
        reply('PHONE-KEPT-OK', after=kept)
        require(copies('PHONE-KEPT-OK') == 1, f"The phone's message is in the transcript {copies('PHONE-KEPT-OK')} times")
        if steer_rows:
            reply('PHONE-STEER-OK', after=message(steer_rows[0]['id']))
        settle()
        if steer_rows:
            require(copies('PHONE-STEER-OK') == 1,
                    f"The phone's steer is in the transcript {copies('PHONE-STEER-OK')} times")

        # b. The agent ends by itself during a turn. The app keeps running. Take the agent's
        #    conversations here: when this part runs first, the agent wrote none before part a.
        files = agent.conversations()
        end_id = phone_send(sleeps(2, 'RAN-AFTER-SEND-AGAIN'), 'end')
        end_receipt = receipt(end_id)
        find(lambda e: e['kind'] == 'tool_started' and e['payload'].get('toolName') == agent.shell_tool,
             'the first sleep', after=end_receipt)
        child = stream_processes(app_pid())[0]['pid']
        os.kill(child, 9)
        ended = wait_for('the phone to read that the agent ended', lambda: (q := queue()).get('endedAgent') and q,
                         timeout=60)
        ended_agent = ended['endedAgent']
        require(f'{agent.display} ended' in ended_agent.get('reason', '')
                and ended_agent.get('resumableConversationID') == conversation_id
                and not ended.get('conversationID'),
                f'The queue does not say that the agent ended, with its conversation to resume: {ended}')
        listed_while_ended = conversation() is not None
        require(queue_action('coordinator_resume_agent', str(uuid.uuid4()).upper()) == 'stale',
                'A Resume that names another conversation was taken')
        require(status().get('agentState') == 'notRunning', f'A stale Resume started the agent: {status()}')
        mark_log()
        resumed_by_phone = queue_action('coordinator_resume_agent', conversation_id)
        require(resumed_by_phone == 'updated', f'The phone\'s Resume of the agent gave {resumed_by_phone}')
        resumed = started_direct(resumes=True)
        require(agent.resumed_process(resumed['process']['command']), f"Not resumed: {resumed['process']}")
        after_resume = conversation()['conversationID']
        require(after_resume == conversation_id,
                f'The conversation has a new ID after Resume: {conversation_id} became {after_resume}')
        require(agent.conversations() == files, f'Resume started another conversation: {agent.conversations()}')
        again = wait_for('the cut-off turn after Resume', lambda: (q := queue()).get('cutOffTurn') and q, timeout=60)
        require('endedAgent' not in again and again.get('conversationID') == conversation_id,
                f'The queue still says that the agent ended: {again}')
        require(copies('RAN-AFTER-SEND-AGAIN') == 1, 'The cut-off message was sent again without the user')
        # Send Again from the phone: the same text runs as a new message, and the notice goes.
        last = events()[-1]
        sent_again = queue_action('coordinator_send_cut_off_again', conversation_id,
                                  clientRequestID=again['cutOffTurn']['id'])
        require(sent_again == 'updated', f'The phone\'s Send Again gave {sent_again}')
        reply('RAN-AFTER-SEND-AGAIN', after=last, timeout=300)
        require(copies('RAN-AFTER-SEND-AGAIN') == 2,
                f"The cut-off message is in the transcript {copies('RAN-AFTER-SEND-AGAIN')} times after Send Again")
        wait_for('the queue without the notice', lambda: 'cutOffTurn' not in queue(), timeout=30)
        settle()
        state['files'] = agent.conversations()
        step('a phone read the states after a quit, and its actions reached the Mac', childEnded=death,
             heldAfterKill=held, steerID=steer_id, steerTakenBeforeKill=steer_taken, cutOffAfterKill=cut_off, endedAgent=ended_agent, listedWhileEnded=listed_while_ended,
             conversationBeforeResume=conversation_id, conversationAfterResume=after_resume,
             cutOffAfterResume=again['cutOffTurn'], resumed=resumed['process']['command'][-200:])

    def phone_send_file(text, name, epoch, filename, data, token=steer.TOKEN, request_id=None):
        """A message with one attached file, which a paired phone queues during a turn. Returns its request ID."""
        request_id = request_id or next_id(name)
        body = dict(conversationID=conversation()['conversationID'], clientRequestID=request_id,
                    expectedInputEpoch=epoch, text=text, deliveryMode='queue',
                    attachments=[dict(id=str(uuid.uuid4()).upper(), filename=filename,
                                      data=base64.b64encode(data).decode())])
        code, result = gateway.call('POST', '/api/conversation.message.send-with-attachments', body, token=token)
        require(code == 200 and result.get('status') == 'queued', f"The phone's message with a file was not queued: {code} {result}")
        return request_id

    def uploads():
        """The folders of the files that paired phones uploaded, which Toastty keeps for 7 days."""
        root = runtime_home / 'remote-access/attachments'
        return sorted(path for path in root.glob('*') if path.is_dir()) if root.is_dir() else []

    def queued_during_a_turn(marker, name):
        """A phone's message, queued while a turn of sleeps runs. Returns its request ID and the turn's epoch."""
        busy_id = phone_send(sleeps(4, f'{marker}-BUSY'), f'{name}-busy')
        busy_receipt = receipt(busy_id)
        find(lambda e: e['kind'] == 'tool_started' and e['payload'].get('toolName') == agent.shell_tool,
             'the first sleep', after=busy_receipt)
        epoch = wait_for('the turn to run', working, timeout=60)['inputControl']['turnEpoch']
        return phone_send(word(f'{marker}-OK'), name, mode='queue', epoch=epoch), epoch

    def held_rows(request_ids, description, timeout=90):
        """The coordinator's queue once it holds each message as one that was not sent, under the phone's ID."""
        def holds():
            current = queue()
            held = {e['id']: e for e in current.get('entries', []) if e.get('isHeld')}
            return current if all(i in held for i in request_ids) else None
        current = wait_for(description, holds, timeout=timeout)
        rows = {e['id']: e for e in current['entries'] if e['id'] in request_ids}
        require(all(r.get('quitBeforeTaken') is True for r in rows.values()) and current.get('heldSetToken'),
                f'The phone\'s messages are not held as not sent: {current}')
        return current, rows

    # 15. The agent ends by itself while a phone's messages wait in the conversation's queue. The
    #     coordinator holds them as "not sent" entries under the phone's IDs, with the file copied into
    #     its folder, and nothing runs until the phone lets them go.
    def phone_queue_when_the_agent_ends():
        settle()
        conversation_id = conversation()['conversationID']
        text_id, epoch = queued_during_a_turn('HELD-TEXT', 'held-text')
        before = set(uploads())
        file_id = phone_send_file(word('HELD-FILE-OK'), 'held-file', epoch, 'phone-photo.png', PHONE_PNG)
        upload = sorted(set(uploads()) - before)
        require(len(upload) == 1, f'The phone\'s file was not stored as one upload: {uploads()}')
        child = stream_processes(app_pid())[0]['pid']
        mark_log()
        os.kill(child, 9)
        ended, rows = held_rows((text_id, file_id), "the phone's messages held after the agent's end")
        require(ended.get('endedAgent') and not ended.get('conversationID'),
                f'The queue does not say that the agent ended: {ended}')
        require(rows[file_id].get('fileNames') == ['phone-photo.png'], f'The held message lost its file: {rows}')
        held_log = log_records("Held the messages that waited for the coordinator's ended conversation")
        require(held_log and held_log[-1].get('count') == '2' and held_log[-1].get('keeps_uploads') == '0',
                f'The coordinator did not hold both messages: {held_log}')
        copies_on_disk = sorted((folder / 'attachments').glob('*/phone-photo.png'))
        require(len(copies_on_disk) == 1 and copies_on_disk[0].read_bytes() == PHONE_PNG,
                f"The file is not in the coordinator's folder: {copies_on_disk}")
        wait_for('the upload to go', lambda: not upload[0].exists(), timeout=30)
        # Resume from the phone starts the agent. The held messages wait for the phone.
        mark_log()
        resumed = queue_action('coordinator_resume_agent', conversation_id)
        require(resumed == 'updated', f'The phone\'s Resume of the agent gave {resumed}')
        started_direct(resumes=True)
        time.sleep(15)
        require(copies('HELD-TEXT-OK') == 0 and copies('HELD-FILE-OK') == 0,
                'Toastty sent a held message without the user')
        after_resume, _ = held_rows((text_id, file_id), 'the held messages after Resume', timeout=30)
        let_go = queue_action('coordinator_resume', conversation_id, heldSetToken=after_resume['heldSetToken'])
        require(let_go == 'updated', f'The phone\'s Resume of the held messages gave {let_go}')
        reply('HELD-TEXT-OK', after=message(text_id))
        reply('HELD-FILE-OK', after=message(file_id))
        settle()
        require(copies('HELD-TEXT-OK') == 1 and copies('HELD-FILE-OK') == 1,
                f"The held messages are in the transcript {copies('HELD-TEXT-OK')} and {copies('HELD-FILE-OK')} times")
        file_texts = [t for t in user_texts() if 'HELD-FILE-OK' in t]
        require(copies_on_disk[0].parent.name in file_texts[0] and 'phone-photo.png' in file_texts[0],
                f"The message does not name the coordinator's copy: {file_texts}")
        step('the agent ended with two phone messages waiting: both were held as not sent, the file moved into the '
             "coordinator's folder, and each ran once after the phone let them go",
             held=rows, heldLog=held_log[-1], copy=str(copies_on_disk[0]), deliveredText=file_texts[0][-300:])

    # 16. A phone's message has the name of the folder that holds the Mac's attached file as its ID. After
    #     the agent ended, the phone removes its held row: only the phone's own file goes. The conversation
    #     refuses the ID of a message that it took, so the ID is in small letters, which name the same folder.
    def phone_remove_keeps_the_macs_file():
        settle()
        helper, source = check.root / 'drag-source', check.root / 'mac-image.png'
        subprocess.run(['swiftc', '-O', str(HERE / 'drag-source.swift'), '-o', str(helper)], check=True, timeout=300)
        load('attachments_check', 'remote-coordinator-attachments-check.py').solid_png(source, (40, 80, 220))
        show_coordinator()
        subprocess.run([str(helper), 'copy-png', str(source)], check=True, timeout=30)
        ui.run('focus', 'coordinator.chat.composer')
        time.sleep(0.5)
        ui.run('key', 'cmd-v')
        wait_for('the pasted image as an attachment', lambda: ui.exists('coordinator.chat.attachments'), timeout=20)
        before = events()[-1:]
        ui.send(word('MAC-FILE-OK'))
        reply('MAC-FILE-OK', after=before[0] if before else None)
        settle()
        mac_files = sorted((folder / 'attachments').glob('*/Pasted-image.png'))
        require(len(mac_files) == 1, f"The Mac's file is not in the coordinator's folder: {mac_files}")
        mac_file, mac_bytes = mac_files[0], mac_files[0].read_bytes()

        conversation_id = conversation()['conversationID']
        _, epoch = queued_during_a_turn('OTHER-PHONE-ROW', 'other-row')
        request_id = phone_send_file(word('REMOVED-ROW'), 'removed-row', epoch, 'phone-photo.png', PHONE_PNG,
                                     request_id=mac_file.parent.name.lower())
        known = set((folder / 'attachments').glob('*/phone-photo.png'))
        mark_log()
        os.kill(stream_processes(app_pid())[0]['pid'], 9)
        _, rows = held_rows((request_id,), "the phone's message held after the agent's end")
        phone_copy = sorted(set((folder / 'attachments').glob('*/phone-photo.png')) - known)
        require(len(phone_copy) == 1 and phone_copy[0].parent != mac_file.parent,
                f"The phone's file has no folder of its own: {phone_copy}")
        mark_log()
        resumed = queue_action('coordinator_resume_agent', conversation_id)
        require(resumed == 'updated', f'The phone\'s Resume of the agent gave {resumed}')
        started_direct(resumes=True)
        removed = queue_action('coordinator_remove', conversation_id, clientRequestID=request_id)
        require(removed == 'updated', f'The phone\'s Remove gave {removed}')
        require(not any(e['id'] == request_id for e in queue()['entries']), f'The row stayed: {queue()}')
        left = sorted(str(path.relative_to(folder)) for path in (folder / 'attachments').glob('*/*'))
        require(not phone_copy[0].parent.exists(), f"Remove left the phone's file: {left}")
        require(mac_file.is_file() and mac_file.read_bytes() == mac_bytes, f"Remove deleted the Mac's file: {left}")
        # The other row goes too, so that the next part starts with an empty queue.
        for entry in queue()['entries']:
            queue_action('coordinator_remove', conversation_id, clientRequestID=entry['id'])
        require(mac_file.is_file(), "Remove of the other row deleted the Mac's file")
        require(copies('REMOVED-ROW') == 0, 'Toastty sent the removed message')
        settle()
        step("a phone removed its held row, whose ID named the folder of the Mac's file: only the phone's own file went",
             requestID=request_id, macFile=str(mac_file), phoneFile=str(phone_copy[0]), row=rows[request_id],
             filesAfterRemove=left)

    # 17. A coordinator in a terminal. A phone's queued message waits through a kill of the app, and
    #     through the end of the agent in the terminal: each time it is held as not sent, and it runs once
    #     after the phone lets it go. Toastty follows a terminal Codex session only with its hooks, so the
    #     part is Claude Code's only.
    def phone_queue_in_a_terminal():
        if agent.name != 'claude':
            step(f'skipped: Toastty follows a terminal {agent.display} session only with its hooks')
            return
        if not any(e['kind'] == 'assistant_message' for e in events()):
            ask(word('BEFORE-TERMINAL-QUEUE'), 'BEFORE-TERMINAL-QUEUE', 'before-terminal-queue')
        queue_file = runtime_home / 'coordinator-queue.json'

        def in_the_terminal(description):
            wait_for(description, lambda: (s := status()).get('agentState') == 'running' and s.get('sessionID') and s,
                     timeout=180)
            wait_for(f"{agent.display}'s composer in the terminal", lambda: agent.terminal_composer(screen()), timeout=180)
            require(not stream_processes(app_pid()), 'A direct session started with the setting off')
            settle()
            return conversation()['conversationID']

        def terminal_agent_pids():
            """The agent's processes below the app that are not a direct session's."""
            rows, children = {}, {}
            for line in subprocess.check_output(['ps', '-axo', 'pid=,ppid=,command='], text=True).splitlines():
                parts = line.split(None, 2)
                if len(parts) == 3:
                    rows[int(parts[0])] = parts[2]
                    children.setdefault(int(parts[1]), []).append(int(parts[0]))
            below, found = list(children.get(app_pid(), [])), []
            while below:
                pid = below.pop()
                below.extend(children.get(pid, []))
                command = rows.get(pid, '')
                if Path(command.split()[0]).name == Path(agent.cli).name and agent.process_marker not in command:
                    found.append(pid)
            return found

        kill_app(child_deadline=30)
        mark_log()
        launch(terminal)
        conversation_id = in_the_terminal(f'{agent.display} to run in the terminal')

        # a. A kill of the app while the phone's message waits.
        kept_id, _ = queued_during_a_turn('TERMINAL-KEPT', 'terminal-kept')
        wait_for("the saved copy of the phone's message", lambda: queue_file.is_file() and kept_id in queue_file.read_text(),
                 timeout=30)
        kill_app(child_deadline=30)
        mark_log()
        launch(terminal)
        conversation_id = in_the_terminal(f'{agent.display} to be resumed in the terminal')
        after_kill, kept_rows = held_rows((kept_id,), "the phone's message held after the kill")
        time.sleep(10)
        require(copies('TERMINAL-KEPT-OK') == 0, 'Toastty sent the held message without the user')
        let_go = queue_action('coordinator_resume', conversation_id, heldSetToken=after_kill['heldSetToken'])
        require(let_go == 'updated', f'The phone\'s Resume of the held message gave {let_go}')
        reply('TERMINAL-KEPT-OK')
        settle()
        require(copies('TERMINAL-KEPT-OK') == 1, f"The kept message is in the transcript {copies('TERMINAL-KEPT-OK')} times")

        # b. The agent in the terminal ends by itself while the phone's message waits.
        ended_id, _ = queued_during_a_turn('TERMINAL-ENDED', 'terminal-ended')
        pids = terminal_agent_pids()
        require(pids, f'No {agent.display} process in the terminal')
        mark_log()
        for pid in pids:
            os.kill(pid, 9)
        wait_for('the agent to end', lambda: status().get('agentState') == 'notRunning', timeout=60)
        after_end, ended_rows = held_rows((ended_id,), "the phone's message held after the agent's end")
        held_log = log_records("Held the messages that waited for the coordinator's ended conversation")
        require(held_log and held_log[-1].get('count') == '1', f'The coordinator did not hold the message: {held_log}')
        # Open on the Mac goes on with the conversation in the terminal. The message waits for the phone.
        open_coordinator()
        conversation_id = in_the_terminal(f'{agent.display} to go on in the terminal')
        time.sleep(10)
        require(copies('TERMINAL-ENDED-OK') == 0, 'Toastty sent the held message without the user')
        current, _ = held_rows((ended_id,), 'the held message after Open', timeout=30)
        let_go = queue_action('coordinator_resume', conversation_id, heldSetToken=current['heldSetToken'])
        require(let_go == 'updated', f'The phone\'s Resume of the held message gave {let_go}')
        reply('TERMINAL-ENDED-OK')
        settle()
        require(copies('TERMINAL-ENDED-OK') == 1,
                f"The message is in the transcript {copies('TERMINAL-ENDED-OK')} times")
        step("a terminal coordinator held the phone's queued message after a kill of the app and after its agent's "
             'end, and each ran once after the phone let it go',
             afterKill=kept_rows, afterEnd=ended_rows, heldLog=held_log[-1], killed=pids, screen=screen()[-400:])

    # 18. The way back: with the setting off, the same conversation goes on in the terminal. The part
    #     makes its own record of the agent's conversations before it stops the app, so it also runs alone.
    def terminal_again():
        if not any(e['kind'] == 'assistant_message' for e in events()):
            # Run alone: the conversation has no answer yet, so there is nothing for the terminal to go on with.
            ask(word('BEFORE-TERMINAL'), 'BEFORE-TERMINAL', 'before-terminal')
        files = agent.conversations()
        transcripts = agent.transcripts()
        require(files and transcripts, f'The conversation has no transcript before the terminal start: {files}')
        # The full sequence leaves the transcripts of two coordinators. The one written last is the open one.
        active = max(transcripts, key=lambda path: path.stat().st_mtime)
        kill_app(child_deadline=30)
        mark_log()
        launch(terminal)
        wait_for(f'{agent.display} to be resumed in the terminal',
                 lambda: (s := status()).get('agentState') == 'running' and s.get('sessionID') and s, timeout=180)

        def composer():
            text = screen()
            return text if agent.terminal_composer(text) else None

        wait_for(f"{agent.display}'s composer in the terminal", composer, timeout=180)
        require(not stream_processes(app_pid()) and not log_records('Started an agent process for a direct session'),
                'A direct session started with the setting off')
        # A device that listens while the coordinator works in a terminal gets no live text.
        device = DeviceStream(port, steer.TOKEN, 'a phone during the terminal turn')
        if agent.types_into_the_terminal:
            sent = state['instance'].request('app_control.run_action', dict(id='terminal.send-text', args=dict(
                panelID=status().get('panelID'), text=word('TERMINAL-OK'), submit=True)))
            require(sent.get('ok'), f'The terminal did not take the text: {sent}')
        else:
            sent = cli('coordinator', 'send', word('TERMINAL-OK'))
        wait_for('the message to be taken in the terminal', lambda: agent.took_in_the_terminal('TERMINAL-OK'),
                 timeout=240, interval=2)
        require(agent.conversations() == files,
                f'The terminal started another conversation: {files} before, {agent.conversations()} after')
        require('TERMINAL-OK' in active.read_text(),
                f'The terminal went on with another conversation than {active.name}')
        if not agent.types_into_the_terminal:
            # Without Codex's hooks, Toastty does not follow a terminal Codex session before its first turn.
            terminal_reply = find(lambda e: e['kind'] == 'assistant_message'
                                  and 'TERMINAL-OK' in e['payload'].get('text', ''), "the terminal reply's event",
                                  timeout=60)
            # Live text would come before its row, so the frames up to the reply's row hold any that came.
            wait_for("the terminal reply's event on the device", lambda: any(
                f['type'] == 'conversation_events' and terminal_reply['eventID'] in f['eventIDs']
                for f in device.taken()), timeout=30, interval=0.5)
        frames_seen = device.taken()
        device.close()
        require(not [f for f in frames_seen if f['type'] == 'conversation_live_text'],
                'A coordinator in a terminal sent live text to a device')
        capture('the-same-conversation-in-the-terminal')
        step('with the setting off the same conversation went on in the terminal', sent=sent, screen=screen()[-600:],
             conversations=files, deviceFrames=sorted({f['type'] for f in frames_seen}))

        # A coordinator used only in the terminal has a layout resume record but no direct-session record.
        # Seed that state with the real conversation the terminal just used.
        terminal_panel = status()['panelID']
        coordinator_check.wait_for_layout(runtime_home, '"isCoordinator"', '"resumeRecord"', active.stem[-36:])
        kill_app(child_deadline=30)
        record_path = runtime_home / 'coordinator-workspace.json'
        record = json.loads(record_path.read_text())
        record.pop('directSession', None)
        record_path.write_text(json.dumps(record))

        mark_log()
        launch(direct)

        def started_without_terminal():
            terminal_restores = log_records('Launching restored pane with managed agent native resume and session sidebar tracking')
            require(not any(r.get('panel_id', '').lower() == terminal_panel.lower() for r in terminal_restores),
                    'Toastty restored the coordinator in the terminal with the direct-session setting on')
            return log_records('Started an agent process for a direct session')

        wait_for('the terminal conversation to start as a direct session', started_without_terminal, timeout=120)
        resumed = started_direct(resumes=True)
        require(resumed['status']['panelID'] == terminal_panel, 'The direct launch replaced the coordinator panel')
        require(resumed['adopted']['native_session_id'] == active.stem[-36:],
                f'The direct session did not resume the conversation in {active.name}: {resumed["adopted"]}')
        require(any(e['kind'] == 'assistant_message' and 'TERMINAL-OK' in e['payload'].get('text', '') for e in events()),
                'The direct session does not show the history from the terminal')
        ask(word('DIRECT-AGAIN-OK'), 'DIRECT-AGAIN-OK', 'direct-again')
        require(agent.conversations() == files, 'The direct session created another conversation')
        step('with the setting on, a saved terminal conversation started as a direct session', **resumed)

    # Sign In. Claude Code has no sign-in at this launch: the profile's command is a script that runs the
    # real Claude Code with an empty config folder until the check "signs in". Its `auth login` is a
    # stand-in for the real one, which needs a person at a browser: it waits for the check and then
    # leaves Claude Code signed in or not.
    def sign_in():
        if agent.name == 'codex':
            codex_sign_in()
            return
        files = sorted(p.name for p in agent.project.glob('*.jsonl'))
        coordinator_check.wait_for_layout(runtime_home, '"isCoordinator"', '"resumeRecord"')
        state['instance'].kill()
        time.sleep(3)
        account = check.root / 'sign-in'
        (account / 'bin').mkdir(parents=True)
        # The config folder has no sign-in, and it has the user's conversations, as after a sign-out.
        config = account / 'config-without-a-sign-in'
        config.mkdir()
        (config / 'projects').symlink_to(agent.project.parent, target_is_directory=True)
        stand_in = account / 'bin/claude'
        stand_in.write_text(f"""#!/bin/sh
# The check's stand-in for a Claude Code that has no sign-in until the check signs in.
state={json.dumps(str(account))}
if [ "$1" = auth ] && [ "$2" = login ]; then
  echo "Stand-in for claude auth login: the check finishes this sign-in."
  while [ ! -e "$state/login-ends" ]; do sleep 0.2; done
  rm -f "$state/login-ends"
  if [ -e "$state/login-succeeds" ]; then touch "$state/signed-in"; echo "Login successful."; else echo "Login cancelled."; fi
  exit 0
fi
if [ -e "$state/signed-in" ]; then exec {json.dumps(agent.cli)} "$@"; fi
CLAUDE_CONFIG_DIR="$state/config-without-a-sign-in" exec {json.dumps(agent.cli)} "$@"
""")
        stand_in.chmod(0o755)
        (user_home / '.toastty/agents.toml').write_text(
            f'[claude]\ndisplayName = "Claude Code"\nargv = {json.dumps([str(stand_in), *agent.argv(folder)[1:]])}\n')
        mark_log()
        launch(direct)

        # The launch goes on with the saved conversation as a direct session. Its start fails for no sign-in.
        failure = wait_for('the start that fails for no sign-in', lambda: status().get('startFailure'), timeout=180)
        require('without a Claude plan sign-in' in failure, f'Unexpected start failure: {failure}')
        wait_for('the failed process to end', lambda: not stream_processes(app_pid()), timeout=30)
        show_coordinator()
        wait_for('Sign In on the notice', lambda: ui.exists('coordinator.chat.notice.sign-in'), timeout=30)
        notice = ui.texts('coordinator.chat.notice')
        require('without a Claude plan sign-in' in notice and 'Restart Coordinator' in notice,
                f'Unexpected notice: {notice}')
        window_picture('sign-in-01-notice-with-sign-in')

        def press_sign_in():
            show_coordinator()
            # The terminal shows after a first Sign In. The notice is in the chat.
            if not ui.exists('coordinator.chat.notice.sign-in'):
                ui.run('press', 'coordinator.panel.mode-toggle')
            wait_for('Sign In on the notice', lambda: ui.exists('coordinator.chat.notice.sign-in'), timeout=30)
            ui.run('press', 'coordinator.chat.notice.sign-in')
            wait_for('the sign-in command in the terminal', lambda: 'Stand-in for claude auth login' in screen(),
                     timeout=60)

        # The user gives the sign-in up: the start fails again, and the notice offers Sign In again.
        press_sign_in()
        typed = screen()
        require('auth login' in typed and not status().get('sessionID'),
                f'The sign-in command started an agent session, or was not typed:\n{typed[-600:]}')
        window_picture('sign-in-02-the-command-in-the-terminal')
        ui.run('press', 'coordinator.panel.mode-toggle')
        wait_for('the notice of the running sign-in', lambda: 'The sign-in runs' in ui.texts('coordinator.chat.notice'),
                 timeout=30)
        window_picture('sign-in-03-notice-while-the-sign-in-runs')
        mark_log()
        (account / 'login-ends').write_text('')
        wait_for('the start after the cancelled sign-in', lambda: log_records(
            'The sign-in command ended; starting the coordinator\'s agent'), timeout=60)
        failure = wait_for('the second failed start', lambda: log_records("The coordinator's agent did not start"),
                           timeout=180)[-1]
        require('without a Claude plan sign-in' in failure.get('reason', ''), f'Unexpected failure: {failure}')
        wait_for('Sign In on the notice again', lambda: ui.exists('coordinator.chat.notice.sign-in'), timeout=30)
        step('a sign-in that the user gave up left the notice with Sign In', failure=failure)

        # The user signs in: the coordinator starts by itself, goes on with the saved conversation, and
        # the chat shows again.
        (account / 'login-succeeds').write_text('')
        press_sign_in()
        mark_log()
        (account / 'login-ends').write_text('')
        resumed = started_direct(resumes=True)
        require('--resume' in resumed['process']['command'], f'The start after the sign-in did not resume: {resumed}')
        wait_for('the chat to show again', lambda: ui.exists('coordinator.chat.composer'), timeout=30)
        require(not ui.exists('coordinator.chat.notice.sign-in'), 'The notice with Sign In stayed')
        wait_for('the header without the Terminal button', lambda: not ui.exists('coordinator.panel.mode-toggle'),
                 timeout=30)
        ask(word('AFTER-SIGN-IN-OK'), 'AFTER-SIGN-IN-OK', 'after-sign-in')
        # The same conversation of Claude Code: no new transcript file. Toastty's own ID of the conversation
        # is new after a start that failed, as after each failed start.
        require(sorted(p.name for p in agent.project.glob('*.jsonl')) == files,
                f'The start after the sign-in began another conversation: {sorted(p.name for p in agent.project.glob("*.jsonl"))}')
        window_picture('sign-in-04-the-coordinator-runs-after-the-sign-in')
        step('after the sign-in the coordinator started by itself and went on with its conversation',
             resumed=resumed['process']['command'][-200:], plan=resumed['log'].get('plan'))

    # Sign In for Codex. Codex has no sign-in at this launch: the profile's command is a stand-in that
    # runs the real Codex with an empty Codex home until the check "signs in", and then relays the real
    # Codex's lines. Its `codex login` waits for the check, as the real one waits for a person at a
    # browser. While the file `revoked` is there, the stand-in answers a turn as Codex 0.172.0 does when
    # it cannot refresh its sign-in, with the lines that a revoked sign-in gave: the real one cannot be
    # revoked without signing the host out.
    def codex_sign_in():
        # Codex writes a conversation's file at its first turn. Without one, a start has nothing to go on
        # with, as when this part runs alone.
        ask(word('BEFORE-SIGN-IN-OK'), 'BEFORE-SIGN-IN-OK', 'before-sign-in')
        require(agent.transcripts(), f'Codex wrote no file for the conversation {agent.conversations()}')
        files = agent.conversations()
        coordinator_check.wait_for_layout(runtime_home, '"isCoordinator"', '"resumeRecord"')
        state['instance'].kill()
        time.sleep(3)
        account = check.root / 'codex-sign-in'
        (account / 'bin').mkdir(parents=True)
        (account / 'home-without-a-sign-in').mkdir()
        stand_in = account / 'bin/codex'
        stand_in.write_text(f"""#!{sys.executable}
# The check's stand-in for a Codex that has no sign-in until the check signs in.
import datetime, glob, json, os, subprocess, sys, threading, time
state = {json.dumps(str(account))}
real = {json.dumps(agent.cli)}
codex_home = {json.dumps(str(agent.home))}
arguments = sys.argv[1:]
if arguments[:1] == ['login']:
    print('Stand-in for codex login: the check finishes this sign-in.', flush=True)
    while not os.path.exists(state + '/login-ends'):
        time.sleep(0.2)
    os.remove(state + '/login-ends')
    if os.path.exists(state + '/login-succeeds'):
        open(state + '/signed-in', 'w').close()
        print('Successfully logged in', flush=True)
    else:
        print('Login cancelled.', flush=True)
    sys.exit(0)
environment = dict(os.environ)
if not os.path.exists(state + '/signed-in'):
    environment['CODEX_HOME'] = state + '/home-without-a-sign-in'
    os.execve(real, [real, *arguments], environment)
child = subprocess.Popen([real, *arguments], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=environment)
lock = threading.Lock()
def write(line):
    with lock:
        sys.stdout.buffer.write(line)
        sys.stdout.buffer.flush()
def relay():
    for line in child.stdout:
        write(line)
reader = threading.Thread(target=relay, daemon=True)
reader.start()
for line in sys.stdin.buffer:
    if b'"method":"turn/start"' in line and os.path.exists(state + '/revoked'):
        request = json.loads(line)
        thread, turn = request['params']['threadId'], 'revoked-turn-' + str(request['id'])
        error = dict(message='Your access token could not be refreshed. Please log out and sign in again.',
                     codexErrorInfo='unauthorized', additionalDetails=None, misalignment=None)
        # Codex takes the message before the request that fails, so the message has its receipt.
        item = dict(type='userMessage', id='revoked-item-' + str(request['id']),
                    clientId=request['params'].get('clientUserMessageId'), content=request['params'].get('input', []))
        # Codex also writes the message to the conversation's file before it asks the model, so the
        # conversation keeps it after the session ends.
        for path in glob.glob(codex_home + '/sessions/**/rollout-*-' + thread + '.jsonl', recursive=True):
            # Codex resumes a conversation only when its file's last record has the next ordinal.
            with open(path) as file:
                last = json.loads(file.read().strip().splitlines()[-1])
            record = dict(ordinal=last['ordinal'] + 1, timestamp=datetime.datetime.now(datetime.timezone.utc).isoformat(timespec='milliseconds').replace('+00:00', 'Z'),
                          type='event_msg', payload=dict(type='item_completed', thread_id=thread, turn_id=turn,
                                                         item=dict(type='UserMessage', id=item['id'], client_id=item['clientId'],
                                                                   content=[dict(type='text', text=part.get('text', ''), text_elements=[])
                                                                            for part in item['content'] if part.get('type') == 'text'])))
            with open(path, 'a') as file:
                file.write(json.dumps(record) + '\\n')
        for answer in (dict(id=request['id'], result=dict(turn=dict(id=turn, items=[], status='inProgress', error=None))),
                       dict(method='turn/started', params=dict(threadId=thread, turn=dict(id=turn, items=[], status='inProgress', error=None))),
                       dict(method='item/started', params=dict(threadId=thread, turnId=turn, item=item)),
                       dict(method='item/completed', params=dict(threadId=thread, turnId=turn, item=item)),
                       dict(method='error', params=dict(error=error, willRetry=False, threadId=thread, turnId=turn)),
                       dict(method='turn/completed', params=dict(threadId=thread, turn=dict(id=turn, items=[], status='failed', error=error)))):
            write((json.dumps(answer) + '\\n').encode())
        continue
    child.stdin.write(line)
    child.stdin.flush()
child.stdin.close()
reader.join(10)
sys.exit(child.wait())
""")
        stand_in.chmod(0o755)
        (user_home / '.toastty/agents.toml').write_text(
            f'[codex]\ndisplayName = "Codex"\nargv = {json.dumps([str(stand_in), *agent.argv(folder)[1:]])}\n')
        mark_log()
        launch(direct)

        # The launch goes on with the saved conversation as a direct session. Its start fails for no sign-in.
        failure = wait_for('the start that fails for no sign-in', lambda: status().get('startFailure'), timeout=180)
        require('without a ChatGPT plan sign-in' in failure, f'Unexpected start failure: {failure}')
        wait_for('the failed process to end', lambda: not stream_processes(app_pid()), timeout=30)
        ended = wait_for('the phone to read why the start failed', lambda: queue().get('endedAgent'), timeout=60)
        require('without a ChatGPT plan sign-in' in ended.get('reason', '') and not ended.get('resumableConversationID'),
                f'The phone reads a failed start that it could resume: {ended}')
        show_coordinator()
        wait_for('Sign In on the notice', lambda: ui.exists('coordinator.chat.notice.sign-in'), timeout=30)
        notice = ui.texts('coordinator.chat.notice')
        require('without a ChatGPT plan sign-in' in notice and 'Restart Coordinator' in notice,
                f'Unexpected notice: {notice}')
        window_picture('codex-sign-in-01-notice-with-sign-in')

        def press_sign_in():
            show_coordinator()
            # The terminal shows after a first Sign In. The notice is in the chat.
            if not ui.exists('coordinator.chat.notice.sign-in'):
                ui.run('press', 'coordinator.panel.mode-toggle')
            wait_for('Sign In on the notice', lambda: ui.exists('coordinator.chat.notice.sign-in'), timeout=30)
            ui.run('press', 'coordinator.chat.notice.sign-in')
            wait_for('the sign-in command in the terminal', lambda: 'Stand-in for codex login' in screen(), timeout=60)

        # The user gives the sign-in up: the start fails again, and the notice offers Sign In again.
        press_sign_in()
        typed = screen()
        require(f'{stand_in} login' in typed and not status().get('sessionID'),
                f'The sign-in command started an agent session, or was not typed:\n{typed[-600:]}')
        window_picture('codex-sign-in-02-the-command-in-the-terminal')
        ui.run('press', 'coordinator.panel.mode-toggle')
        wait_for('the notice of the running sign-in', lambda: 'The sign-in runs' in ui.texts('coordinator.chat.notice'),
                 timeout=30)
        mark_log()
        (account / 'login-ends').write_text('')
        wait_for('the start after the cancelled sign-in', lambda: log_records(
            'The sign-in command ended; starting the coordinator\'s agent'), timeout=60)
        failure = wait_for('the second failed start', lambda: log_records("The coordinator's agent did not start"),
                           timeout=180)[-1]
        require('without a ChatGPT plan sign-in' in failure.get('reason', ''), f'Unexpected failure: {failure}')
        wait_for('Sign In on the notice again', lambda: ui.exists('coordinator.chat.notice.sign-in'), timeout=30)
        step('Codex without a sign-in: the notice and the phone offered no Resume, and a sign-in that the user '
             'gave up left the notice with Sign In', failure=failure, phone=ended, typed=typed[-300:])

        # The user signs in: the coordinator starts by itself and goes on with the saved conversation.
        (account / 'login-succeeds').write_text('')
        press_sign_in()
        mark_log()
        (account / 'login-ends').write_text('')
        resumed = started_direct(resumes=True)
        wait_for('the chat to show again', lambda: ui.exists('coordinator.chat.composer'), timeout=30)
        require(not ui.exists('coordinator.chat.notice.sign-in'), 'The notice with Sign In stayed')
        ask(word('AFTER-SIGN-IN-OK'), 'AFTER-SIGN-IN-OK', 'after-sign-in')
        require(agent.conversations() == files, f'The start after the sign-in began another conversation: {agent.conversations()}')
        window_picture('codex-sign-in-03-the-coordinator-runs-after-the-sign-in')
        step('after the sign-in Codex started by itself and went on with its conversation',
             resumed=resumed['adopted'], plan=resumed['log'].get('plan'))

        # Codex loses its sign-in while the session runs. The next turn fails, the session ends, and the
        # Mac and the phone offer no Resume: the Mac offers Sign In.
        conversation_id = conversation()['conversationID']
        (account / 'revoked').write_text('')
        mark_log()
        phone_send(word('NEVER-ANSWERED'), 'revoked')
        failure = wait_for('the end for the lost sign-in', lambda: (f := status().get('startFailure')) and
                           'lost its ChatGPT plan sign-in' in f and f, timeout=120)
        wait_for('the process to end', lambda: not stream_processes(app_pid()), timeout=30)
        ended = wait_for('the phone to read that the agent ended', lambda: queue().get('endedAgent'), timeout=60)
        require('lost its ChatGPT plan sign-in' in ended.get('reason', '') and not ended.get('resumableConversationID'),
                f'The phone can resume a session that lost its sign-in: {ended}')
        refused = queue_action('coordinator_resume_agent', conversation_id)
        require(refused == 'unchanged' and status().get('agentState') == 'notRunning',
                f"The phone's Resume of a session that lost its sign-in gave {refused}: {status()}")
        show_coordinator()
        wait_for('Sign In on the notice', lambda: ui.exists('coordinator.chat.notice.sign-in'), timeout=30)
        require(not ui.exists('coordinator.chat.notice.resume'), 'The notice of the lost sign-in offers Resume')
        notice = ui.texts('coordinator.chat.notice')
        require('lost its ChatGPT plan sign-in' in notice, f'Unexpected notice: {notice}')
        window_picture('codex-sign-in-04-notice-after-the-lost-sign-in')
        step('Codex lost its sign-in during a session: the Mac offered Sign In and no Resume, and the phone '
             'read the reason with nothing to resume', failure=failure, phone=ended, phoneResume=refused)

        # The user signs in again: the same conversation goes on.
        (account / 'revoked').unlink()
        press_sign_in()
        mark_log()
        (account / 'login-ends').write_text('')
        started_direct(resumes=True)
        wait_for('the chat to show again', lambda: ui.exists('coordinator.chat.composer'), timeout=30)
        ask(word('AFTER-SECOND-SIGN-IN-OK'), 'AFTER-SECOND-SIGN-IN-OK', 'after-second-sign-in')
        # Codex took the refused message, as the Mac and the phone show: nothing waits or holds it.
        after = queue()
        require(not after.get('entries') and 'cutOffTurn' not in after and 'NEVER-ANSWERED' in json.dumps(events()),
                f'The refused message waits, or is not in the conversation: {after}')
        require(agent.conversations() == files, f'The start after the sign-in began another conversation: {agent.conversations()}')
        require(conversation()['conversationID'] == conversation_id,
                f'The conversation has a new ID after the sign-in: {conversation_id} became {conversation()}')
        window_picture('codex-sign-in-05-the-coordinator-runs-after-the-second-sign-in')
        step('after the second sign-in Codex went on with the same conversation')

    def replay_streamed_text():
        if agent.name != 'codex':
            return
        # Both launches use the normal saved workspace. The capture mode below starts a fresh workspace.
        conversation_id = conversation()['conversationID']
        session_id = status()['sessionID']
        adoption = next(r for r in reversed(log_records("Started the coordinator's agent as a direct session"))
                        if r.get('session_id') == session_id)
        native_thread_id = adoption['native_session_id']
        mark = 'DIRECT-REPLAY-END'
        device = DeviceStream(port, steer.TOKEN)
        try:
            _, _, answer = ask('Use no tools. Write one paragraph of about 100 words about a lighthouse '
                               f'keeper and finish with exactly {mark}.', mark)
            row_id = answer['eventID']
            def frames_with_row():
                frames = device.taken()
                return frames if any(f['type'] == 'conversation_events' and row_id in f['eventIDs'] for f in frames) else None

            frames = wait_for('the live text and its completed row', frames_with_row, timeout=30)
            handoff = next((f for f in frames if f['type'] == 'conversation_live_text'
                            and row_id in f['rowEventIDs']), None)
            require(handoff is not None, 'The live text did not name the replay item')
            require(any(f['type'] == 'conversation_live_text' and f.get('id') == handoff['id']
                        and f.get('text') and not f['rowEventIDs'] for f in frames),
                    'The device had no partial text before the replay item completed')
            wire = live_text_facts(frames, handoff['id'])
        finally:
            device.close()

        kill_app(child_deadline=30)
        mark_log()
        launch(direct)
        resumed = started_direct(resumes=True)
        require(resumed['adopted']['native_session_id'] == native_thread_id, f'Relaunch changed the Codex thread: {resumed}')
        require(conversation()['conversationID'] == conversation_id, 'Relaunch changed the conversation ID')
        find(lambda e: e['eventID'] == row_id, 'the replayed story row', timeout=60)
        story_rows = [e['eventID'] for e in events() if e['kind'] == 'assistant_message'
                      and mark in e['payload'].get('text', '')]
        require(story_rows == [row_id], f'Replay changed or duplicated the story row: {story_rows}')
        rollout_ids = [f"codex:msg:{item.get('id')}" for record in transcript_records()
                       if record.get('type') == 'response_item'
                       and (item := record.get('payload') or {}).get('role') == 'assistant']
        require(rollout_ids.count(row_id) == 1, 'The story row did not match one saved Codex item')
        step('rollout replay showed the same streamed item once', nativeThreadID=native_thread_id,
             rowEventID=row_id, wire=wire)

    # Streamed text. The app runs once more, in automation mode, which can draw its window into a
    #     file, with the coordinator's chat on screen. The chat updates several times as the agent
    #     writes. Each completed item replaces its live text. Stop leaves the rows reported by the
    #     provider. The end of the process takes unfinished text away. Paired phones listen on the gateway's stream
    #     through all of it: each gets the text as live text frames, hears which row takes the text's place
    #     before it gets that row, and hears when a text ends with no row.
    def streamed_text():
        shows = "The chat shows the coordinator's answer while its agent writes it"
        ends = "The chat stopped showing the coordinator's live answer"
        frames = check.artifacts / f'{check.prefix}-frames'
        frames.mkdir(exist_ok=True)
        captures = []

        def capture(name, live=None):
            """Draws the window into a file. With `live`, also says whether that live answer still showed
            after the picture was taken: a picture of the text while the agent writes it must omit its row."""
            response = state['instance'].request('automation.capture_screenshot', dict(step=name))
            path = (response.get('result') or {}).get('path')
            taken = dict(step=name, ok=response.get('ok'), path=path,
                         error=None if response.get('ok') else response.get('error'))
            if live is not None:
                taken['liveAnswerStillShowed'] = not any(r.get('serial') == live['serial'] for r in log_records(ends))
            captures.append(taken)
            return taken

        def main_thread_cpu():
            """The CPU seconds of the app's main thread: the first thread that `ps -M` lists."""
            rows = subprocess.check_output(['ps', '-M', '-p', str(app_pid())], text=True).splitlines()
            times = re.findall(r'(\d+):(\d\d\.\d\d)', rows[1])[-2:]
            return round(sum(int(minutes) * 60 + float(seconds) for minutes, seconds in times), 2)

        def live_answer(sent):
            """Waits for the chat to show the live answer of the turn that `sent` started.

            Claude Code can start a turn by itself, such as when a background command ends, and it then
            takes the message after that turn. A text that ended before the message's receipt is that
            turn's text, not this one's."""
            before = len(log_records(shows))
            request_id = phone_send(sent, 'story')
            got = receipt(request_id)
            earlier = {r.get('serial') for r in log_records(ends)}
            shown = wait_for('the live answer in the chat',
                             lambda: [r for r in log_records(shows)[before:] if r.get('serial') not in earlier],
                             timeout=180, interval=0.1)[0]
            return got, shown

        def ended(shown):
            return wait_for('the end of the live answer in the chat',
                            lambda: [r for r in log_records(ends) if r.get('serial') == shown['serial']],
                            timeout=60, interval=0.2)[0]

        phones = []

        def on_the_wire(shown, ends_with='row'):
            """What each listening phone got for the live text that the chat showed as `shown`: its frames
            and bytes. With `row`, the frame that names the text's row came before the row. With `ended`,
            the text ended with the form that says that the conversation has no live text."""
            text_id = dict(session=shown['session'], serial=int(shown['serial']))

            def complete(phone):
                frames = phone.taken()
                texts = [i for i, f in enumerate(frames) if f['type'] == 'conversation_live_text'
                         and f.get('id') == text_id]
                if not texts:
                    return False
                if ends_with == 'ended':
                    return any(f['type'] == 'conversation_live_text' and f.get('id') is None
                               for f in frames[texts[-1] + 1:])
                rows = {row for i in texts for row in frames[i]['rowEventIDs']}
                return any(f['type'] == 'conversation_events' and rows & set(f['eventIDs']) for f in frames)

            wait_for(f'the live text {text_id["serial"]} on each phone, ending with {ends_with}',
                     lambda: all(complete(phone) for phone in phones), timeout=30, interval=0.2)
            facts = {}
            for phone in phones:
                frames = phone.taken()
                got = live_text_facts(frames, text_id)
                require(got['namedItsRow'] == (ends_with == 'row'),
                        f'{phone.name}: the live text {text_id} should end with {ends_with}: {got}')
                facts[phone.name] = got
            sent_records = [r for r in log_records("Sent a direct session's live text to paired devices")
                            if r.get('serial') == shown['serial'] and r.get('session') == shown['session']]
            return dict(phones=facts, sentByTheMac=sent_records)

        state['instance'].kill()
        time.sleep(3)
        mark_log()
        launch(dict(direct, TOASTTY_AUTOMATION='1', TOASTTY_RUN_ID='streamed-text', TOASTTY_ARTIFACTS_DIR=str(frames)))
        # Without --no-select: the coordinator's workspace is the selected one, so its chat reads the conversation.
        opened = cli('coordinator', 'open')
        require(opened.get('exists'), f'Open made no coordinator: {opened}')
        wait_for('the direct session to take messages', lambda: log_records('A direct session takes messages'),
                 timeout=180, interval=1)
        wait_for('the open prompt', prompt_open, timeout=120)
        adoption = wait_for('the coordinator to take the session',
                            lambda: log_records("Started the coordinator's agent as a direct session"),
                            timeout=120)[-1]
        agent.note_start(adoption)
        capture('streamed-text-0-before')
        # Two paired phones listen from here on.
        phones.extend([DeviceStream(port, steer.TOKEN, 'first phone'), DeviceStream(port, SECOND_TOKEN, 'second phone')])

        story = ('Use no tools. Write a story of about 300 words about a lighthouse keeper, in four paragraphs. '
                 'Put one **bold** word in each paragraph. After the story write the one word ')
        idle_start = main_thread_cpu()
        time.sleep(5)
        idle = round(main_thread_cpu() - idle_start, 2)
        cpu_start, wall_start = main_thread_cpu(), time.time()
        got, shown = live_answer(story + 'DIRECT-STORY-END')
        time.sleep(1)
        first = capture('streamed-text-1-while-agent-writes', live=shown)
        require(first.get('liveAnswerStillShowed'), f'The answer was complete before the first picture: {first}')
        # A phone that connects while Claude writes gets the text so far at once.
        connected_at = time.time()
        late = DeviceStream(port, NO_APPROVAL_TOKEN, 'phone that connects during the text')
        phones.append(late)
        first_frame = wait_for('the text so far on the phone that just connected', late.live, timeout=10, interval=0.05)[0]
        require(first_frame.get('id') == dict(session=shown['session'], serial=int(shown['serial']))
                and first_frame.get('text'),
                f'The phone that connected during the text did not get that text: {first_frame}')
        time.sleep(1.5)
        capture('streamed-text-2-more-text', live=shown)
        answer = reply('DIRECT-STORY-END', after=got)
        end = ended(shown)
        cpu, wall = round(main_thread_cpu() - cpu_start, 2), round(time.time() - wall_start, 1)
        require(end.get('reason') == 'row', f'The live answer did not end with its row: {end}')
        require(int(end.get('draws', 0)) >= 3, f'The text did not grow in the chat while Claude wrote it: {end}')
        wire = on_the_wire(shown)
        require(all(got['frames'] >= 3 for got in wire['phones'].values()),
                f'The text did not grow on the phones while Claude wrote it: {wire}')
        require(wire['phones'][late.name]['firstFrameCharacters'] > wire['phones']['first phone']['firstFrameCharacters'],
                f'The phone that connected during the text did not start with the text so far: {wire}')
        wait_for('the prompt to open again', prompt_open, timeout=120)
        time.sleep(1)
        capture('streamed-text-3-the-finished-answer')
        step('the chat showed the answer while the agent wrote it, and its row took its place', live=end,
             answerCharacters=len(answer['payload'].get('text', '')), phase=answer['payload'].get('phase'),
             mainThreadCPUSeconds=cpu, wallSeconds=wall, mainThreadCPUSecondsOfFiveIdleSeconds=idle)
        step('the phones got the answer as live text, and the name of its row before the row', wire=wire,
             secondsFromConnectToTheTextSoFar=round(first_frame['at'] - connected_at, 3),
             charactersOnConnect=len(first_frame['text']))

        # A long answer: what the whole text in each frame costs on the wire.
        got, shown = live_answer(story.replace('300', '1500').replace('four', 'twelve') + 'DIRECT-LONG-END')
        answer = reply('DIRECT-LONG-END', after=got, timeout=480)
        end = ended(shown)
        require(end.get('reason') == 'row', f'The long answer did not end with its row: {end}')
        wire = on_the_wire(shown)
        wait_for('the prompt to open again', prompt_open, timeout=120)
        step('a long answer went to the phones as live text', live=end, wire=wire,
             answerCharacters=len(answer['payload'].get('text', '')))

        # A sentence before a tool call: it shows while Claude writes it, and is a note of the turn's work
        # from the tool call on. The answer after the tool call is a new live text. The session has no
        # tool but the shell, and only `sleep` needs no approval. If Claude runs the command in the
        # background all the same, Claude Code starts one more turn by itself when the command ends: its
        # text is not a text of this turn.
        ended_before = len(log_records(ends))
        if agent.name == 'codex':
            note_prompt = (
                'This is a check of this disposable session. First write a brief commentary paragraph saying '
                'you will wait two seconds. Then use the shell to run `sleep 2` in the foreground. After it finishes, '
                'write a paragraph of about 100 words about a lighthouse and end with DIRECT-NOTE-END.'
            )
        else:
            note_prompt = ('First write one sentence that says you will wait two seconds. Then run `sleep 2` with '
                           'the Bash tool, in the foreground: do not run it in the background. Then reply with '
                           'exactly: DIRECT-NOTE-END')
        got, shown = live_answer(note_prompt)
        last = reply('DIRECT-NOTE-END', after=got)
        wait_for('the prompt to open again', prompt_open, timeout=120)
        texts = [e for e in events() if e['kind'] == 'assistant_message'
                 and got['sequence'] < e['sequence'] <= last['sequence']]
        note_ends = wait_for('both live texts to end', lambda: len(log_records(ends)) >= ended_before + 2
                             and log_records(ends)[ended_before:ended_before + 2], timeout=30, interval=0.2)
        expected_final_phase = ('final', 'unknown') if agent.name == 'codex' else ('final',)
        require(len(texts) == 2 and texts[0]['payload'].get('phase') == 'commentary'
                and texts[1]['payload'].get('phase') in expected_final_phase,
                f'Expected a note and an answer: {brief(texts)}')
        require(all(r.get('reason') == 'row' for r in note_ends) and len({r.get('serial') for r in note_ends}) == 2,
                f'Each text must end with its own row: {note_ends}')
        time.sleep(1)
        capture('streamed-text-4-a-note-is-folded-in-the-turn')
        # On the phones too, each of the two texts ends with its own row.
        wire = [on_the_wire(r) for r in note_ends]
        step('a sentence before a tool call showed and became a note', live=note_ends, texts=brief(texts), wire=wire)

        # A stop while the text streams.
        got, shown = live_answer(story.replace('300', '900') + 'SHOULD-NOT-FINISH-STORY')
        time.sleep(1.5)
        before_stop = capture('streamed-text-5-before-the-stop', live=shown)
        require(before_stop.get('liveAnswerStillShowed'), f'The answer was complete before the stop: {before_stop}')
        turn_epoch = wait_for('the turn to run', working, timeout=60)['inputControl']['turnEpoch']
        code, stopped = gateway.call('POST', '/api/conversation.interrupt', dict(
            protocolVersion='1.0', conversationID=conversation()['conversationID'], expectedTurnEpoch=turn_epoch))
        require(code == 200 and stopped.get('result') == dict(status='accepted'), f'Stop was not taken: {stopped}')
        end = ended(shown)
        wait_for('the prompt to open after the stop', prompt_open, timeout=90)
        time.sleep(1)
        capture('streamed-text-6-after-the-stop')
        notes = [e for e in events() if e['kind'] == 'assistant_message' and e['sequence'] > got['sequence']]
        require(not any('SHOULD-NOT-FINISH-STORY' in e['payload'].get('text', '') for e in notes),
                f'The stopped turn ran to its last word: {brief(notes)}')
        if agent.name == 'claude':
            require(len(notes) == 1 and notes[0]['payload'].get('phase') == 'commentary',
                    f'The stopped text is not one note of the stopped turn: {brief(notes)}')
            require(end.get('reason') == 'row', f'The stopped text did not end with its note\'s row: {end}')
        else:
            require(len(notes) <= 1 and end.get('reason') == ('row' if notes else 'no_text'),
                    f'The stopped text must follow the completed item, if any: {end} {brief(notes)}')
        step('Stop ended the live answer and kept the rows the agent completed', live=end,
             rows=brief(notes), wire=on_the_wire(shown, ends_with='row' if notes else 'ended'))

        # The process ends while the text streams, as in a crash of Claude Code. No message holds the
        # text, so the chat stops showing it, and no row comes for it.
        got, shown = live_answer(story.replace('300', '900') + 'SHOULD-NOT-FINISH-EITHER')
        time.sleep(1.5)
        before_end = capture('streamed-text-7-before-the-process-ends', live=shown)
        require(before_end.get('liveAnswerStillShowed'), f'The answer was complete before the kill: {before_end}')
        child = stream_processes(app_pid())[0]['pid']
        os.kill(child, 9)
        end = ended(shown)
        wait_for('the coordinator to show that its agent does not run',
                 lambda: status().get('agentState') == 'notRunning', timeout=60)
        time.sleep(1)
        capture('streamed-text-8-after-the-process-ended')
        cut = [e for e in events() if e['kind'] == 'assistant_message' and e['sequence'] > got['sequence']]
        require(end.get('reason') == 'no_text' and not cut,
                f'The text of a process that ended must go, with no row: {end} {brief(cut)}')
        # The phones hear that the conversation has no live text.
        wire = on_the_wire(shown, ends_with='ended')
        check.evidence['deviceFrames'] = {
            phone.name: [dict(at=round(f['at'], 3), type=f['type'], bytes=f['bytes'],
                              **({'serial': (f.get('id') or {}).get('serial'), 'characters': len(f.get('text') or ''),
                                  'rowEventIDs': f['rowEventIDs']} if f['type'] == 'conversation_live_text' else {}),
                              **({'eventIDs': f['eventIDs']} if f['type'] == 'conversation_events' else {}))
                         for f in phone.taken()] for phone in phones}
        for phone in phones:
            phone.close()
        step('the phones heard that the text ended with no row', wire=wire)
        check.evidence['captures'] = captures
        require(all(c['ok'] for c in captures), f'A picture was not taken: {captures}')
        step('the end of the process took the unfinished text out of the chat', live=end,
             startFailure=status().get('startFailure'), captures=[c['path'] for c in captures])

    failures = []

    def brief(listed):
        return [dict(sequence=e.get('sequence'), kind=e.get('kind'),
                     **{('requestKind' if key == 'kind' else key): (str(value)[:160] if key == 'text' else value)
                        for key, value in (e.get('payload') or {}).items()
                        if key in ('text', 'clientRequestID', 'deliveryMode', 'toolName', 'id', 'interactionID', 'kind',
                                   'state', 'status')}) for e in listed]

    def recover():
        """After a failed part: stops a running turn, denies the open requests and waits for the prompt, so
        that the next part starts from a known state."""
        try:
            state['deny'] = False
            current = conversation()
            control = (current or {}).get('inputControl') or {}
            if control.get('turnEpoch') and control.get('canInterrupt'):
                gateway.call('POST', '/api/conversation.interrupt', dict(
                    protocolVersion='1.0', conversationID=current['conversationID'],
                    expectedTurnEpoch=control['turnEpoch']))
            settle(timeout=90)
            return 'the prompt is open'
        except Exception as error:  # noqa: BLE001 - the next part reports its own state
            return repr(error)[:400]

    def part(body):
        """Runs one part. A failed part is recorded, and the parts after it still run."""
        name = body.__name__.replace('_', ' ')
        print(f'[coordinator-check] part: {name}', flush=True)
        try:
            body()
        except Exception as error:  # noqa: BLE001 - one part must not hide the others
            failures.append(name)
            facts = dict(error=repr(error)[:2000], trace=traceback.format_exc()[-2500:])
            # An alert that stays open stops the app's answers on its socket, and with them each later part.
            try:
                ui.pid = app_pid()
                ui.run('press-label', 'OK', check=False)
            except Exception:  # noqa: BLE001 - there is often no alert, and no window after a kill
                pass
            for key, read in (('status', status), ('conversation', conversation), ('lastEvents', lambda: brief(events()[-30:])),
                              ('terminal', lambda: screen()[-1500:]),
                              ('processes', lambda: stream_processes(app_pid())), ('recovery', recover)):
                try:
                    facts[key] = read()
                except Exception as inner:  # noqa: BLE001
                    facts[key] = repr(inner)[:300]
            step(f'FAILED: {name}', **facts)

    try:
        # Without a start there is nothing to check.
        start()
        parts = (phone_message, mac_message, idle_wake, busy_turn, steered_turn, stopped_turn, permission_request,
                 question, text_command, compaction, continue_in_terminal, back_to_a_direct_session,
                 closed_workspace, crash_at_the_prompt, crash_during_a_turn, phone_after_a_quit,
                 phone_queue_when_the_agent_ends, phone_remove_keeps_the_macs_file, phone_queue_in_a_terminal,
                 terminal_again, sign_in,
                 replay_streamed_text, streamed_text)
        unknown = set(only) - {body.__name__ for body in parts}
        require(not unknown, f'No such part: {sorted(unknown)}')
        for body in parts:
            if not only or body.__name__ in only:
                part(body)
        require(not failures, f'Parts that failed: {failures}')
    finally:
        try:
            check.evidence['finalStatus'] = status()
            state['instance'].kill()
        except Exception:  # noqa: BLE001 - keep what there is
            pass
        time.sleep(5)
        # Only the processes that this run's app started. A stopped check must not leave one running.
        left = [pid for pid in sorted(state['pids']) if alive(pid)]
        check.evidence['agentProcessesLeftAtTheEnd'] = left
        for pid in left:
            try:
                os.kill(pid, 15)
            except OSError:
                pass
        check.copy_instance_log(runtime_home, 'direct')
        agent.finish(check, folder)


if __name__ == '__main__':
    main()
